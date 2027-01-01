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
      query: (_, cb) => (cb ? cb([{ id: 1 }]) : Promise.resolve([{ id: 1 }])),
    }),
    runtime: {
      id: "kv",
      onStartup: on("runtime.onStartup"),
      onInstalled: on("runtime.onInstalled"),
      onMessage: on("runtime.onMessage"),
      getURL: (p) => `chrome-extension://kv/${p}`,
      sendNativeMessage: (_h, request, cb) =>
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
  return { browser, fire, created, badges };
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
  const node = () => ({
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
  const context = vm.createContext({
    chrome: {
      storage: {
        local: { get: async () => ({ [security.OVERLAY_CONFIG_KEY]: { enabled } }) },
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
  const [, , button, status] = popupBody.children;
  assert.equal(button.hidden, true);
  enabled = false;
  await changed();
  assert.equal(button.hidden, false);
  assert.doesNotMatch(status.textContent, /is on/);
});
