// Onboarding on first install, the "off" toolbar badge and the popup state
// after the browser took the host permission back.

"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const { FakeBrowser } = require("./fake_browser.js");
const security = require("../overlay_security.js");
const { OverlayLifecycle } = require("../overlay_lifecycle.js");

const ROOT = path.join(__dirname, "..");
const settle = async () => {
  for (let i = 0; i < 40; i += 1) await new Promise((r) => setImmediate(r));
};

function bootWorker() {
  const browser = new FakeBrowser({ tabs: [{ id: 1 }] });
  const listeners = {};
  const on = (name) => ({ addListener: (fn) => (listeners[name] ??= []).push(fn) });
  const created = [];
  const badges = [];
  const sent = [];
  const native = [];
  const chrome = {
    storage: Object.assign(browser.storage, { onChanged: on("storage.onChanged") }),
    permissions: Object.assign(browser.permissions, { onRemoved: on("permissions.onRemoved") }),
    scripting: browser.scripting,
    action: {
      ...browser.action,
      setBadgeText: async (args) => badges.push(args),
      setBadgeBackgroundColor: async () => {},
      setIcon: async () => {},
      setTitle: async () => {},
    },
    tabs: Object.assign(browser.tabs, {
      onActivated: on("tabs.onActivated"),
      onUpdated: on("tabs.onUpdated"),
      onRemoved: on("tabs.onRemoved"),
      create: async (args) => created.push(args),
      sendMessage: async (_, message) => void sent.push(message),
      query: (_, cb) => (cb ? cb([{ id: 1 }]) : Promise.resolve([{ id: 1 }])),
    }),
    runtime: {
      id: "kv",
      onStartup: on("runtime.onStartup"),
      onInstalled: on("runtime.onInstalled"),
      onMessage: on("runtime.onMessage"),
      getURL: (p) => `chrome-extension://kv/${p}`,
      sendNativeMessage: (_h, request, cb) =>
        native.push(request) &&
        Promise.resolve().then(() =>
          cb({ version: 2, id: request.id, ok: true, data: { vault: { connected: true } } })
        ),
    },
  };
  const context = vm.createContext({
    chrome, console, setTimeout, clearTimeout, URL,
    crypto: require("node:crypto").webcrypto,
  });
  // Storage reads must be objects of the worker's own realm, as in Chrome.
  const parse = vm.runInContext("(s) => JSON.parse(s)", context);
  const get = browser.storage.local.get.bind(browser.storage.local);
  browser.storage.local.get = async (key) => parse(JSON.stringify(await get(key)));
  const run = (f) => vm.runInContext(fs.readFileSync(path.join(ROOT, f), "utf8"), context);
  context.importScripts = (...files) => files.forEach(run);
  run("background.js");
  const fire = async (name, ...args) => {
    for (const fn of listeners[name] ?? []) fn(...args);
    await settle();
  };
  const lifecycle = vm.runInContext("overlayLifecycle", context);
  return { browser, fire, created, badges, sent, native, context, lifecycle };
}

test("onboarding opens on first install only", async () => {
  const fresh = bootWorker();
  await fresh.fire("runtime.onInstalled", { reason: "install" });
  assert.deepEqual(fresh.created.map((c) => c.url), ["chrome-extension://kv/popup.html#welcome"]);
  const updated = bootWorker();
  await updated.fire("runtime.onInstalled", { reason: "update" });
  assert.deepEqual(updated.created, []);
});

test("the toolbar says off while the overlay is off, and stops when it is on", async () => {
  const { browser, fire, badges } = bootWorker();
  await fire("tabs.onActivated", { tabId: 1 });
  assert.equal(badges.at(-1).text, "off");
  browser.store.overlayConfigV2 = { version: 2, revision: 2, enabled: true };
  browser.store[security.SAVE_CONSENT_KEY] = false;
  badges.length = 0;
  await fire("storage.onChanged", { overlayConfigV2: {} }, "local");
  await fire("tabs.onActivated", { tabId: 1 });
  assert.deepEqual(badges.filter((b) => b.text === "off"), []);
  assert.equal(badges.at(-1).text, "");
});

test("a lost permission is reported apart from a switch the user turned off", async () => {
  const browser = new FakeBrowser({ tabs: [{ id: 1 }], granted: [...security.GLOBAL_PERMISSION_PATTERNS] });
  const worker = new OverlayLifecycle({ browser });
  await worker.enable({});
  browser.granted.clear();
  await worker.reconcile();
  assert.equal((await worker.siteState()).state, "permission-lost");
  await browser.permissions.request({ origins: [...security.GLOBAL_PERMISSION_PATTERNS] });
  await worker.enable({});
  await worker.disable();
  assert.equal((await worker.siteState()).state, "disabled");
});

