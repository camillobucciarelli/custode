// spec 023 T503 / US3 — the MAIN-world wrapper, evaluated the way a page gets
// it: as a script in a scope that owns `window` and `navigator`.
//
// Until now nothing exercised this file, and both properties below were wrong
// because of it. `mediation: "conditional"` was sent to the app, so passkey
// autofill — which login pages fire on load, with no gesture — popped a
// confirmation on every page load and held the browser's own autofill UI for
// the app's whole budget. And `publicKey.user.id` was never forwarded, so a
// registration stored a handle of ours instead of the site's.

"use strict";

const test = require("node:test");
const assert = require("node:assert");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const SOURCE = fs.readFileSync(
  path.join(__dirname, "..", "passkey_page.js"),
  "utf8"
);

const { webcrypto } = require("node:crypto");

const CHANNEL = "keyvault-passkey";

function buffer(bytes) {
  return new Uint8Array(bytes).buffer;
}

/// A page world: the two objects the wrapper touches, plus a `postMessage`
/// that stands in for the isolated-world bridge.
///
/// `answer` decides what the bridge replies with; `null` means it refuses, so
/// the wrapper must fall through to the original call.
///
/// `deaf` is a page whose bridge is gone: nothing it posts is heard.
function pageWorld({
  answer = () => ({ ok: false }),
  deaf = false,
  origin = "https://example.com",
  before,
} = {}) {
  const calls = { get: [], create: [], posted: [] };
  const listeners = [];

  // On the prototype, as in a browser.
  const credentials = Object.create({
    get: async (options) => {
      calls.get.push(options);
      return "browser-get";
    },
    create: async (options) => {
      calls.create.push(options);
      return "browser-create";
    },
  });

  const window = {
    addEventListener: (type, handler) => {
      if (type === "message") listeners.push(handler);
    },
    origin,
    location: { origin: "https://example.com", hostname: "example.com" },
    postMessage: (message) => {
      calls.posted.push(message);
      if (deaf) return;
      const deliver = (data) => {
        for (const handler of listeners) handler({ source: window, data });
      };
      if (message.kind !== "passkey-cancel") {
        deliver({
          channel: CHANNEL, kind: "passkey-ack", requestId: message.requestId,
        });
      }
      const reply = answer(message, deliver);
      if (reply === null) return;
      for (const handler of listeners) {
        handler({
          source: window,
          data: {
            channel: CHANNEL,
            kind:
              message.kind === "passkey-create"
                ? "passkey-create-result"
                : "passkey-get-result",
            requestId: message.requestId,
            ...reply,
          },
        });
      }
    },
  };
  window.window = window;
  // Native accessors throw on an object the browser did not create. The fakes
  // do too, so a field the wrapper forgets to shadow fails here as it would
  // in Chrome.
  const illegal = () => {
    throw new TypeError("Illegal invocation");
  };
  for (const [name, members] of Object.entries({
    PublicKeyCredential: [
      "id", "rawId", "type", "authenticatorAttachment", "response",
      "getClientExtensionResults", "toJSON",
    ],
    AuthenticatorAssertionResponse: [
      "clientDataJSON", "authenticatorData", "signature", "userHandle",
    ],
    AuthenticatorAttestationResponse: [
      "clientDataJSON", "attestationObject", "getTransports", "getPublicKey",
      "getPublicKeyAlgorithm", "getAuthenticatorData",
    ],
  })) {
    window[name] = class {};
    for (const member of members) {
      Object.defineProperty(window[name].prototype, member, { get: illegal });
    }
  }

  const sandbox = {
    window,
    navigator: { credentials },
    btoa: (value) => Buffer.from(value, "binary").toString("base64"),
    atob: (value) => Buffer.from(value, "base64").toString("binary"),
    Uint8Array,
    Promise,
    Map,
    String,
    DOMException,
    clearTimeout,
    // The wait for the bridge is a second in a page and nothing here.
    setTimeout: (callback) => setTimeout(callback, 5),
    console,
  };
  const context = vm.createContext(sandbox);
  // `before` is an older copy of the wrapper that this document already has.
  if (before !== undefined) vm.runInContext(before, context);
  const inject = () => vm.runInContext(SOURCE, context);
  inject();
  const ready = () => {
    for (const handler of listeners) {
      handler({
        source: window,
        data: { channel: CHANNEL, kind: "passkey-bridge-ready" },
      });
    }
  };
  return { calls, credentials, window, inject, ready };
}

