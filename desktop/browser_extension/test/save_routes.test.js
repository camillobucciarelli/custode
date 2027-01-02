// "Save this account?", worker side: who may send a login, what the worker
// keeps of it, and which page gets to ask the question.

"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

const vm = require("node:vm");

const { FakePage } = require("./fake_page.js");
const { FakeBrowser } = require("./fake_browser.js");
const routes = require("../overlay_routes.js");
const { OverlayLifecycle } = require("../overlay_lifecycle.js");
const {
  security,
  RUNTIME_ID,
  contentScriptSender,
  overlayMessage,
  extensionPageSender,
  requestMatchesMessage,
  setSiteStateMessage,
} = require("./helpers.js");

const ORIGIN = "https://example.com";
const SECRET = ["zz", "typed"].join("-");

/** Answers like the host, for an app holding one proposal at a time. */
class FakeNative {
  constructor() {
    this.calls = [];
    this.capabilities = ["saveCredentialV1"];
    this.proposalId = "proposal-1";
    this.offer = { ok: true, data: { kind: "save", username: "alice" } };
    this.answer = { ok: true, data: { result: "saved" } };
  }

  send = async (type, payload) => {
    this.calls.push({ type, payload });
    if (type === "hello") return { ok: true, data: { capabilities: this.capabilities } };
    if (type === "saveCapture") {
      await this.captureGate;
      return {
        ok: true,
        data: this.proposalId === null ? {} : { proposalId: this.proposalId },
      };
    }
    if (type === "saveOffer") return this.offer;
    if (type === "saveAnswer") return this.answer;
    throw new Error(`unexpected ${type}`);
  };

  of(type) {
    return this.calls.filter((call) => call.type === type).map((call) => call.payload);
  }
}

function harness() {
  const browser = new FakeBrowser({
    storage: {
      [security.OVERLAY_CONFIG_KEY]: { version: 2, revision: 5, enabled: true },
      [security.OVERLAY_REVISION_FLOOR_KEY]: 5,
      [security.SAVE_CONSENT_KEY]: true,
    },
    granted: [...security.GLOBAL_PERMISSION_PATTERNS],
    tabs: [{ id: 42 }],
  });
  const native = new FakeNative();
  const notified = [];
  const clock = { now: 1000 };
  /** Called again, it is the same browser with a restarted worker. */
  const worker = () =>
    new routes.OverlayRouter({
      lifecycle: new OverlayLifecycle({ browser }),
      runtimeId: RUNTIME_ID,
      native: native.send,
      session: browser.storage.session,
      notifyTop: async (tabId, message) => notified.push({ tabId, message }),
      scripting: browser.scripting,
      now: () => clock.now,
    });
  return { browser, native, notified, clock, worker, router: worker() };
}

const submit = (fields = {}) =>
  overlayMessage("submitLogin", {
    origin: ORIGIN,
    account: "alice",
    submitted: SECRET,
    isNew: false,
    ...fields,
  });
const ask = (origin = ORIGIN) => overlayMessage("requestOffer", { origin });
const answer = (fields = {}) =>
  overlayMessage("answerOffer", {
    origin: ORIGIN,
    offerId: "proposal-1",
    answer: "save",
    ...fields,
  });
const top = contentScriptSender;

test("a submitted login goes to the app, and nowhere else", async () => {
  const { browser, native, notified, router } = harness();
  const response = await router.dispatch(submit(), top());

  assert.deepEqual(response, { ok: true, type: "submitLoginResult" });
  assert.deepEqual(native.of("saveCapture"), [
    { origin: ORIGIN, username: "alice", submittedPassword: SECRET, isNewPassword: false },
  ]);
  const kept = JSON.stringify([browser.store, browser.sessionStore, notified]);
  assert.ok(kept.includes("proposal-1"), "the id survives a worker restart");
  assert.ok(!kept.includes(SECRET) && !kept.includes("alice"));
  assert.deepEqual(notified, [
    { tabId: 42, message: { channel: security.CHANNEL, type: "offerReady" } },
  ]);
});

test("the page is told the same whether or not there is something to ask", async () => {
  const { native, notified, router } = harness();
  const offered = await router.dispatch(submit(), top());
  native.proposalId = null;
  assert.deepEqual(await router.dispatch(submit(), top()), offered);
  assert.equal(notified.length, 1);
  assert.deepEqual(await router.dispatch(ask(), top()), { ok: true, type: "offerResult" });
});

