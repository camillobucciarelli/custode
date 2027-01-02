// "Save this account?", page side: what counts as submitting a login, and a
// banner only the user can answer.

"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

const { FakePage, FakeEvent } = require("./fake_page.js");
const { APPROVED, loginPage, matchesResult, fillResult } = require("./session_helpers.js");

/** The user agreed to saving. */
const SAVING = { ...APPROVED, saving: true };
const SECRET = ["zz", "typed"].join("-");

function build(doc, [tag, attrs = {}, children = []], made) {
  const el = doc.createElement(tag);
  for (const [name, value] of Object.entries(attrs)) {
    if (name === "text") el.textContent = value;
    else if (name === "value") el.value = value;
    else el.setAttribute(name, value);
  }
  if (attrs.id) made[attrs.id] = el;
  for (const child of children) el.appendChild(build(doc, child, made));
  return el;
}

const user = ["input", { id: "u", type: "text", autocomplete: "username", value: "alice" }];
const pw = (id = "p", attrs = {}) => ["input", { id, type: "password", value: SECRET, ...attrs }];
const go = ["button", { id: "go", type: "submit", text: "Sign in" }];
const login = [["form", { id: "f" }, [user, pw(), go]]];
const OFFER = Object.freeze({
  id: "offer-1",
  kind: "save",
  host: "example.com",
  account: "alice",
  isNew: false,
});

async function world({ dom = login, url = "https://example.com/login", offer, remembered, bootstrap = SAVING } = {}) {
  const state = { bootstrap, offer, answer: { ok: true, type: "answerResult", result: "saved" } };
  const page = new FakePage({
    url,
    respond: async (m) => {
      if (m.type === "bootstrap") return state.bootstrap;
      if (m.type === "requestMatches") return matchesResult(m);
      if (m.type === "fill") return fillResult(m);
      if (m.type === "requestOffer") {
        return {
          ok: true,
          type: "offerResult",
          ...(remembered ? { rememberedAccount: remembered } : {}),
          ...(state.offer ? { offer: state.offer } : {}),
        };
      }
      if (m.type === "answerOffer") return state.answer;
      return { ok: true };
    },
  });
  const made = {};
  for (const node of dom) page.document.body.appendChild(build(page.document, node, made));
  await page.inject();
  const shown = (id) => page.allElements().find((el) => el.id === id);
  const said = (id) => shown(id).getAttribute("data-text");
  /** The user has had the banner in front of them long enough. */
  const arm = () => {
    page.reportVisibility(true);
    page.advanceTime(600);
  };
  const logins = () =>
    page.sentOfType("submitLogin").map(({ account, submitted, isNew }) => ({
      account,
      submitted,
      isNew,
    }));
  return { page, made, state, shown, said, arm, logins };
}

/** Without waiting for answers, unlike `page.settle`. */
const turn = () => new Promise((resolve) => setTimeout(resolve, 10));
const submitEvent = () =>
  new FakeEvent("submit", { bubbles: true, cancelable: true, isTrusted: true });

// -- reading a login ---------------------------------------------------------

test("a click on the button, and Enter in a field, each send the login once", async () => {
  const clicked = await world();
  await clicked.page.click(clicked.made.go);
  assert.deepEqual(clicked.logins(), [{ account: "alice", submitted: SECRET, isNew: false }]);

  const entered = await world();
  await entered.page.focus(entered.made.p);
  await entered.page.pressKey("Enter");
  assert.equal(entered.logins().length, 1);
});

test("events made by the page send nothing", async () => {
  const { page, made, logins } = await world();
  page.userActive = true;
  for (const [el, type] of [
    [made.go, "click"],
    [made.p, "keydown"],
    [made.f, "submit"],
  ]) {
    el.dispatchEvent(new FakeEvent(type, { bubbles: true, composed: true, key: "Enter" }));
  }
  await page.settle();
  assert.deepEqual(logins(), []);
});

