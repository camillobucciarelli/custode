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
function pageWorld({ answer = () => ({ ok: false }) } = {}) {
  const calls = { get: [], create: [], posted: [] };
  const listeners = [];

  const credentials = {
    get: async (options) => {
      calls.get.push(options);
      return "browser-get";
    },
    create: async (options) => {
      calls.create.push(options);
      return "browser-create";
    },
  };

  const window = {
    addEventListener: (type, handler) => {
      if (type === "message") listeners.push(handler);
    },
    location: { origin: "https://example.com", hostname: "example.com" },
    postMessage: (message) => {
      calls.posted.push(message);
      const reply = answer(message);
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
    console,
  };
  vm.runInNewContext(SOURCE, sandbox);
  return { calls, credentials, window };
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