test("without the capability no password leaves the worker", async () => {
  const { native, router } = harness();
  native.capabilities = ["generatePendingEntryV1"];
  await router.dispatch(submit(), top());
  await router.dispatch(
    overlayMessage("rememberAccount", { origin: ORIGIN, account: "alice" }),
    top()
  );
  assert.deepEqual(native.of("saveCapture"), []);
  assert.equal((await router.dispatch(ask(), top())).rememberedAccount, undefined);
});

test("without the user's yes nothing is read, kept or asked", async () => {
  const { browser, native, worker } = harness();
  const everything = [
    submit(),
    overlayMessage("rememberAccount", { origin: ORIGIN, account: "alice" }),
    ask(),
    answer(),
  ];
  const key = security.SAVE_CONSENT_KEY;
  const all = async (to) => Promise.all(everything.map((m) => to.dispatch(m, top())));
  const greet = (to) => to.dispatch(overlayMessage("bootstrap", { origin: ORIGIN }), top());

  // An update finds the overlay on and nobody asked yet; then a refusal; then
  // values that are no yes. A new worker each time: it has nothing in memory.
  for (const choice of [undefined, false, "true", 1, null]) {
    if (choice === undefined) delete browser.store[key];
    else browser.store[key] = choice;
    const fresh = worker();
    const hello = await greet(fresh);
    assert.equal(hello.ok, true, "autofill does not depend on it");
    assert.equal(hello.saving, false);
    for (const response of await all(fresh)) assert.equal(response.error.code, "disabled");
  }
  assert.deepEqual(native.calls, []);

  browser.store[key] = true;
  const agreed = worker();
  assert.equal((await greet(agreed)).saving, true);
  await agreed.dispatch(submit(), top());
  assert.equal((await worker().dispatch(ask(), top())).offer.id, "proposal-1");

  // Turned off later, seen at once by a worker that had it on.
  browser.store[key] = false;
  for (const response of await all(agreed)) assert.equal(response.error.code, "disabled");
  assert.equal(native.of("saveCapture").length, 1);
  assert.deepEqual(native.of("saveAnswer"), []);
});

test("an old host, or one with an old app, is a quiet no", async () => {
  for (const hello of [
    { ok: false, error: { code: "no_host" } },
    { ok: true, data: {} },
    { ok: true, data: { capabilities: "saveCredentialV1" } },
  ]) {
    const { browser, native, notified, router } = harness();
    const send = native.send;
    router._native = async (type, payload) =>
      type === "hello" ? hello : send(type, payload);
    assert.deepEqual(await router.dispatch(submit(), top()), {
      ok: true,
      type: "submitLoginResult",
    });
    assert.deepEqual(native.calls, []);
    assert.deepEqual(notified, []);
    assert.deepEqual(browser.sessionStore, {});
  }
  // The app was replaced by an older one while a proposal was waiting.
  const { native, router } = harness();
  await router.dispatch(submit(), top());
  native.offer = { ok: false, error: { code: "unsupported_type" } };
  native.answer = native.offer;
  assert.deepEqual(await router.dispatch(ask(), top()), { ok: true, type: "offerResult" });
  assert.equal((await router.dispatch(answer(), top())).ok, false);
});

test("a login in a frame and one in the page replace each other", async () => {
  const { native, router } = harness();
  const frame = top({ frameId: 3, topUrl: "https://example.com/" });
  await router.dispatch(submit(), frame);
  native.proposalId = "proposal-2";
  await router.dispatch(submit({ account: "bob" }), top());
  assert.equal(native.of("saveCapture")[1].proposalId, "proposal-1");
  assert.equal((await router.dispatch(ask(), top())).offer.id, "proposal-2");
  assert.equal((await router.dispatch(answer(), top())).error.code, "forbidden");
  native.proposalId = "proposal-3";
  await router.dispatch(submit(), frame);
  assert.equal(native.of("saveCapture")[2].proposalId, "proposal-2");
  assert.equal((await router.dispatch(ask(), top())).offer.id, "proposal-3");
});