test("a trusted submit counts only right after the user did something", async () => {
  const { page, made, logins } = await world();
  // `requestSubmit()` from a script fires a trusted event.
  made.f.dispatchEvent(submitEvent());
  assert.deepEqual(logins(), []);
  page.userActive = true;
  made.f.dispatchEvent(submitEvent());
  await page.settle();
  assert.equal(logins().length, 1);
});

test("plain http and unsupported frames send nothing", async () => {
  const unsupported = { ...SAVING, frameSupport: "unsupported" };
  for (const options of [{ url: "http://example.com/login" }, { bootstrap: unsupported }]) {
    const { page, made, logins } = await world(options);
    await page.click(made.go);
    assert.deepEqual(logins(), []);
    assert.deepEqual(page.sentOfType("requestOffer"), []);
  }
});

test("a show-password button submits nothing, and the shown password still counts", async () => {
  const eye = ["button", { id: "eye", type: "button", text: "Show" }];
  const { page, made, logins } = await world({ dom: [["form", {}, [user, pw(), eye, go]]] });
  await page.focus(made.p);
  await page.click(made.eye);
  assert.deepEqual(logins(), []);
  made.p.setAttribute("type", "text");
  await page.click(made.go);
  assert.deepEqual(logins(), [{ account: "alice", submitted: SECRET, isNew: false }]);
});

test("a change of password sends the new one", async () => {
  const change = (confirm) => [
    [
      "form",
      {},
      [
        pw("old", { name: "current", value: "was" }),
        pw("new", { name: "new" }),
        pw("again", { name: "confirm", value: confirm }),
        go,
      ],
    ],
  ];
  const right = await world({ dom: change(SECRET) });
  await right.page.click(right.made.go);
  assert.deepEqual(right.logins(), [{ account: "", submitted: SECRET, isNew: true }]);

  const wrong = await world({ dom: change("other") });
  await wrong.page.click(wrong.made.go);
  assert.deepEqual(wrong.logins(), []);
});

test("a password generated by Custode is sent like a typed one", async () => {
  const { page, password, handlers } = await loginPage({ signup: true, bootstrap: SAVING });
  handlers.matches = (m) => matchesResult(m, { items: [], generateAvailable: true });
  await page.focus(password);
  await page.click(page.allElements().find((el) => el.id === "kv-generate"));
  assert.notEqual(password.value, "");
  await page.focus(password);
  await page.pressKey("Enter");
  const [sent] = page.sentOfType("submitLogin");
  assert.equal(sent.submitted, password.value);
  assert.equal(sent.isNew, true);
});

test("a formless login is read, an empty password is not", async () => {
  const button = ["div", { id: "go", role: "button", text: "Sign in" }];
  const { page, made, logins } = await world({
    dom: [["div", {}, [["div", {}, [user]], ["div", {}, [pw()]], button]]],
  });
  made.p.value = "";
  await page.click(made.go);
  assert.deepEqual(logins(), []);
  made.p.value = SECRET;
  await page.click(made.go);
  assert.equal(logins().length, 1);
});

test("nothing is read, and nothing listens, until the user agreed to saving", async () => {
  const { page, made, state, logins } = await world({ bootstrap: APPROVED, offer: OFFER });
  await page.click(made.go);
  page.userActive = true;
  made.f.dispatchEvent(submitEvent());
  await page.deliver({ channel: "keyvault-overlay-v1", type: "offerReady" });
  await page.tick();
  assert.deepEqual(logins(), []);
  assert.deepEqual(page.sentOfType("rememberAccount"), []);
  assert.deepEqual(page.sentOfType("requestOffer"), []);

  // The choice reaches an open page, both ways, and autofill stays.
  const choose = async (bootstrap) => {
    state.bootstrap = bootstrap;
    await page.deliver({ channel: "keyvault-overlay-v1", type: "teardown" });
  };
  await choose(SAVING);
  await page.click(made.go);
  assert.equal(logins().length, 1);
  page.advanceTime(2000);
  await choose(APPROVED);
  await page.click(made.go);
  assert.equal(logins().length, 1);
  await page.focus(made.p);
  assert.ok(page.sentOfType("requestMatches").length > 0);
});