const SIGN_IN = { publicKey: { challenge: buffer([1, 2, 3]) } };

test("023 T503: conditional mediation is left to the browser", async () => {
  const { calls, credentials } = pageWorld();

  const result = await credentials.get({
    ...SIGN_IN,
    mediation: "conditional",
  });

  // Not one message to the app: no dialog, and no hold on the browser's own
  // autofill UI.
  assert.deepEqual(calls.posted, []);
  assert.equal(result, "browser-get");
  assert.equal(calls.get.length, 1);
});

test("023 T503: silent mediation is left to the browser", async () => {
  const { calls, credentials } = pageWorld();

  await credentials.get({ ...SIGN_IN, mediation: "silent" });

  assert.deepEqual(calls.posted, []);
});

test("023 T503: a modal sign-in still reaches the app", async () => {
  const { calls, credentials } = pageWorld();

  // Both the default (no mediation) and the explicit modal form.
  await credentials.get(SIGN_IN);
  await credentials.get({ ...SIGN_IN, mediation: "required" });

  assert.equal(calls.posted.length, 2);
  assert.equal(calls.posted[0].kind, "passkey-get");
});

test("023 US3: the site's user.id is forwarded as base64url", async () => {
  const { calls, credentials } = pageWorld();

  await credentials.create({
    publicKey: {
      challenge: buffer([1, 2, 3]),
      rp: { id: "example.com" },
      user: { name: "ada", id: buffer([1, 2, 3, 4]) },
    },
  });

  assert.equal(calls.posted[0].kind, "passkey-create");
  assert.equal(calls.posted[0].userHandle, "AQIDBA");
  assert.equal(calls.posted[0].username, "ada");
});

test("023 US3: a registration with no user.id forwards an empty handle", async () => {
  const { calls, credentials } = pageWorld();

  await credentials.create({
    publicKey: {
      challenge: buffer([1, 2, 3]),
      rp: { id: "example.com" },
      user: { name: "ada" },
    },
  });

  // Legitimate: the app then picks a handle. Refusing here would send the
  // registration to the browser for no reason.
  assert.equal(calls.posted[0].userHandle, "");
});

test("023 US3: a site that will not take ES256 goes to the browser", async () => {
  const { calls, credentials } = pageWorld();

  const result = await credentials.create({
    publicKey: {
      challenge: buffer([1, 2, 3]),
      user: { name: "ada" },
      pubKeyCredParams: [{ alg: -257 }],
    },
  });

  assert.deepEqual(calls.posted, []);
  assert.equal(result, "browser-create");
});

test("023 T503: a refusal falls through to the browser", async () => {
  const { calls, credentials } = pageWorld({ answer: () => ({ ok: false }) });

  const result = await credentials.get(SIGN_IN);

  assert.equal(calls.posted.length, 1);
  assert.equal(result, "browser-get");
});

test("023 T503: an assertion is handed back as a credential", async () => {
  const { credentials } = pageWorld({
    answer: () => ({
      ok: true,
      credentialId: "AQIDBA",
      authenticatorData: "YXV0aA",
      signature: "c2ln",
      clientDataJSON: "Y2xpZW50",
      userHandle: "AQIDBA",
    }),
  });

  const credential = await credentials.get(SIGN_IN);

  assert.equal(credential.id, "AQIDBA");
  assert.equal(credential.type, "public-key");
  assert.ok(credential.response.signature instanceof ArrayBuffer);
});

const ASSERTION = {
  ok: true,
  credentialId: "AQIDBA",
  authenticatorData: "YXV0aA",
  signature: "c2ln",
  clientDataJSON: "Y2xpZW50",
  userHandle: "AQIDBA",
};

