// When the overlay appears: activation on an already-focused field, trusted
// click, shadow DOM, handshake retry, error states, field detection and
// injection into tabs that were already open.

"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

const { FakePage, FakeEvent } = require("./fake_page.js");
const { FakeBrowser } = require("./fake_browser.js");
const security = require("../overlay_security.js");
const { OverlayLifecycle } = require("../overlay_lifecycle.js");
const {
  APPROVED,
  PAGE_URL,
  matchesResult,
  fillResult,
  errorResult,
  overlayCount,
  optionRows,
  statusText,
} = require("./session_helpers.js");

/** `["input", {type: "password"}]` or `["form", {}, [...children]]`. */
function build(doc, [tag, attrs = {}, children = []], made) {
  const el = doc.createElement(tag);
  for (const [name, value] of Object.entries(attrs)) {
    if (name === "text") el.textContent = value;
    else el.setAttribute(name, value);
  }
  if (attrs.id) made[attrs.id] = el;
  for (const child of children) el.appendChild(build(doc, child, made));
  return el;
}

async function world({ url = PAGE_URL, dom = [], setup, bootstrap } = {}) {
  const handlers = {
    bootstrap: bootstrap ?? (() => APPROVED),
    matches: (m) => matchesResult(m),
    fill: (m) => fillResult(m),
  };
  const page = new FakePage({
    url,
    respond: async (m) => {
      if (m.type === "bootstrap") return handlers.bootstrap(m);
      if (m.type === "requestMatches") return handlers.matches(m);
      if (m.type === "fill") return handlers.fill(m);
      throw new Error(`unexpected ${m.type}`);
    },
  });
  const made = {};
  for (const node of dom) page.document.body.appendChild(build(page.document, node, made));
  setup?.(page, made);
  await page.inject();
  return { page, made, handlers };
}

const pw = (id = "p", extra = {}) => ["input", { id, type: "password", ...extra }];
const text = (id, extra = {}) => ["input", { id, type: "text", ...extra }];
const email = (id, extra = {}) => ["input", { id, type: "email", ...extra }];
const login = [["form", {}, [text("u", { autocomplete: "username" }), pw()]]];

// -- cause 1 -----------------------------------------------------------------

test("a field already focused at approval gets the overlay", async () => {
  const { page } = await world({
    dom: login,
    setup: (p, made) => (p.document.activeElement = made.p),
  });
  assert.equal(overlayCount(page), 1);
  assert.equal(page.sentOfType("requestMatches").length, 1);
});

test("a hidden document queries nothing until it becomes visible", async () => {
  const { page } = await world({
    dom: login,
    setup: (p, made) => {
      p.document.activeElement = made.p;
      p.document._visibilityState = "hidden";
    },
  });
  assert.equal(overlayCount(page), 0);
  await page.setVisibility("visible");
  assert.equal(overlayCount(page), 1);
});

test("a trusted click reopens on a focused field after Escape and after the TTL", async () => {
  const { page, made } = await world({ dom: login });
  await page.focus(made.p);
  await page.pressKey("Escape");
  assert.equal(overlayCount(page), 0);
  await page.click(made.p);
  assert.equal(overlayCount(page), 1);
  page.advanceTime(security.LIMITS.TOKEN_TTL_MS + 1);
  await page.tick();
  assert.equal(overlayCount(page), 0);
  await page.click(made.p);
  assert.equal(overlayCount(page), 1);
});

test("a page-synthesized click opens nothing", async () => {
  const { page, made } = await world({ dom: login });
  made.p.dispatchEvent(new FakeEvent("click", { bubbles: true, composed: true }));
  await page.settle();
  assert.equal(overlayCount(page), 0);
});

// -- cause 2 -----------------------------------------------------------------