test("turning saving off takes the banner away before the worker answers", async () => {
  const { page } = await world({ dom: [], offer: OFFER });
  await page.tick();
  assert.equal(page.overlayHosts().length, 1);
  page.respond = () => new Promise(() => {});
  void page.deliver({ channel: "keyvault-overlay-v1", type: "teardown" });
  await turn();
  assert.equal(page.overlayHosts().length, 0);
});

/** `count` filled inputs around a button, as in a spreadsheet or a list. */
const grid = (count, extra = [], attrs = {}) => [
  [
    "div",
    {},
    [
      ...Array.from({ length: count }, (_, at) => [
        "label",
        { text: `Item ${at}` },
        [["input", { name: `c${at}`, value: String(at), ...attrs }]],
      ]),
      ...extra,
      ["button", { id: "go", type: "button", text: "+" }],
    ],
  ],
];

test("a press among many inputs does not read the page once per input", async () => {
  const work = async (dom) => {
    const { page, made } = await world({ dom });
    Object.assign(page.domWork, { nodes: 0, attributes: 0, queries: 0 });
    await page.click(made.go);
    return page.domWork;
  };
  // Nothing typed: the browser lists the inputs once, and that is all.
  const empty = await work(grid(50, [], { value: "" }));
  assert.equal(empty.queries, 1);
  assert.ok(empty.nodes < 10, `${empty.nodes} nodes walked`);
  assert.deepEqual(await work(grid(1000, [], { value: "" })), empty);
  // A large grid costs the same, whatever its inputs hold or look like.
  for (const attrs of [{}, { type: "email" }, { name: "username" }]) {
    const large = await work(grid(1000, [], attrs));
    assert.deepEqual(large, empty, JSON.stringify(attrs));
  }
  // One user name in a small one: its surroundings, a few times over.
  const nodes = 2 * 50 + 10;
  const step = await work([["div", { id: "login" }, grid(50, [user])]]);
  assert.ok(step.nodes > 50 && step.nodes < 4 * nodes, `${step.nodes} nodes walked`);
  const inForm = await work([["form", {}, grid(50, [], { type: "email" })]]);
  assert.ok(inForm.nodes < 10, `${inForm.nodes} nodes walked`);
});

test("a focus reads the labels of few inputs, however many there are", async () => {
  const read = async (count) => {
    const { page } = await world({ dom: grid(count), bootstrap: APPROVED });
    const [input] = page.allElements().filter((el) => el.tagName === "INPUT");
    page.domWork.labels = 0;
    await page.focus(input);
    return page.domWork.labels;
  };
  assert.equal(await read(200), await read(20));
});

test("a login next to many other inputs is still read", async () => {
  const { page, made, logins } = await world({
    dom: [["div", {}, [...grid(300).map(([tag, , rows]) => [tag, {}, rows.slice(0, -1)]),
      ["div", {}, [user, pw(), ["button", { id: "go", text: "Sign in" }]]]]]],
  });
  await page.click(made.go);
  assert.equal(logins().length, 1);
});

