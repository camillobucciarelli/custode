// Issue 193, T801: a passkey whose algorithm Custode cannot sign with is left
// to the browser. The page wrapper, the bridge and the worker's router are the
// shipped files, wired to each other; only the native host is fake. Its answers
// are the ones the Dart test "a key of an unknown algorithm is left to the
// browser" gets from the real host and app.

"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");
const { randomUUID } = require("node:crypto");

const { FakeBrowser } = require("./fake_browser.js");
const { OverlayRouter } = require("../overlay_routes.js");
const { OverlayLifecycle } = require("../overlay_lifecycle.js");
const { security, RUNTIME_ID, contentScriptSender } = require("./helpers.js");

const source = (file) =>
  fs.readFileSync(path.join(__dirname, "..", file), "utf8");

async function page(hostAnswer) {
  const asked = [];
  const router = new OverlayRouter({
    lifecycle: new OverlayLifecycle({
      browser: new FakeBrowser({
        storage: {
          [security.OVERLAY_CONFIG_KEY]: { version: 2, revision: 5, enabled: true },
          [security.OVERLAY_REVISION_FLOOR_KEY]: 5,
        },
        granted: [...security.GLOBAL_PERMISSION_PATTERNS],
        tabs: [{ id: 42 }],
      }),
    }),
    runtimeId: RUNTIME_ID,
    native: async (type, payload) => {
      asked.push({ type, payload });
      return hostAnswer;
    },
    legacyNative: async () => ({ ok: true, data: {} }),
    reportMatchCount: async () => {},
    refreshBadge: async () => {},
  });

  const listeners = new Set();
  const window = {
    isSecureContext: true,
    origin: "https://example.com",
    location: {
      origin: "https://example.com",
      hostname: "example.com",
      ancestorOrigins: [],
    },
    addEventListener: (type, handler) => {
      if (type === "message") listeners.add(handler);
    },
    removeEventListener: (type, handler) => listeners.delete(handler),
    postMessage: (data) =>
      queueMicrotask(() => {
        for (const handler of [...listeners]) handler({ source: window, data });
      }),
    PublicKeyCredential: class {},
    AuthenticatorAssertionResponse: class {},
    AuthenticatorAttestationResponse: class {},
  };
  window.window = window;
  window.top = window;

  const browserCalls = [];
  const credentials = Object.create({
    get: async (options) => {
      browserCalls.push(options);
      return "browser";
    },
    create: async () => "browser",
  });
  const shared = { window, DOMException, setTimeout, clearTimeout };
  vm.runInNewContext(source("passkey_bridge.js"), {
    ...shared,
    document: { featurePolicy: { allowsFeature: () => true } },
    navigator: { userActivation: { hasBeenActive: true, isActive: true } },
    crypto: { randomUUID },
    chrome: {
      runtime: {
        id: RUNTIME_ID,
        lastError: undefined,
        sendMessage: (message, callback) => {
          // Chrome serialises a message on its way to the worker.
          router
            .dispatch(structuredClone(message), contentScriptSender())
            .then(callback);
        },
      },
    },
  });
  vm.runInNewContext(source("passkey_page.js"), {
    ...shared,
    navigator: { credentials },
    btoa,
    atob,
    Uint8Array,
  });
  // The bridge has said it is ready before the site asks for anything.
  await new Promise(setImmediate);
  return { asked, browserCalls, credentials };
}

const OPTIONS = { publicKey: { challenge: new Uint8Array([1, 2, 3]).buffer } };

for (const [name, answer] of Object.entries({
  "the only passkey in the vault": {
    ok: false,
    error: { code: "passkey_unavailable" },
  },
  "one of the passkeys in the vault": {
    ok: true,
    data: { reason: "no_credential" },
  },
})) {
  test(`193 T801: an unknown algorithm goes to the browser, ${name}`, async () => {
    const { asked, browserCalls, credentials } = await page(answer);

    assert.equal(await credentials.get(OPTIONS), "browser");

    assert.deepEqual(asked.map((call) => call.type), ["passkeyAssert"]);
    // The site's own request, once and untouched.
    assert.equal(browserCalls.length, 1);
    assert.equal(browserCalls[0], OPTIONS);
  });
}

test("193 T801: the same chain returns a signature when there is one", async () => {
  const { browserCalls, credentials } = await page({
    ok: true,
    data: {
      credentialId: "AQIDBAU",
      authenticatorData: "YXV0aA",
      signature: "c2ln",
      clientDataJSON: "Y2xpZW50",
      userHandle: "CQk",
    },
  });

  const credential = await credentials.get(OPTIONS);

  assert.equal(credential.id, "AQIDBAU");
  assert.deepEqual(browserCalls, []);
});