test("an assertion passes instanceof and serializes to JSON", async () => {
  const { credentials, window } = pageWorld({ answer: () => ASSERTION });

  const credential = await credentials.get(SIGN_IN);

  assert.ok(credential instanceof window.PublicKeyCredential);
  assert.ok(credential.response instanceof window.AuthenticatorAssertionResponse);
  assert.deepEqual(JSON.parse(JSON.stringify(credential)), {
    id: "AQIDBA",
    rawId: "AQIDBA",
    type: "public-key",
    authenticatorAttachment: "platform",
    clientExtensionResults: {},
    response: {
      clientDataJSON: "Y2xpZW50",
      authenticatorData: "YXV0aA",
      signature: "c2ln",
      userHandle: "AQIDBA",
    },
  });
});

test("an abort while the app is asking rejects at once", async () => {
  const { calls, credentials } = pageWorld({ answer: () => null });
  const controller = new AbortController();

  const pending = credentials.get({ ...SIGN_IN, signal: controller.signal });
  controller.abort(new Error("site gave up"));

  await assert.rejects(pending, /site gave up/);
  assert.equal(calls.get.length, 0);
});

/// The bytes `PasskeyGenerator` writes, around a real P-256 key.
async function registrationAnswer() {
  const pair = await webcrypto.subtle.generateKey(
    { name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]
  );
  const spki = Buffer.from(await webcrypto.subtle.exportKey("spki", pair.publicKey));
  const point = spki.subarray(-64);
  const cose = Buffer.concat([
    Buffer.from("a5010203262001215820", "hex"), point.subarray(0, 32),
    Buffer.from("225820", "hex"), point.subarray(32),
  ]);
  const authData = Buffer.concat([Buffer.alloc(37 + 18, 1), cose]);
  const attestation = Buffer.concat([
    Buffer.from("a363666d74646e6f6e656761747453746d74a0", "hex"),
    Buffer.from("686175746844617461", "hex"),
    Buffer.from([0x58, authData.length]), authData,
  ]);
  return {
    spki,
    authData,
    answer: {
      ok: true,
      credentialId: "AQIDBA",
      attestationObject: attestation.toString("base64url"),
      clientDataJSON: "Y2xpZW50",
      publicKeyCose: cose.toString("base64url"),
    },
  };
}

const REGISTER = {
  publicKey: {
    challenge: buffer([1, 2, 3]),
    user: { name: "ada" },
    extensions: { credProps: true },
  },
};

test("getPublicKey returns DER SubjectPublicKeyInfo, not COSE", async () => {
  const { spki, authData, answer } = await registrationAnswer();
  const { credentials, window } = pageWorld({ answer: () => answer });

  const credential = await credentials.create(REGISTER);

  assert.ok(credential instanceof window.PublicKeyCredential);
  assert.ok(
    credential.response instanceof window.AuthenticatorAttestationResponse
  );
  assert.deepEqual(Buffer.from(credential.response.getPublicKey()), spki);
  assert.deepEqual(credential.getClientExtensionResults(), {
    credProps: { rk: true },
  });
  const json = JSON.parse(JSON.stringify(credential));
  assert.equal(json.response.publicKey, spki.toString("base64url"));
  assert.equal(json.response.authenticatorData, authData.toString("base64url"));
  assert.deepEqual(json.response.transports, ["internal", "hybrid"]);
});

test("a COSE key in another layout answers null, not wrong bytes", async () => {
  const { answer } = await registrationAnswer();
  const { credentials } = pageWorld({
    answer: () => ({ ...answer, publicKeyCose: "AQIDBA" }),
  });

  const credential = await credentials.create(REGISTER);

  assert.equal(credential.response.getPublicKey(), null);
});

test("conditional registration is left to the browser", async () => {
  const { calls, credentials } = pageWorld();

  const result = await credentials.create({ ...REGISTER, mediation: "conditional" });

  assert.deepEqual(calls.posted, []);
  assert.equal(result, "browser-create");
});

const settle = (ms = 30) => new Promise((resolve) => setTimeout(resolve, ms));