test("buttons that give up on a login, and payments, send nothing", async () => {
  const around = (...fields) => [["div", {}, fields]];
  const press = (text) => ["div", { id: "go", role: "button", text }];
  const pin = (attrs) => ["input", { id: "p", type: "password", value: SECRET, ...attrs }];
  for (const dom of [
    around(user, pw(), press("Forgot password?")),
    around(user, pw(), press("Password dimenticata?")),
    around(user, pw(), press("Cancel")),
    around(pin({ name: "pin", placeholder: "Authorise with your PIN" }), press("Confirm payment")),
    around(
      ["input", { name: "holder", placeholder: "Name on card", value: "A" }],
      pin({ name: "sec", placeholder: "Security number" }),
      press("Pay")
    ),
    around(["input", { autocomplete: "cc-name", value: "A" }], pw(), press("Pay")),
  ]) {
    const { page, made, logins } = await world({ dom });
    await page.click(made.go);
    assert.deepEqual(logins(), [], JSON.stringify(dom));
  }
  // As a submit button of the form, too: then the browser sends a submit event.
  const form = [["form", { id: "f" }, [user, pw(), ["button", { id: "go", text: "Forgot password?" }]]]];
  const inForm = await world({ dom: form });
  inForm.page.userActive = true;
  await inForm.page.click(inForm.made.go);
  inForm.made.f.dispatchEvent(Object.assign(submitEvent(), { submitter: inForm.made.go }));
  await inForm.page.settle();
  assert.deepEqual(inForm.logins(), []);
  const spinner = pw("p", { name: "spinner-password" });
  const { page, made, logins } = await world({ dom: around(user, spinner, press("Reset password")) });
  await page.click(made.go);
  assert.equal(logins().length, 1);
});

test("a login in two steps keeps the name, in one page and across two", async () => {
  const first = await world({ dom: [["form", { id: "login" }, [user, go]]] });
  await first.page.click(first.made.go);
  assert.equal(first.page.sentOfType("rememberAccount")[0].account, "alice");
  assert.deepEqual(first.logins(), []);
  const form = first.made.u.parentNode;
  first.made.u.remove();
  form.appendChild(build(first.page.document, pw(), first.made));
  await first.page.click(first.made.go);
  assert.equal(first.logins()[0].account, "alice");

  const second = await world({ dom: [["form", {}, [pw(), go]]], remembered: "alice" });
  await second.page.click(second.made.go);
  assert.equal(second.logins()[0].account, "alice");
});

test("the name repeated in a hidden field is used", async () => {
  const hidden = ["input", { id: "h", type: "hidden", autocomplete: "username", value: "bob" }];
  const { page, made, logins } = await world({
    dom: [["form", {}, [hidden, pw(), go]]],
    remembered: "alice",
  });
  await page.click(made.go);
  assert.equal(logins()[0].account, "bob");
});

// -- the banner --------------------------------------------------------------

test("the page after a login shows site and name, and never a password", async () => {
  const { page, said } = await world({ dom: [], offer: OFFER });
  await page.tick();
  assert.equal(said("kv-save-site"), "example.com");
  assert.equal(said("kv-save-account"), "alice");
  assert.equal(said("kv-save-accept"), "Save");
  const [host] = page.overlayHosts();
  assert.equal(host.shadowRoot, null);
  assert.deepEqual([...host._attributes.keys()].sort(), ["lang", "popover"]);
});

test("an update says so, and does not promise the old password is kept", async () => {
  const { page, state, shown, said, arm } = await world({ dom: [], offer: { ...OFFER, kind: "update" } });
  await page.tick();
  assert.equal(said("kv-save-accept"), "Update");
  arm();
  state.answer = { ...state.answer, result: "updated" };
  await page.click(shown("kv-save-accept"));
  await turn();
  assert.equal(page.sentOfType("answerOffer")[0].answer, "update");
  // The vault's history limits may drop it.
  assert.equal(said("kv-save-title"), "Password updated in Custode.");
});

test("nothing is proposed while the login form still stands", async () => {
  const { page, made, state, shown } = await world();
  await page.click(made.go);
  state.offer = OFFER;
  await page.deliver({ channel: "keyvault-overlay-v1", type: "offerReady" });
  await page.tick();
  assert.equal(shown("kv-save-title"), undefined);
  // A single-page app takes the form away once the login worked.
  made.f.remove();
  await page.tick();
  assert.ok(shown("kv-save-title"));
});