test("a login in a frame waits while that frame still shows its form", async (t) => {
  const { browser, native, router, worker } = harness();
  const frame = new FakePage({ url: `${ORIGIN}/login` });
  const field = frame.document.createElement("input");
  field.setAttribute("type", "password");
  frame.document.body.appendChild(field);
  await frame.inject();
  const asked = [];
  const answers = ({ func, args }) =>
    vm.runInContext(`(${func})(...${JSON.stringify(args)})`, frame.context);
  let run = answers;
  // Frame id to origin, as the browser has them now.
  let frames = { 3: ORIGIN };
  browser.scripting.executeScript = async (injection) => {
    const { frameIds: wanted, allFrames } = injection.target;
    if (allFrames) {
      assert.equal(injection.injectImmediately, true, "a list must not wait for a load");
      list = injection.func;
      return Object.entries({ 0: ORIGIN, ...frames }).map(([id, result]) => ({
        frameId: Number(id),
        result,
      }));
    }
    asked.push(injection);
    if (!(wanted[0] in frames)) throw new Error("No frame with that id");
    return [{ frameId: wanted[0], result: await run(injection) }];
  };
  const askedFrames = () => asked.splice(0).flatMap(({ target }) => target.frameIds);
  let list;
  const waiting = async (from = router) => (await from.dispatch(ask(), top())).offer.waiting;

  await router.dispatch(submit(), top({ frameId: 3, topUrl: `${ORIGIN}/` }));
  assert.equal(await waiting(), true);
  assert.deepEqual(asked[0].target, { tabId: 42, frameIds: [3] });
  assert.deepEqual(asked[0].args, [{ kind: "save", isNew: false }]);
  assert.equal(await waiting(worker()), true, "a restarted worker still knows the frame");

  field.remove();
  assert.equal(await waiting(), undefined);

  // Nothing of ours in that document, or no answer: not known to be over.
  run = () => null;
  assert.equal(await waiting(), true);
  t.mock.timers.enable({ apis: ["setTimeout"] });
  run = () => new Promise(() => {});
  const late = waiting();
  for (let i = 0; i < 20; i += 1) await new Promise((resolve) => setImmediate(resolve));
  t.mock.timers.tick(2000);
  assert.equal(await late, true);
  t.mock.timers.reset();

  // The page moved on, and its frames with it.
  run = answers;
  frame.document.body.appendChild(field);
  frames = {};
  assert.equal(await waiting(), undefined);
  // Or it was loaded again, and the same login stands in a new frame.
  frames = { 7: ORIGIN };
  assert.equal(await waiting(), true);

  // A frame of another site says nothing, and is not even asked: it may never
  // finish loading. The same once the login's own frame went there.
  const loading = new Promise(() => {});
  run = (injection) => (injection.target.frameIds[0] === 7 ? loading : answers(injection));
  for (const gone of ["https://ads.test", "null", "http://example.com", undefined]) {
    asked.length = 0;
    frames = { 7: gone };
    assert.equal(await waiting(), undefined, `${gone} in another frame`);
    frames = { 3: gone, 7: "https://ads.test" };
    assert.equal(await waiting(), undefined, `${gone} in the login's frame`);
    assert.deepEqual(askedFrames(), []);
  }
  // While its own frame stands, the others do not matter.
  frames = { 3: ORIGIN, 7: ORIGIN };
  assert.equal(await waiting(), true);
  assert.deepEqual(askedFrames(), [3]);
  assert.equal(native.of("saveOffer").every((call) => call.pageOrigin === ORIGIN), true);

  // Another host of the site may show the refused login, in the same frame or
  // in a new one. The app says which hosts those are.
  run = answers;
  const send = native.send;
  const verdicts = {
    "https://login.example.com": native.offer,
    "https://slow.example.com": { ok: false, error: { code: "timeout" } },
    "https://other.example.com": { ok: false, error: { code: "forbidden" } },
  };
  router._native = async (type, payload) => verdicts[payload.pageOrigin] ?? send(type, payload);
  for (const id of [3, 7]) {
    frames = { [id]: "https://login.example.com" };
    assert.equal(await waiting(), true);
    frames = { [id]: "https://slow.example.com" };
    assert.equal(await waiting(), true, "no answer is not a no");
    frames = { [id]: "https://other.example.com" };
    assert.equal(await waiting(), undefined);
  }
  // Each question starts a process: a page cannot ask for any number of them.
  native.calls.length = 0;
  frames = Object.fromEntries([11, 12, 13, 14, 15].map((n) => [n, `https://h${n}.example.com`]));
  assert.equal(await waiting(), true);
  assert.equal(native.of("saveOffer").length, 1);

  // Its own frame on the login's origin answers alone.
  native.calls.length = 0;
  field.remove();
  frames = { 3: ORIGIN, ...frames };
  assert.equal(await waiting(), undefined, "beside more than four other hosts");
  assert.equal(native.of("saveOffer").length, 1);
  frame.document.body.appendChild(field);

  frames = { 7: ORIGIN };
  run = () => {
    throw new Error("Cannot access contents of the page.");
  };
  assert.equal(await waiting(), true);

  // What a frame counts as: its page, or the one a new frame still waits for.
  const at = (globals) =>
    vm.runInNewContext(`window = globalThis; (${list})()`, { URL, ...globals });
  const blank = { location: { origin: "null" }, frameElement: { src: `${ORIGIN}/login` } };
  assert.equal(at({ ...blank, navigation: { currentEntry: null } }), ORIGIN);
  assert.equal(at({ ...blank, navigation: { currentEntry: {} } }), "null");
  assert.equal(at({ location: { origin: ORIGIN }, navigation: { currentEntry: {} } }), ORIGIN);
  assert.equal(
    at({ location: { origin: "null" }, frameElement: { src: "" }, navigation: { currentEntry: null } }),
    "null"
  );

  // A login of the page itself asks no frame.
  run = answers;
  asked.length = 0;
  await router.dispatch(submit(), top());
  assert.equal(await waiting(), undefined);
  assert.deepEqual(asked, []);
});