test("the welcome page stops saying autofill is on once it is turned off", async () => {
  const node = (tag) => ({
    tag,
    children: [],
    textContent: "",
    hidden: false,
    classList: { add() {}, toggle() {} },
    appendChild(child) { this.children.push(child); },
    addEventListener() {},
    setAttribute() {},
  });
  const body = node();
  const popupBody = node();
  let enabled = true;
  let changed;
  const stored = {};
  const context = vm.createContext({
    chrome: {
      storage: {
        local: {
          get: async () => ({ ...stored, [security.OVERLAY_CONFIG_KEY]: { enabled } }),
          set: async (values) => {
            Object.assign(stored, values);
            await changed();
          },
        },
        onChanged: { addListener: (fn) => (changed = fn) },
      },
    },
    document: {
      body,
      readyState: "complete",
      getElementById: (id) => (id === "popupBody" ? popupBody : node()),
      createElement: node,
    },
    location: { hash: "#welcome" },
    CustodeOverlaySecurity: security,
  });
  vm.runInContext(fs.readFileSync(path.join(ROOT, "popup.js"), "utf8"), context);
  await settle();
  const [, , button, status, saving] = popupBody.children;
  assert.equal(button.hidden, true);
  // First time here: the same question as in the popup, still unanswered.
  assert.deepEqual(buttonsIn(saving), ["No thanks", "Turn on"]);
  assert.equal(stored[security.SAVE_CONSENT_KEY], false);
  enabled = false;
  await changed();
  assert.equal(button.hidden, false);
  assert.doesNotMatch(status.textContent, /is on/);
  assert.equal(saving.hidden, true);
});

const flat = (node) => [node, ...node.children.flatMap(flat)];
const buttonsIn = (node) =>
  flat(node)
    .filter((child) => child.tag === "button")
    .map((child) => child.textContent);

/** The popup over a browser whose overlay is on. Each call opens it again. */
async function openPopup(stored, { overlay = "enabled" } = {}) {
  const make = (tag) => ({
    tag,
    children: [],
    listeners: {},
    _text: "",
    get textContent() { return this._text; },
    set textContent(text) { this._text = text; this.children = []; },
    classList: { add() {}, toggle() {} },
    appendChild(child) { this.children.push(child); },
    addEventListener(type, fn) { this.listeners[type] = fn; },
    setAttribute() {},
  });
  const body = make("main");
  const context = vm.createContext({
    chrome: {
      tabs: { query: (_, cb) => cb([{ id: 1, url: "https://example.com/" }]) },
      runtime: {
        sendMessage: (m, cb) =>
          cb(m.type === "getSiteState" ? { ok: true, state: overlay } : { ok: false }),
      },
      storage: {
        local: {
          get: async (key) => (key in stored ? { [key]: stored[key] } : {}),
          set: async (values) => void Object.assign(stored, values),
        },
      },
    },
    document: {
      body: make("body"),
      readyState: "complete",
      getElementById: (id) => (id === "popupBody" ? body : make("x")),
      createElement: make,
      createElementNS: () => ({ ...make("svg") }),
    },
    location: { hash: "" },
    URL,
    CustodeOverlaySecurity: security,
  });
  vm.runInContext(fs.readFileSync(path.join(ROOT, "popup.js"), "utf8"), context);
  await settle();
  const find = (id) => flat(body).find((child) => child.id === id);
  return {
    text: () => flat(body).map((child) => child.textContent).join("\n"),
    has: (id) => find(id) !== undefined,
    press: async (id) => {
      find(id).listeners.click();
      await settle();
    },
  };
}

test("the popup asks once about saving, and only a yes is a yes", async () => {
  const key = security.SAVE_CONSENT_KEY;
  // An update: the overlay was on, the question is new.
  const stored = {};
  const first = await openPopup(stored);
  assert.match(first.text(), /reads the username and password when you submit/);
  assert.match(first.text(), /only to the Custode app on this computer/);
  assert.ok(first.has("savingRefuse") && first.has("savingAccept"));
  // Closed without an answer: a no, and it does not come back as a question.
  assert.deepEqual(stored, { [key]: false });
  const second = await openPopup(stored);
  assert.ok(!second.has("savingRefuse"));
  assert.match(second.text(), /Off\./);

  // Same place: on, seen after reopening, and off again.
  await second.press("savingAccept");
  assert.deepEqual(stored, { [key]: true });
  const third = await openPopup(stored);
  assert.ok(!third.has("savingAccept"));
  await third.press("savingOff");
  assert.deepEqual(stored, { [key]: false });

  const refusing = {};
  await (await openPopup(refusing)).press("savingRefuse");
  assert.deepEqual(refusing, { [key]: false });
});