test("a login in a frame is proposed once that frame is done with it", async () => {
  const { page, state, shown } = await world({ dom: [], offer: { ...OFFER, waiting: true } });
  await page.tick();
  assert.equal(shown("kv-save-title"), undefined);
  state.offer = OFFER;
  page.advanceTime(5000);
  await page.tick();
  await page.tick();
  assert.ok(shown("kv-save-title"));
});

test("a change of password is proposed beside its form, unless marked wrong", async () => {
  const dom = [["form", {}, [pw("old", { name: "current" }), pw("new", { name: "new" }), go]]];
  const { page, made, shown } = await world({ dom, offer: { ...OFFER, kind: "update", isNew: true } });
  made.new.setAttribute("aria-invalid", "true");
  await page.tick();
  assert.equal(shown("kv-save-title"), undefined);
  made.new.removeAttribute("aria-invalid");
  await page.tick();
  assert.ok(shown("kv-save-title"));
});

test("a login sent back to its first step is not proposed, a welcome page is", async () => {
  const step = [["form", { id: "login" }, [user, go]]];
  const back = await world({ dom: step, offer: { ...OFFER, kind: "update" } });
  await back.page.tick();
  assert.equal(back.shown("kv-save-title"), undefined);
  back.made.login.remove();
  await back.page.tick();
  assert.ok(back.shown("kv-save-title"));

  const newsletter = ["input", { type: "email", placeholder: "Email" }];
  const home = await world({
    url: "https://example.com/home",
    dom: [["form", { id: "newsletter" }, [newsletter]]],
    offer: OFFER,
  });
  await home.page.tick();
  assert.ok(home.shown("kv-save-title"));
});

test("a form put away by the page is over, one merely scrolled away is not", async () => {
  const { page, made } = await world();
  const unfinished = () =>
    page.context.__keyVaultOverlayInstanceV1.looksUnfinished({ kind: "save", isNew: false });
  const at = (right, bottom) => ({ x: 0, y: 0, left: 0, top: 0, width: 9, height: 9, right, bottom });
  assert.equal(unfinished(), true);
  const frame = page.document.createElement("iframe");
  const fields = [made.p, made.u];
  const each = (set) => fields.forEach(set);

  each((el) => (el.checkVisibility = (options) => options.checkVisibilityCSS !== true));
  assert.equal(unfinished(), false, "visibility: hidden");
  each((el) => delete el.checkVisibility);
  each((el) => (el._rect = at(-9000, 40)));
  assert.equal(unfinished(), false, "off the left edge");
  each((el) => (el._rect = at(40, -9000)));
  assert.equal(unfinished(), false, "off the top edge");
  page.document.body.scrollTop = 9100;
  assert.equal(unfinished(), true, "scrolled away");
  page.document.body.scrollTop = 0;
  each((el) => (el._rect = at(40, 40)));
  assert.equal(unfinished(), true);

  // The same for the frame it is in, when its page is of this origin.
  page.window.frameElement = frame;
  page.window.parent = {};
  frame._rect = at(300, 300);
  assert.equal(unfinished(), true);
  frame.checkVisibility = () => false;
  assert.equal(unfinished(), false);
});

test("a sign-up that is still on screen was refused, marked or not", async () => {
  const dom = [["form", {}, [user, pw("p", { autocomplete: "new-password" }), go]]];
  const url = "https://example.com/register";
  const { page, made, state, shown } = await world({ dom, url });
  await page.click(made.go);
  state.offer = { ...OFFER, isNew: true };
  await page.deliver({ channel: "keyvault-overlay-v1", type: "offerReady" });
  await page.tick();
  assert.equal(shown("kv-save-title"), undefined);
  // The same form drawn again by the server, emptied.
  const again = await world({ dom, url, offer: { ...OFFER, isNew: true } });
  again.made.p.value = "";
  await again.page.tick();
  assert.equal(again.shown("kv-save-title"), undefined);
  // "Account created, please sign in."
  const after = await world({ offer: { ...OFFER, isNew: true } });
  await after.page.tick();
  assert.ok(after.shown("kv-save-title"));
});