test("open shadow root: focus, Tab between fields and fill all work", async () => {
  const made = {};
  const { page } = await world({
    setup: (p) => {
      const host = p.document.createElement("div");
      p.document.body.appendChild(host);
      const root = host.attachShadow({ mode: "open" });
      root.appendChild(build(p.document, login[0], made));
      made.host = host;
    },
  });
  // Chrome reports the HOST as document.activeElement.
  let focused = page.document.body;
  Object.defineProperty(page.document, "activeElement", {
    get: () => (focused.parentNode?.parentNode === made.host._shadow ? made.host : focused),
    set: (next) => (focused = next),
  });
  Object.defineProperty(made.host._shadow, "activeElement", {
    get: () => (focused.parentNode?.parentNode === made.host._shadow ? focused : null),
  });
  page._moveFocus = function (next) {
    const prev = focused;
    focused = next;
    const inside = (el) => el.parentNode?.parentNode === made.host._shadow;
    const shared = inside(prev) && inside(next) ? made.host._shadow : null;
    const fire = (el, type) =>
      el !== this.document.body &&
      this._propagate(el, new FakeEvent(type, { bubbles: true, composed: true, isTrusted: true }), shared);
    fire(prev, "focusout");
    fire(next, "focusin");
  };
  // `overlayCount` would also count the page's own shadow host.
  const open = () => overlayCount(page) - 1;
  await page.focus(made.u);
  assert.equal(open(), 1);
  await page.focus(made.p);
  assert.equal(open(), 1);
  // A real keydown targets the inner input, not the host.
  made.p.dispatchEvent(
    new FakeEvent("keydown", { bubbles: true, composed: true, cancelable: true, isTrusted: true, key: "ArrowDown" })
  );
  made.p.dispatchEvent(
    new FakeEvent("keydown", { bubbles: true, composed: true, cancelable: true, isTrusted: true, key: "Enter" })
  );
  await page.settle();
  assert.equal(made.u.value, "alice");
  assert.notEqual(made.p.value, "");
});

test("a page that stops focusin propagation still gets the overlay", async () => {
  const { page, made } = await world({ dom: [["form", { id: "f" }, [pw()]]] });
  made.f.addEventListener("focusin", (event) => event.stopPropagation());
  await page.focus(made.p);
  assert.equal(overlayCount(page), 1);
});

// -- cause 3 -----------------------------------------------------------------

test("a failed first handshake is retried once on focus, never in a loop", async () => {
  let calls = 0;
  const { page, made } = await world({
    dom: login,
    bootstrap: () => {
      calls += 1;
      if (calls === 1) throw new Error("worker asleep");
      return APPROVED;
    },
  });
  await page.focus(made.p);
  assert.equal(calls, 2);
  assert.equal(overlayCount(page), 1);

  let failures = 0;
  const dead = await world({
    dom: login,
    bootstrap: () => {
      failures += 1;
      throw new Error("worker gone");
    },
  });
  await dead.page.focus(dead.made.p);
  await dead.page.focus(dead.made.u);
  await dead.page.click(dead.made.p);
  assert.equal(failures, 2);
  assert.equal(overlayCount(dead.page), 0);
});

test("an explicit refusal is not retried", async () => {
  const { page, made } = await world({
    dom: login,
    bootstrap: () => ({ ok: false, error: { code: "disabled" } }),
  });
  await page.focus(made.p);
  assert.equal(page.sentOfType("bootstrap").length, 1);
});

// -- cause 4 -----------------------------------------------------------------