test("the switch, the scheme and the sender's own origin gate every type", async () => {
  const { browser, native, router } = harness();
  const http = "http://example.com";
  for (const message of [submit({ origin: http }), ask(http), answer({ origin: http })]) {
    const refused = await router.dispatch(message, top({ frameUrl: `${http}/login` }));
    assert.equal(refused.error.code, "unsupported_capability");
  }
  // A frame claiming another origin, and a type sent from the popup.
  const evil = top({ frameUrl: "https://evil.test/", topUrl: ORIGIN, frameId: 3 });
  assert.equal((await router.dispatch(submit(), evil)).error.code, "forbidden");
  assert.equal((await router.dispatch(submit(), extensionPageSender())).error.code, "forbidden");
  browser.store[security.OVERLAY_CONFIG_KEY] = { version: 2, revision: 5, enabled: false };
  assert.equal((await router.dispatch(submit(), top())).error.code, "disabled");
  assert.deepEqual(native.calls, []);
});

test("a login with other fields, or an empty password, is refused", async () => {
  const { native, router } = harness();
  for (const message of [
    submit({ submitted: "" }),
    submit({ submitted: "x".repeat(1025) }),
    submit({ password: "x" }),
    submit({ isNew: "yes" }),
  ]) {
    assert.equal((await router.dispatch(message, top())).error.code, "invalid_request");
  }
  assert.deepEqual(native.calls, []);
});

test("the page after the login waits for the login still on its way", async () => {
  const { native, router } = harness();
  let arrive;
  native.captureGate = new Promise((resolve) => (arrive = resolve));
  const sent = router.dispatch(submit(), top());
  const asked = router.dispatch(ask(), top({ frameUrl: `${ORIGIN}/home` }));
  await new Promise((resolve) => setImmediate(resolve));
  arrive();
  await sent;
  assert.deepEqual((await asked).offer, {
    id: "proposal-1",
    kind: "save",
    host: "example.com",
    account: "alice",
    isNew: false,
  });
});

test("an offer survives a worker restart and a move inside the site", async () => {
  const { native, router, worker } = harness();
  await router.dispatch(submit(), top());
  const page = "https://app.example.com";
  const response = await worker().dispatch(ask(page), top({ frameUrl: `${page}/` }));
  assert.equal(response.offer.host, "example.com");
  assert.deepEqual(native.of("saveOffer"), [
    { origin: ORIGIN, proposalId: "proposal-1", pageOrigin: page },
  ]);
});

test("another site in the same tab learns nothing and the offer is kept", async () => {
  const { native, router } = harness();
  await router.dispatch(submit(), top());
  const shown = native.offer;
  native.offer = { ok: false, error: { code: "forbidden" } };
  const evil = "https://evil.test";
  assert.deepEqual(await router.dispatch(ask(evil), top({ frameUrl: evil })), {
    ok: true,
    type: "offerResult",
  });
  native.offer = shown;
  assert.ok((await router.dispatch(ask(), top())).offer);
});