test("nothing is asked, or taken as answered, while the overlay is off", async () => {
  const stored = {};
  const popup = await openPopup(stored, { overlay: "disabled" });
  assert.ok(!popup.has("savingAccept"));
  assert.deepEqual(stored, {});
});

test("the toolbar points at the unasked question, after everything else", async () => {
  const { browser, fire, badges } = bootWorker();
  browser.store.overlayConfigV2 = { version: 2, revision: 2, enabled: true };
  await fire("tabs.onActivated", { tabId: 1 });
  assert.equal(badges.at(-1).text, "new");
  browser.store.kv_badge_state_v1 = { tabMatchCounts: { 1: 2 } };
  await fire("tabs.onActivated", { tabId: 1 });
  assert.equal(badges.at(-1).text, "2");
});

test("turning saving off forgets what waits and tells open pages", async () => {
  const { browser, fire, sent, native } = bootWorker();
  const key = security.SAVE_CONSENT_KEY;
  browser.store.overlayConfigV2 = { version: 2, revision: 2, enabled: true };
  browser.sessionStore.overlaySaveOffersV1 = {
    1: { id: "p", origin: "https://example.com", isNew: false },
  };
  await fire("storage.onChanged", { [key]: { newValue: true } }, "local");
  assert.deepEqual(sent.map((m) => m.type), ["teardown"]);
  assert.ok(browser.sessionStore.overlaySaveOffersV1[1]);
  await fire("storage.onChanged", { [key]: { oldValue: true, newValue: false } }, "local");
  assert.equal(sent.length, 2);
  assert.deepEqual(JSON.parse(JSON.stringify(browser.sessionStore.overlaySaveOffersV1)), {});
  assert.equal(native.find((r) => r.type === "saveAnswer").payload.answer, "drop");
});

test("every way of turning the overlay off drops what waits at once", async () => {
  const on = { version: 2, revision: 2, enabled: true };
  const ways = {
    "the switch": ({ lifecycle }) => lifecycle.disable(),
    "the site permission, taken back in the browser": async ({ browser, fire }) => {
      browser.granted.clear();
      await fire("permissions.onRemoved", {});
    },
    "a config that no longer reads": async ({ browser, lifecycle }) => {
      browser.store.overlayConfigV2 = "junk";
      await lifecycle.reconcile();
    },
  };
  for (const [name, off] of Object.entries(ways)) {
    const world = bootWorker();
    const { browser, native, fire } = world;
    security.GLOBAL_PERMISSION_PATTERNS.forEach((pattern) => browser.granted.add(pattern));
    browser.store.overlayConfigV2 = on;
    browser.store[security.SAVE_CONSENT_KEY] = true;
    await fire("storage.onChanged", { overlayConfigV2: { newValue: on } }, "local");
    browser.sessionStore.overlaySaveOffersV1 = {
      1: { id: "p", origin: "https://example.com", isNew: false },
    };
    const answers = () =>
      native.filter((r) => r.type === "saveAnswer").map((r) => r.payload.answer);
    await off(world);
    await settle();
    assert.equal(browser.store.overlayConfigV2.enabled, false, name);
    // Chrome reports the worker's own write back to it.
    await fire(
      "storage.onChanged",
      { overlayConfigV2: { oldValue: on, newValue: browser.store.overlayConfigV2 } },
      "local"
    );
    assert.deepEqual(answers(), ["drop"], name);
  }
});

test("a page's process cannot write the user's choices", () => {
  // Content scripts share `storage.local` by default, so a page that took over
  // its process could say yes for the user.
  assert.equal(bootWorker().browser.localAccess, "TRUSTED_CONTEXTS");
  for (const file of ["content_overlay.js", "passkey_bridge.js", "passkey_page.js"]) {
    assert.doesNotMatch(fs.readFileSync(path.join(ROOT, file), "utf8"), /\.storage\b/, file);
  }
});

test("a login and its offer are given time on a busy computer", async () => {
  const { context } = bootWorker();
  const waits = vm.runInContext(
    `[...["saveCapture", "saveOffer", "saveAnswer"]].every((type) => PROMPTING_NATIVE_TYPES.has(type))`,
    context
  );
  assert.equal(waits, true);
});
