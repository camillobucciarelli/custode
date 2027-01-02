// The isolated-world relay, evaluated the way Chrome runs it: as a script in
// a scope with the page's `window` and the extension's `chrome`.

"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");
const { randomUUID } = require("node:crypto");

const SOURCE = fs.readFileSync(
  path.join(__dirname, "..", "passkey_bridge.js"),
  "utf8"
);
const CHANNEL = "keyvault-passkey";
const ORIGIN = "https://example.com";

function bridge({
  send,
  allows = () => true,
  ancestors = [],
  activation = { hasBeenActive: true, isActive: true },
  secure = true,
  origin = ORIGIN,
  mark,
} = {}) {
  const sent = [];
  const posted = [];
  const handlers = {};
  const listeners = [];
  const window = {
    __keyvaultPasskeyBridgeInstalled: mark,
    isSecureContext: secure,
    origin,
    location: { origin: ORIGIN, ancestorOrigins: ancestors },
    addEventListener: (type, handler) => {
      listeners.push(type);
      handlers[type] = handler;
    },
    removeEventListener: () => {},
    postMessage: (message) => posted.push(message),
  };
  window.top = window;
  const newRuntime = () => ({
    id: "extension",
    lastError: undefined,
    sendMessage: (message, callback) => {
      sent.push(message);
      send?.(message, callback);
    },
  });
  const sandbox = vm.createContext({
    window,
    document: { featurePolicy: { allowsFeature: allows } },
    navigator: { userActivation: activation },
    crypto: { randomUUID },
    chrome: { runtime: newRuntime() },
  });
  const inject = () => vm.runInContext(SOURCE, sandbox);
  inject();
  assert.equal(posted.shift().kind, "passkey-bridge-ready");
  const ask = (data) =>
    handlers.message({
      source: window,
      data: { channel: CHANNEL, requestId: 1, rpId: "example.com", challenge: "YQ", ...data },
    });
  return {
    sent,
    posted,
    ask,
    inject,
    listeners,
    // The orphan keeps its own dead `chrome`; the new copy gets another one.
    chrome: sandbox.chrome,
    reconnect: () => (sandbox.chrome = { runtime: newRuntime() }),
    leave: () => handlers.pagehide(),
  };
}

const kinds = (posted) => posted.map((message) => [message.kind, message.ok]);

test("a request is acknowledged before anybody answers it", () => {
  const { posted, sent, ask } = bridge();

  ask({ kind: "passkey-get" });

  assert.deepEqual(kinds(posted), [["passkey-ack", undefined]]);
  assert.equal(sent[0].type, "passkeyGet");
});

test("a bridge orphaned by an update is silent, so the live one answers", () => {
  const orphan = bridge();
  orphan.chrome.runtime.id = undefined;

  orphan.ask({ kind: "passkey-get" });
  // A request the live copy refuses at once is not the orphan's either.
  orphan.ask({ kind: "passkey-create", challenge: "" });

  assert.deepEqual(orphan.posted, []);
  assert.deepEqual(orphan.sent, []);
});

test("an update that lands mid-request is silent too", () => {
  const { posted, ask } = bridge({
    send: () => {
      throw new Error("Extension context invalidated.");
    },
  });

  ask({ kind: "passkey-get" });

  assert.deepEqual(posted, []);
});

test("a second injection adds no second bridge, unless the first is dead", () => {
  const page = bridge();
  const listeners = () => page.listeners.length;
  const installed = listeners();

  page.inject();
  assert.equal(listeners(), installed);

  page.chrome.runtime.id = undefined;
  page.reconnect();
  page.inject();
  assert.ok(listeners() > installed);

  // What versions up to 1.1.2 left behind.
  const published = bridge({ mark: true });
  assert.ok(published.listeners.length > 0);
});

test("a frame its embedder did not allow never reaches the app", () => {
  const asked = [];
  const { posted, sent, ask } = bridge({
    allows: (feature) => {
      asked.push(feature);
      return false;
    },
  });

  ask({ kind: "passkey-get" });
  ask({ kind: "passkey-create" });

  assert.deepEqual(asked, [
    "publickey-credentials-get",
    "publickey-credentials-create",
  ]);
  assert.deepEqual(sent, []);
  assert.equal(posted.length, 2);
});

test("an insecure or sandboxed page never reaches the app", () => {
  for (const page of [{ secure: false }, { origin: "null" }]) {
    const { sent, ask } = bridge(page);
    ask({ kind: "passkey-get" });
    assert.deepEqual(sent, []);
  }
});

test("an embedded site needs a fresh click to register", () => {
  const activation = { hasBeenActive: true, isActive: false };

  const top = bridge({ activation });
  top.ask({ kind: "passkey-create" });
  assert.equal(top.sent[0].crossOrigin, false);

  const embedded = bridge({ activation, ancestors: ["https://shop.example"] });
  embedded.ask({ kind: "passkey-create" });
  assert.deepEqual(embedded.sent, []);

  embedded.ask({ kind: "passkey-get" });
  assert.equal(embedded.sent[0].crossOrigin, true);
});

test("a credential list that does not fit is refused, not shortened", () => {
  const { sent, ask } = bridge();

  for (const list of [Array(33).fill("YQ"), ["x".repeat(513)], ["YQ", ""], "YQ"]) {
    ask({ kind: "passkey-get", allowCredentials: list });
    ask({ kind: "passkey-create", excludeCredentials: list });
  }
  assert.deepEqual(sent, []);

  ask({ kind: "passkey-create", excludeCredentials: ["YQ"] });
  assert.deepEqual([...sent[0].excludeCredentials], ["YQ"]);
});

test("a cancel names the request, and the page never learns its id", () => {
  const { sent, posted, ask } = bridge();

  ask({ kind: "passkey-get" });
  ask({ kind: "passkey-cancel" });
  // Nothing left to withdraw.
  ask({ kind: "passkey-cancel" });

  assert.equal(sent.length, 2);
  assert.equal(sent[1].type, "passkeyCancel");
  assert.equal(sent[1].requestId, sent[0].requestId);
  assert.ok(!JSON.stringify(posted).includes(sent[0].requestId));
});

test("leaving the page withdraws its prompts, and only open ones", () => {
  const { sent, ask, leave } = bridge({
    send: (message, callback) => {
      if (message.type === "passkeyCreate") callback({ ok: false });
    },
  });
  ask({ kind: "passkey-create", requestId: 1 });
  ask({ kind: "passkey-get", requestId: 2 });

  leave();

  assert.deepEqual(
    sent.map((message) => message.type),
    ["passkeyCreate", "passkeyGet", "passkeyCancel"]
  );
  assert.equal(sent[2].requestId, sent[1].requestId);
});