test("a changed password still in its form waits, an emptied form does not", async () => {
  const dom = [["form", {}, [pw("old", { name: "current" }), pw("new", { name: "new" }), go]]];
  const { page, made, state, shown } = await world({ dom });
  await page.click(made.go);
  state.offer = { ...OFFER, kind: "update", isNew: true };
  await page.deliver({ channel: "keyvault-overlay-v1", type: "offerReady" });
  await page.tick();
  assert.equal(shown("kv-save-title"), undefined);
  made.new.value = "";
  await page.tick();
  assert.ok(shown("kv-save-title"));
});

test("a question the app no longer holds is taken back", async () => {
  for (const gone of [undefined, { ...OFFER, id: "offer-2", kind: "update" }]) {
    const { page, state, said } = await world({ dom: [], offer: OFFER });
    await page.tick();
    page.advanceTime(4000);
    await page.tick();
    assert.equal(page.sentOfType("requestOffer").length, 1);
    state.offer = gone;
    page.advanceTime(1000);
    await page.tick();
    assert.equal(page.sentOfType("requestOffer").length, 2);
    await page.tick();
    assert.equal(page.overlayHosts().length, gone ? 1 : 0);
    if (gone) assert.match(said("kv-save-title"), /Update/);
  }
});

test("an answer given while the app was being asked is not undone", async () => {
  const { page, shown } = await world({ dom: [], offer: OFFER });
  await page.tick();
  const respond = page.respond;
  let late;
  page.respond = (m) =>
    m.type === "requestOffer" ? new Promise((r) => (late = () => r(respond(m)))) : respond(m);
  page.advanceTime(5000);
  void page.tick();
  await turn();
  void page.click(shown("kv-save-later"));
  await turn();
  late();
  await page.settle();
  await page.tick();
  assert.equal(page.overlayHosts().length, 0);
});

test("a press on a refusal counts even if something of the page takes it", async () => {
  const sheet = ["div", { id: "sheet" }];
  const at = (x, y, isTrusted = true) =>
    Object.assign(new FakeEvent("click", { bubbles: true, composed: true, isTrusted }), {
      clientX: x,
      clientY: y,
    });
  const { page, made, shown } = await world({ dom: [sheet], offer: OFFER });
  await page.tick();
  const place = (id, left) =>
    (shown(id)._rect = { left, right: left + 50, top: 100, bottom: 120 });
  place("kv-save-accept", 0);
  place("kv-save-later", 60);
  place("kv-save-never", 120);
  for (const event of [at(10, 110), at(70, 300), at(70, 110, false)]) {
    made.sheet.dispatchEvent(event);
  }
  await page.settle();
  assert.equal(page.overlayHosts().length, 1);
  made.sheet.dispatchEvent(at(130, 110));
  await page.settle();
  assert.equal(page.overlayHosts().length, 0);
  // Not "never": what the user saw there is not certain.
  assert.deepEqual(page.sentOfType("answerOffer").map((m) => m.answer), ["dismiss"]);
});

test("a cover the browser has not reported yet still stops a save", async () => {
  const { page, shown, arm } = await world({ dom: [], offer: OFFER });
  await page.tick();
  await turn();
  arm();
  // A busy page draws no frames, so the last report is an old one.
  page.inSight = false;
  await page.click(shown("kv-save-accept"));
  await turn();
  assert.deepEqual(page.sentOfType("answerOffer"), []);
});

test("two presses on save answer once", async () => {
  const { page, shown, arm } = await world({ dom: [], offer: OFFER });
  await page.tick();
  arm();
  const accept = shown("kv-save-accept");
  await Promise.all([page.click(accept), page.click(accept)]);
  await turn();
  assert.equal(page.sentOfType("answerOffer").length, 1);
});