test("another tab, or a frame, gets no offer and cannot answer one", async () => {
  const { native, router } = harness();
  await router.dispatch(submit(), top());
  for (const sender of [top({ tabId: 7 }), top({ frameId: 3 })]) {
    assert.equal((await router.dispatch(ask(), sender)).offer, undefined);
    assert.equal((await router.dispatch(answer(), sender)).error.code, "forbidden");
  }
  assert.equal(
    (await router.dispatch(answer({ offerId: "guess" }), top())).error.code,
    "forbidden"
  );
  assert.deepEqual(native.of("saveAnswer"), []);
});

test("an answer is passed on once", async () => {
  const { native, router } = harness();
  await router.dispatch(submit(), top());
  assert.deepEqual(await router.dispatch(answer(), top()), {
    ok: true,
    type: "answerResult",
    result: "saved",
  });
  assert.equal((await router.dispatch(answer(), top())).error.code, "forbidden");
  assert.deepEqual(native.of("saveAnswer"), [
    { origin: ORIGIN, proposalId: "proposal-1", answer: "save" },
  ]);
});

test("a vault locked under the banner is reported as locked", async () => {
  const { native, router } = harness();
  await router.dispatch(submit(), top());
  native.answer = { ok: false, error: { code: "app_bridge_unavailable" } };
  assert.equal((await router.dispatch(answer(), top())).error.code, "locked");
});

test("a second attempt names the proposal it replaces", async () => {
  const { native, router } = harness();
  await router.dispatch(submit(), top());
  await router.dispatch(submit(), top());
  assert.equal(native.of("saveCapture")[1].proposalId, "proposal-1");
});

test("the name of a first step serves the same tab and origin, for a while", async () => {
  const { native, router, clock } = harness();
  const remember = () =>
    router.dispatch(
      overlayMessage("rememberAccount", { origin: ORIGIN, account: "alice" }),
      top()
    );
  await remember();
  assert.equal((await router.dispatch(ask(), top())).rememberedAccount, "alice");
  const evil = "https://evil.test";
  assert.equal(
    (await router.dispatch(ask(evil), top({ frameUrl: evil }))).rememberedAccount,
    undefined
  );
  assert.equal(
    (await router.dispatch(ask(), top({ tabId: 7 }))).rememberedAccount,
    undefined
  );
  await router.dispatch(submit({ account: "" }), top());
  assert.equal(native.of("saveCapture")[0].username, "alice");

  await remember();
  clock.now += 5 * 60 * 1000;
  await router.dispatch(submit({ account: "" }), top());
  assert.equal(native.of("saveCapture")[1].username, "");
});

test("a host that said it can save is not asked again before each login", async () => {
  const { native, worker } = harness();
  const router = worker();
  const send = native.send;
  router._native = (type, payload) =>
    type === "overlayQueryCredentials" ? { ok: false, error: { code: "x" } } : send(type, payload);
  // The focus on the field already asks the host what it can do.
  await router.dispatch(requestMatchesMessage(), top());
  await router.dispatch(submit(), top());
  await router.dispatch(submit(), top());
  assert.equal(native.of("hello").length, 1);
  assert.equal(native.of("saveCapture").length, 2);
});

test("a host that stopped saving since, as when the vault locks, gets no login", async () => {
  const { native, router } = harness();
  const send = native.send;
  router._native = (type, payload) =>
    type === "overlayQueryCredentials" ? { ok: false, error: { code: "x" } } : send(type, payload);
  await router.dispatch(submit(), top());
  native.capabilities = [];
  await router.dispatch(requestMatchesMessage(), top());
  await router.dispatch(submit(), top());
  assert.equal(native.of("saveCapture").length, 1);
});

test("one slow answer about what the host can do does not lose a login", async () => {
  const { native, router } = harness();
  const send = native.send;
  let slow = 1;
  router._native = async (type, payload) =>
    type === "hello" && slow-- > 0
      ? { ok: false, error: { code: "timeout" } }
      : send(type, payload);
  await router.dispatch(submit(), top());
  assert.equal((await router.dispatch(ask(), top())).offer.id, "proposal-1");
});

test("closing the tab, or turning the overlay off, drops the proposal", async () => {
  const { browser, native, router } = harness();
  await router.dispatch(submit(), top());
  await router.forgetSaves(42);
  await router.dispatch(submit(), top());
  await router.forgetSaves();
  assert.deepEqual(
    native.of("saveAnswer").map((call) => call.answer),
    ["drop", "drop"]
  );
  assert.ok(!JSON.stringify(browser.sessionStore).includes("proposal-1"));
});