test("a page whose bridge is gone goes to the browser instead of hanging", async () => {
  const { calls, credentials } = pageWorld({ deaf: true });

  assert.equal(await credentials.get(SIGN_IN), "browser-get");
  assert.equal(await credentials.create(REGISTER), "browser-create");
  // Should the bridge only have been slow, its prompt is taken back.
  assert.deepEqual(
    calls.posted.map((message) => message.kind),
    ["passkey-get", "passkey-cancel", "passkey-create", "passkey-cancel"]
  );
});

test("a user who takes their time is never timed out", async () => {
  let answerNow;
  const { calls, credentials } = pageWorld({
    answer: (message, deliver) => {
      answerNow = () =>
        deliver({
          channel: CHANNEL, kind: "passkey-get-result",
          requestId: message.requestId, ...ASSERTION,
        });
      return null;
    },
  });

  const pending = credentials.get(SIGN_IN);
  // Well past the wait for the bridge.
  await settle();
  answerNow();

  assert.equal((await pending).id, "AQIDBA");
  assert.equal(calls.get.length, 0);
});

test("a sandboxed document keeps the browser's own API", async () => {
  const { calls, credentials } = pageWorld({ origin: "null" });

  assert.equal(await credentials.get(SIGN_IN), "browser-get");
  assert.deepEqual(calls.posted, []);
});

test("an aborted sign-in takes the app's prompt back", async () => {
  const { calls, credentials } = pageWorld({ answer: () => null });
  const controller = new AbortController();

  const pending = credentials.get({ ...SIGN_IN, signal: controller.signal });
  controller.abort(new Error("retry"));

  await assert.rejects(pending, /retry/);
  assert.equal(calls.posted[1].kind, "passkey-cancel");
  assert.equal(calls.posted[1].requestId, calls.posted[0].requestId);
});

test("an aborted registration asks the app to drop the prompt, then settles", async () => {
  let createId;
  const { calls, credentials } = pageWorld({
    answer: (message, deliver) => {
      if (message.kind === "passkey-create") createId = message.requestId;
      else {
        deliver({
          channel: CHANNEL, kind: "passkey-create-result",
          requestId: createId, ok: false,
        });
      }
      return null;
    },
  });
  const controller = new AbortController();

  const pending = credentials.create({ ...REGISTER, signal: controller.signal });
  controller.abort();
  await pending;

  // The browser gets the aborted signal and raises the abort itself.
  assert.equal(calls.create[0].signal.aborted, true);
});

test("a registration approved just before the abort still reaches the site", async () => {
  const { answer } = await registrationAnswer();
  let deliverLate;
  const { credentials } = pageWorld({
    answer: (message, deliver) => {
      if (message.kind === "passkey-create") {
        deliverLate = () =>
          deliver({
            channel: CHANNEL, kind: "passkey-create-result",
            requestId: message.requestId, ...answer,
          });
      }
      return null;
    },
  });
  const controller = new AbortController();

  const pending = credentials.create({ ...REGISTER, signal: controller.signal });
  controller.abort();
  deliverLate();

  // The passkey is in the vault: the site must not be told otherwise.
  assert.equal((await pending).id, "AQIDBA");
});

test("a request that was replaced or not verified never opens the browser's own", async () => {
  const { calls, credentials } = pageWorld({
    answer: () => ({ ok: false, notAllowed: true }),
  });

  await assert.rejects(credentials.get(SIGN_IN), { name: "NotAllowedError" });
  await assert.rejects(credentials.create(REGISTER), { name: "NotAllowedError" });
  assert.deepEqual([calls.get.length, calls.create.length], [0, 0]);
});

test("excludeCredentials are forwarded, and a confirmed match is InvalidStateError", async () => {
  const { calls, credentials } = pageWorld({
    answer: () => ({ ok: false, excluded: true }),
  });

  await assert.rejects(
    credentials.create({
      publicKey: {
        ...REGISTER.publicKey,
        excludeCredentials: [{ type: "public-key", id: buffer([1, 2, 3, 4]) }],
      },
    }),
    { name: "InvalidStateError" }
  );
  assert.deepEqual([...calls.posted[0].excludeCredentials], ["AQIDBA"]);
});