test("the page cannot search the banner for its words", async () => {
  const { page, shown } = await world({ dom: [], offer: OFFER });
  await page.tick();
  const box = shown("kv-save-title").parentNode;
  // `window.find()` sees text nodes, in a closed root too.
  assert.equal(box.textContent, "");
  const [style] = box.parentNode.childNodes;
  assert.match(style.textContent, /\[data-text\]::before\{content:attr\(data-text\);\}/);
});

test("only a real click on a banner in plain sight answers", async () => {
  const { page, shown, said, arm } = await world({ dom: [], offer: OFFER });
  await page.tick();
  const press = async () => {
    await page.click(shown("kv-save-accept"));
    await turn();
  };
  const none = (why) => assert.deepEqual(page.sentOfType("answerOffer"), [], why);

  page.advanceTime(5000);
  await press();
  none("the browser has not vouched for it");
  page.reportVisibility(true);
  await press();
  none("it only just appeared");
  page.advanceTime(600);
  page.reportVisibility(false, 1);
  await press();
  none("something covers it");
  page.reportVisibility(true, 0.5);
  page.advanceTime(600);
  await press();
  none("half of it is out of sight");
  arm();
  const box = shown("kv-save-title").parentNode;
  box._rect = { top: 400, left: 300 };
  await press();
  none("it was moved under the pointer");
  arm();
  shown("kv-save-accept").dispatchEvent(
    new FakeEvent("click", { bubbles: true, composed: true })
  );
  await turn();
  none("a script clicked");

  await press();
  assert.equal(page.sentOfType("answerOffer").length, 1);
  assert.equal(said("kv-save-title"), "Saved in Custode.");
  page.advanceTime(3000);
  await page.tick();
  assert.equal(page.overlayHosts().length, 0);
});

test("a save that fails says so and stays", async () => {
  for (const [answer, text] of [
    [{ ok: true, result: "failed" }, /could not write/],
    [{ ok: true, result: "changed" }, /changed in Custode/],
    [{ ok: true, result: "gone" }, /expired/],
    [{ ok: false, error: { code: "locked" } }, /locked/],
    [{ ok: true, result: "constructor" }, /went wrong/],
  ]) {
    const { page, state, shown, said, arm } = await world({ dom: [], offer: OFFER });
    state.answer = answer;
    await page.tick();
    arm();
    await page.click(shown("kv-save-accept"));
    await turn();
    page.advanceTime(10000);
    await page.tick();
    assert.match(said("kv-save-title"), text);
    await page.click(shown("kv-save-close"));
    assert.equal(page.overlayHosts().length, 0);
  }
});

test("not now and never close the banner", async () => {
  for (const [id, answer] of [
    ["kv-save-later", "dismiss"],
    ["kv-save-never", "never"],
  ]) {
    const { page, state, shown } = await world({ dom: [], offer: OFFER });
    state.answer = { ok: true, result: "dismissed" };
    await page.tick();
    // At once: refusing waits for nothing.
    await page.click(shown(id));
    assert.equal(page.sentOfType("answerOffer")[0].answer, answer);
    assert.equal(page.overlayHosts().length, 0);
  }
});

test("turning the overlay off, leaving the page and time all close it", async () => {
  for (const end of [
    (page) => page.firePagehide(),
    async (page) => {
      page.respond = async () => ({ ok: false, error: { code: "disabled" } });
      await page.deliver({ channel: "keyvault-overlay-v1", type: "teardown" });
    },
    async (page) => {
      page.advanceTime(5 * 60 * 1000);
      await page.tick();
    },
  ]) {
    const { page } = await world({ dom: [], offer: OFFER });
    await page.tick();
    assert.equal(page.overlayHosts().length, 1);
    await end(page);
    assert.equal(page.overlayHosts().length, 0);
  }
});