for (const code of ["rate_limited", "internal_error", "something_new", "extension_lost"]) {
  test(`error ${code} shows a generic state instead of vanishing`, async () => {
    const { page, made, handlers } = await world({ dom: login });
    handlers.matches = (m) => errorResult("matchesResult", code, m);
    await page.focus(made.p);
    assert.equal(overlayCount(page), 1);
    assert.match(statusText(page), /couldn't load/i);
  });
}

for (const code of ["disabled", "forbidden", "permission_missing", "invalid_request"]) {
  test(`authorization refusal ${code} still removes the overlay`, async () => {
    const { page, made, handlers } = await world({ dom: login });
    handlers.matches = (m) => errorResult("matchesResult", code, m);
    await page.focus(made.p);
    assert.equal(overlayCount(page), 0);
  });
}

// -- cause 5 -----------------------------------------------------------------

const OFFERED = {
  "email without autocomplete beside a password": [
    [["form", {}, [email("t", { name: "email" }), pw()]]],
  ],
  "unlabelled single text field before a password": [
    [["form", {}, [text("t", { name: "u" }), pw()]]],
  ],
  "formless username": [[["div", {}, [text("t", { name: "username" }), pw()]]]],
  "formless, each field in its own wrapper": [
    [["div", {}, [["div", {}, [text("t", { name: "login_email" })]], ["div", {}, [pw()]]]]],
  ],
  "username-first, autocomplete=username": [
    [["form", {}, [email("t", { autocomplete: "username" })]]],
  ],
  "username-first, name=loginfmt": [[["form", {}, [email("t", { name: "loginfmt" })]]]],
  "username-first, email on a /login page": [[["form", {}, [email("t", { name: "email" })]]]],
  "username-first, labelled, Sign in button": [
    [["form", { action: "/next" }, [
      ["label", { for: "t", text: "Email or phone" }],
      text("t"),
      ["button", { text: "Sign in" }],
    ]]],
    "https://example.com/",
  ],
  "phone login with autocomplete=username": [
    [["form", {}, [["input", { id: "t", type: "tel", autocomplete: "username" }], pw()]]],
  ],
};

for (const [name, [dom, url]] of Object.entries(OFFERED)) {
  test(`offered: ${name}`, async () => {
    const { page, made } = await world({ dom, url });
    await page.focus(made.t);
    assert.equal(overlayCount(page), 1);
  });
}

const HOME = "https://example.com/";
const LOGIN = "https://example.com/login";
const NOT_OFFERED = {
  "search box": [[["form", { role: "search" }, [["input", { id: "t", type: "search", name: "q" }]]]], LOGIN],
  "text search named q on a login URL": [[["form", {}, [text("t", { name: "q" })]]], LOGIN],
  "user search": [[["form", {}, [text("t", { name: "user_search" })]]], LOGIN],
  "newsletter": [[["form", { class: "newsletter" }, [email("t", { name: "email", autocomplete: "email" })]]], HOME],
  "footer subscribe on a login page": [[["div", { id: "subscribe-box" }, [email("t", { name: "email" })]]], LOGIN],
  "bare email, no login context": [[["form", {}, [email("t", { name: "email", autocomplete: "email" })]]], HOME],
  "contact form": [[["form", {}, [email("t", { name: "email" }), ["textarea", { name: "message" }]]]], LOGIN],
  "comment form": [[["form", { id: "commentform" }, [email("t", { name: "email" })]]], LOGIN],
  "OTP text field": [[["form", {}, [text("t", { autocomplete: "one-time-code", name: "login_otp" })]]], LOGIN],
  "OTP password field": [[["form", {}, [pw("t", { name: "otpCode" })]]], LOGIN],
  "verification code beside a password": [[["form", {}, [text("t", { name: "verification_code" }), pw()]]], LOGIN],
  "card CVV": [[["form", {}, [pw("t", { name: "cvv" })]]], HOME],
  "first name in a signup form": [[["form", {}, [text("t", { name: "first_name" }), email("e"), pw()]]], HOME],
};

for (const [name, [dom, url]] of Object.entries(NOT_OFFERED)) {
  test(`not offered: ${name}`, async () => {
    const { page, made } = await world({ dom, url });
    await page.focus(made.t);
    await page.click(made.t);
    assert.equal(overlayCount(page), 0);
    assert.equal(page.sentOfType("requestMatches").length, 0);
  });
}

test("username-first: fill writes the username only, and offers no Generate", async () => {
  const { page, made, handlers } = await world({
    dom: [["form", {}, [email("t", { autocomplete: "username" })]]],
  });
  handlers.matches = (m) => matchesResult(m, { generateAvailable: true });
  await page.focus(made.t);
  assert.equal(page.allElements().some((el) => el.id === "kv-generate" && el.isConnected), false);
  await page.click(optionRows(page)[0]);
  assert.equal(made.t.value, "alice");
  assert.deepEqual(page.inputValues(), ["alice"]);
  assert.equal(page.submitCount, 0);
});

test("an OTP field is never filled as the username companion", async () => {
  const { page, made } = await world({
    dom: [["form", {}, [text("o", { autocomplete: "one-time-code" }), pw()]]],
  });
  await page.focus(made.p);
  await page.pressKey("ArrowDown");
  await page.pressKey("Enter");
  assert.equal(made.o.value, "");
  assert.notEqual(made.p.value, "");
});

// -- cause 6 -----------------------------------------------------------------

async function enabled(tabs) {
  const browser = new FakeBrowser({ tabs, granted: [...security.GLOBAL_PERMISSION_PATTERNS] });
  const injected = [];
  browser.scripting.executeScript = async ({ target, files }) => {
    if (files?.[0].startsWith("passkey_")) return; // its own test, in A018
    if (target.tabId === 2) throw new Error("Cannot access a chrome:// URL");
    injected.push(target.tabId);
  };
  const worker = new OverlayLifecycle({ browser });
  return { browser, worker, injected };
}

test("enable injects every open tab, and one restricted tab stops nothing", async () => {
  const { worker, injected } = await enabled([{ id: 1 }, { id: 2 }, { id: 3 }]);
  await worker.enable({ tabId: 1 });
  assert.deepEqual(injected, [1, 3]);
});

test("injectOpenTabs (extension update) does nothing while switched off", async () => {
  const { browser, worker, injected } = await enabled([{ id: 1 }, { id: 3 }]);
  await worker.injectOpenTabs();
  assert.deepEqual(injected, []);
  await browser.permissions.request({ origins: [...security.GLOBAL_PERMISSION_PATTERNS] });
  await worker.enable({});
  injected.length = 0;
  await worker.injectOpenTabs();
  assert.deepEqual(injected, [1, 3]);
});

test("after an extension update, re-injection replaces the orphaned instance", async () => {
  const { page, made } = await world({ dom: login });
  await page.focus(made.p);
  // The update: the old instance's runtime handle dies, a new one appears in
  // the same isolated world, guard and all.
  const old = page.context.chrome.runtime;
  page.context.chrome.runtime = Object.create(Object.getPrototypeOf(old), Object.getOwnPropertyDescriptors(old));
  delete old.id;
  await page.inject();
  assert.equal(page.sentOfType("bootstrap").length, 2);
  assert.equal(overlayCount(page), 1, "one live overlay, not the orphan beside it");
  await page.pressKey("ArrowDown");
  await page.pressKey("Enter");
  assert.equal(made.u.value, "alice");
});

test("a worker start restores dropped registrations, only while switched on", async () => {
  const { browser, worker } = await enabled([{ id: 1 }]);
  await worker.repairRegistrations();
  assert.deepEqual(browser.registrationIds(), []);
  assert.equal(browser.grantedPatterns().length, 2, "no permission is touched");
  await worker.enable({});
  browser.registered.clear();
  await worker.repairRegistrations();
  assert.equal(browser.registrationIds().length, 3);
});

test("a page that stalls injection or teardown cannot block enable or disable", async () => {
  const browser = new FakeBrowser({ tabs: [{ id: 1 }], granted: [...security.GLOBAL_PERMISSION_PATTERNS] });
  const never = () => new Promise(() => {});
  let injections = 0;
  browser.scripting.executeScript = () => {
    injections += 1;
    return never();
  };
  browser.tabs.sendMessage = never;
  const worker = new OverlayLifecycle({ browser });
  const within = (promise) =>
    Promise.race([
      promise,
      new Promise((_, reject) => setTimeout(() => reject(new Error("blocked")), 500)),
    ]);
  assert.equal((await within(worker.enable({}))).ok, true);
  await within(worker.injectOpenTabs({ afterUpdate: true }));
  assert.ok(injections >= 2, "injection was still attempted");
  await within(worker.disable());
  assert.equal((await worker.readCommittedConfig()).enabled, false);
});