test("security keys and prf are left to the browser", async () => {
  const { calls, credentials } = pageWorld();

  await credentials.create({
    publicKey: {
      ...REGISTER.publicKey,
      authenticatorSelection: { authenticatorAttachment: "cross-platform" },
    },
  });
  await credentials.create({
    publicKey: { ...REGISTER.publicKey, extensions: { prf: {} } },
  });
  await credentials.get({
    publicKey: { ...SIGN_IN.publicKey, extensions: { prf: {} } },
  });

  assert.deepEqual(calls.posted, []);
  assert.deepEqual([calls.get.length, calls.create.length], [1, 2]);
});

test("a credential list that does not fit is never shortened", async () => {
  const { calls, credentials } = pageWorld();
  const id = { type: "public-key", id: buffer([1]) };

  for (const list of [Array(33).fill(id), [id, { type: "public-key" }], new Set([id])]) {
    await credentials.get({
      publicKey: { ...SIGN_IN.publicKey, allowCredentials: list },
    });
    await credentials.create({
      publicKey: { ...REGISTER.publicKey, excludeCredentials: list },
    });
  }

  assert.deepEqual(calls.posted, []);
  assert.deepEqual([calls.get.length, calls.create.length], [3, 3]);
});

test("the site's userVerification is forwarded, and defaults to preferred", async () => {
  const { calls, credentials } = pageWorld();

  for (const [asked, sent] of [
    ["required", "required"],
    ["discouraged", "discouraged"],
    [undefined, "preferred"],
    ["nonsense", "preferred"],
  ]) {
    calls.posted.length = 0;
    await credentials.get({
      publicKey: { ...SIGN_IN.publicKey, userVerification: asked },
    });
    await credentials.create({
      publicKey: {
        ...REGISTER.publicKey,
        authenticatorSelection: { userVerification: asked },
      },
    });
    assert.deepEqual(
      calls.posted.map((message) => message.userVerification),
      [sent, sent]
    );
  }
});

// The shape of the wrapper up to 1.1.2, cut to what an update meets.
const PUBLISHED_WRAPPER = `(() => {
  if (window.__keyvaultPasskeyWrapped) return;
  window.__keyvaultPasskeyWrapped = true;
  const askExtension = (kind) => "old " + kind;
  const credentials = navigator.credentials;
  credentials.get = async function get(options) { return askExtension("get"); };
  credentials.create = async function create(options) { return askExtension("create"); };
})()`;

test("a second injection leaves the wrapper alone", async () => {
  const { calls, credentials, inject } = pageWorld();
  const { get, create } = credentials;
  inject();
  assert.equal(credentials.get, get);
  assert.equal(credentials.create, create);
  await credentials.get(SIGN_IN);
  assert.equal(calls.posted.length, 1);
});

test("after an update the published wrapper is replaced, not wrapped", async () => {
  const { calls, credentials } = pageWorld({ before: PUBLISHED_WRAPPER });

  // Custode says no: under the new wrapper there is only the browser.
  assert.equal(await credentials.get(SIGN_IN), "browser-get");
  assert.equal(await credentials.create(REGISTER), "browser-create");
  assert.deepEqual(
    calls.posted.map((message) => message.kind),
    ["passkey-get", "passkey-create"]
  );
});

test("a wrapper the page put over the published one is not removed", async () => {
  const { calls, credentials } = pageWorld({
    before: `${PUBLISHED_WRAPPER};
      const inner = navigator.credentials.get;
      navigator.credentials.get = (options) => inner(options).then((r) => "page " + r);`,
  });
  assert.equal(await credentials.get(SIGN_IN), "page old get");
  assert.equal(calls.posted.length, 0);
});

test("a request the old bridge took goes to the browser after an update", async () => {
  const { credentials, ready } = pageWorld({ answer: () => null });
  const pending = credentials.get(SIGN_IN);
  ready();
  assert.equal(await pending, "browser-get");
});
