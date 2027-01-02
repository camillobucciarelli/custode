// spec 023 T503 — `passkeyGet`: the worker asks the app to sign, and nothing
// about a refusal tells the page what this vault holds.
//
// Written the same way as overlay_routes.test.js: every assertion is about an
// effect the page could observe, and the fake native host models the T501
// contract without applying any policy of its own.

"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

const { FakeBrowser } = require("./fake_browser.js");
const routes = require("../overlay_routes.js");
const { OverlayLifecycle } = require("../overlay_lifecycle.js");
const {
  security,
  RUNTIME_ID,
  contentScriptSender,
  extensionPageSender,
} = require("./helpers.js");

const ORIGIN = "https://example.com";
const PAGE_URL = "https://example.com/login";

const REGISTRATION = Object.freeze({
  credentialId: "Y3JlZA",
  attestationObject: "YXR0",
  clientDataJSON: "Y2xpZW50",
  publicKeyCose: "Y29zZQ",
});

const ASSERTION = Object.freeze({
  credentialId: "AQIDBAU",
  authenticatorData: "YXV0aA",
  signature: "c2ln",
  clientDataJSON: "Y2xpZW50",
  userHandle: "CQk",
});

class FakeNative {
  constructor() {
    this.calls = [];
    /** Replaces the next `passkeyAssert` answer. */
    this.response = { ok: true, data: { ...ASSERTION } };
    /** Replaces the next `passkeyCreate` answer. */
    this.createResponse = { ok: true, data: { ...REGISTRATION } };
  }

  send = async (type, payload) => {
    this.calls.push({ type, payload });
    if (type === "passkeyAssert") return this.response;
    if (type === "passkeyCreate") return this.createResponse;
    return { ok: true, data: {} };
  };

  callsOf(type) {
    return this.calls.filter((call) => call.type === type);
  }
}

function harness({ enabled = true, granted } = {}) {
  const browser = new FakeBrowser({
    storage: {
      [security.OVERLAY_CONFIG_KEY]: { version: 2, revision: 5, enabled },
      [security.OVERLAY_REVISION_FLOOR_KEY]: 5,
    },
    granted: granted ?? (enabled ? [...security.GLOBAL_PERMISSION_PATTERNS] : []),
    tabs: [{ id: 42 }],
  });
  const native = new FakeNative();
  const router = new routes.OverlayRouter({
    lifecycle: new OverlayLifecycle({ browser }),
    runtimeId: RUNTIME_ID,
    native: native.send,
    legacyNative: native.send,
    reportMatchCount: async () => {},
    refreshBadge: async () => {},
  });
  return { browser, native, router };
}

function request(overrides = {}) {
  return {
    type: "passkeyGet",
    rpId: "example.com",
    challenge: "Y2hhbGxlbmdl",
    allowCredentials: [],
    ...overrides,
  };
}

test("023 T503: a signed assertion reaches the page", async () => {
  const { native, router } = harness();

  const response = await router.dispatch(
    request(),
    contentScriptSender({ frameUrl: PAGE_URL })
  );

  assert.equal(response.ok, true);
  assert.equal(response.credentialId, ASSERTION.credentialId);
  assert.equal(response.signature, ASSERTION.signature);
  assert.equal(response.userHandle, ASSERTION.userHandle);

  const call = native.callsOf("passkeyAssert")[0];
  assert.equal(call.payload.rpId, "example.com");
  assert.equal(call.payload.challenge, "Y2hhbGxlbmdl");
});

// The one property that makes the page world safe to run the wrapper in: the
// page cannot ask for another site's passkey by claiming to be that site.
test("023 T503: the origin comes from the sender, never from the message", async () => {
  const { native, router } = harness();

  await router.dispatch(
    request({ origin: "https://bank.example" }),
    contentScriptSender({ frameUrl: PAGE_URL })
  );

  assert.equal(native.callsOf("passkeyAssert")[0].payload.origin, ORIGIN);
});

test("023 T503: a refusal says nothing but no", async () => {
  const { native, router } = harness();
  native.response = { ok: true, data: { reason: "declined" } };

  const response = await router.dispatch(
    request(),
    contentScriptSender({ frameUrl: PAGE_URL })
  );

  // No reason, no code, no hint that a passkey for this site exists at all.
  assert.deepEqual(response, { ok: false });
});

test("023 T503: a partial assertion is refused rather than half-used", async () => {
  const { native, router } = harness();
  native.response = { ok: true, data: { credentialId: "AQIDBAU" } };

  const response = await router.dispatch(
    request(),
    contentScriptSender({ frameUrl: PAGE_URL })
  );

  assert.deepEqual(response, { ok: false });
});

test("023 T503: with the switch off nothing is signed", async () => {
  const { native, router } = harness({ enabled: false });

  const response = await router.dispatch(
    request(),
    contentScriptSender({ frameUrl: PAGE_URL })
  );

  assert.deepEqual(response, { ok: false });
  assert.deepEqual(native.callsOf("passkeyAssert"), []);
});

// An externally revoked permission must fail closed on the next request,
// before any reconcile has had a chance to run.
test("023 T503: a revoked host permission stops the request", async () => {
  const { native, router } = harness({ granted: [] });

  const response = await router.dispatch(
    request(),
    contentScriptSender({ frameUrl: PAGE_URL })
  );

  assert.deepEqual(response, { ok: false });
  assert.deepEqual(native.callsOf("passkeyAssert"), []);
});

test("023 T503: an extension page cannot ask for a signature", async () => {
  const { native, router } = harness();

  const response = await router.dispatch(request(), extensionPageSender());

  assert.deepEqual(response, { ok: false });
  assert.deepEqual(native.callsOf("passkeyAssert"), []);
});

test("023 T503: a missing or oversize field never reaches the app", async () => {
  const { native, router } = harness();
  const sender = contentScriptSender({ frameUrl: PAGE_URL });

  assert.deepEqual(
    await router.dispatch(request({ challenge: "" }), sender),
    { ok: false }
  );
  assert.deepEqual(
    await router.dispatch(request({ rpId: "x".repeat(254) }), sender),
    { ok: false }
  );
  assert.deepEqual(
    await router.dispatch(request({ challenge: 42 }), sender),
    { ok: false }
  );
  assert.deepEqual(native.callsOf("passkeyAssert"), []);
});

test("a credential list goes through whole or not at all", async () => {
  const { native, router } = harness();
  const sender = contentScriptSender({ frameUrl: PAGE_URL });

  const full = Array.from({ length: 32 }, (_, i) => `id${i}`);
  await router.dispatch(request({ allowCredentials: full }), sender);
  assert.deepEqual(
    native.callsOf("passkeyAssert")[0].payload.allowCredentials,
    full
  );

  // Dropping an id changes what the site asked for, and an emptied list would
  // mean "any passkey". The browser takes these requests instead.
  for (const list of [[...full, "id32"], ["x".repeat(513)], ["ok", 7], ["ok", ""], "ok"]) {
    assert.deepEqual(
      await router.dispatch(request({ allowCredentials: list }), sender),
      { ok: false }
    );
    assert.deepEqual(
      await router.dispatch(createRequest({ excludeCredentials: list }), sender),
      { ok: false }
    );
  }
  assert.equal(native.calls.length, 1);
});

test("023 T503: passkeyGet is not one of the overlay's content routes", () => {
  // The overlay's set is frozen at four types with its own exact-shape
  // envelope; this request has neither that shape nor an `origin` claim.
  assert.equal(routes.CONTENT_ROUTES.has("passkeyGet"), false);
  assert.equal(routes.EXTENSION_PAGE_ROUTES.has("passkeyGet"), false);
});

// ---------------------------------------------------------------------------
// spec 023 US3 — passkeyCreate.
// ---------------------------------------------------------------------------

function createRequest(overrides = {}) {
  return {
    type: "passkeyCreate",
    rpId: "example.com",
    challenge: "Y2hhbGxlbmdl",
    username: "ada",
    ...overrides,
  };
}

test("023 US3: a created credential reaches the page", async () => {
  const { native, router } = harness();

  const response = await router.dispatch(
    createRequest(),
    contentScriptSender({ frameUrl: PAGE_URL })
  );

  assert.equal(response.ok, true);
  assert.equal(response.credentialId, REGISTRATION.credentialId);
  assert.equal(response.attestationObject, REGISTRATION.attestationObject);
  assert.equal(response.publicKeyCose, REGISTRATION.publicKeyCose);

  const call = native.callsOf("passkeyCreate")[0];
  assert.equal(call.payload.rpId, "example.com");
  assert.equal(call.payload.username, "ada");
  // The same authority rule as the sign-in path.
  assert.equal(call.payload.origin, ORIGIN);
});

test("023 US3: the relying party's user handle is forwarded as given", async () => {
  const { native, router } = harness();

  await router.dispatch(
    createRequest({ userHandle: "AQIDBA" }),
    contentScriptSender({ frameUrl: PAGE_URL })
  );

  // The account identifier the site issued. Substituting one of our own leaves
  // a discoverable sign-in unable to resolve the credential to an account, and
  // makes a replacement register a second key instead.
  assert.equal(native.callsOf("passkeyCreate")[0].payload.userHandle, "AQIDBA");
});

test("023 US3: a missing or over-long user handle is forwarded as empty", async () => {
  for (const userHandle of [undefined, "", "A".repeat(200), 42]) {
    const { native, router } = harness();

    const response = await router.dispatch(
      createRequest({ userHandle }),
      contentScriptSender({ frameUrl: PAGE_URL })
    );

    // Registering without a handle is legitimate, so this is not a refusal:
    // the app picks one. Truncating instead would store a handle the site
    // never issued, which is the failure the field exists to prevent.
    assert.equal(response.ok, true, `handle: ${userHandle}`);
    assert.equal(
      native.callsOf("passkeyCreate")[0].payload.userHandle,
      "",
      `handle: ${userHandle}`
    );
  }
});

test("023 US3: an empty username is allowed, not refused", async () => {
  const { native, router } = harness();

  const response = await router.dispatch(
    createRequest({ username: "" }),
    contentScriptSender({ frameUrl: PAGE_URL })
  );

  assert.equal(response.ok, true);
  assert.equal(native.callsOf("passkeyCreate")[0].payload.username, "");
});

test("023 US3: a declined creation says nothing but no", async () => {
  const { router, native } = harness();
  native.createResponse = { ok: true, data: { reason: "declined" } };

  const response = await router.dispatch(
    createRequest(),
    contentScriptSender({ frameUrl: PAGE_URL })
  );

  assert.deepEqual(response, { ok: false });
});

test("023 US3: a partial registration is refused rather than half-used", async () => {
  const { router, native } = harness();
  native.createResponse = { ok: true, data: { credentialId: "Y3JlZA" } };

  const response = await router.dispatch(
    createRequest(),
    contentScriptSender({ frameUrl: PAGE_URL })
  );

  assert.deepEqual(response, { ok: false });
});

test("023 US3: with the switch off nothing is created", async () => {
  const { native, router } = harness({ enabled: false });

  const response = await router.dispatch(
    createRequest(),
    contentScriptSender({ frameUrl: PAGE_URL })
  );

  assert.deepEqual(response, { ok: false });
  assert.deepEqual(native.callsOf("passkeyCreate"), []);
});

test("023 US3: an extension page cannot create a passkey", async () => {
  const { native, router } = harness();

  const response = await router.dispatch(createRequest(), extensionPageSender());

  assert.deepEqual(response, { ok: false });
  assert.deepEqual(native.callsOf("passkeyCreate"), []);
});

test("023 US3: passkeyCreate is not one of the overlay's content routes", () => {
  assert.equal(routes.CONTENT_ROUTES.has("passkeyCreate"), false);
  assert.equal(routes.EXTENSION_PAGE_ROUTES.has("passkeyCreate"), false);
});

// ---------------------------------------------------------------------------
// Frames, withdrawal and the two answers a page may act on.
// ---------------------------------------------------------------------------

const EMBEDDED = Object.freeze({
  frameUrl: "https://login.example.com/frame",
  topUrl: "https://shop.example/checkout",
  frameId: 3,
});

test("an embedded site is reported with the top page the browser names", async () => {
  const { native, router } = harness();

  for (const [message, type] of [
    [request({ topOrigin: "https://forged.example" }), "passkeyAssert"],
    [createRequest({ topOrigin: "https://forged.example" }), "passkeyCreate"],
  ]) {
    await router.dispatch(message, contentScriptSender(EMBEDDED));
    const { payload } = native.callsOf(type)[0];
    assert.equal(payload.origin, "https://login.example.com");
    assert.equal(payload.topOrigin, "https://shop.example");
    assert.equal(payload.crossOrigin, true);
  }
});

test("a top page is not cross-origin; a frame between two of its own is", async () => {
  const { native, router } = harness();

  await router.dispatch(request(), contentScriptSender({ frameUrl: PAGE_URL }));
  await router.dispatch(
    request({ crossOrigin: true }),
    contentScriptSender({ frameUrl: PAGE_URL, frameId: 2 })
  );

  assert.deepEqual(
    native.callsOf("passkeyAssert").map((call) => call.payload.crossOrigin),
    [false, true]
  );
});

test("a frame whose top page the browser does not name is refused", async () => {
  const { native, router } = harness();
  const sender = contentScriptSender({ ...EMBEDDED, topUrl: "chrome://newtab/" });

  assert.deepEqual(await router.dispatch(request(), sender), { ok: false });
  assert.deepEqual(await router.dispatch(createRequest(), sender), { ok: false });
  assert.deepEqual(native.calls, []);
});

const REQUEST_ID = "0b6b5a5e-6f0e-4c0e-9c50-0d8f3a0f9a11";

test("requests carry the order the worker saw them in", async () => {
  const { native, router } = harness();
  const sender = contentScriptSender({ frameUrl: PAGE_URL });

  await Promise.all([
    router.dispatch(request(), sender),
    router.dispatch(createRequest(), sender),
    router.dispatch(request(), sender),
  ]);

  const [first, second] = native.callsOf("passkeyAssert");
  const [between] = native.callsOf("passkeyCreate");
  assert.ok(first.payload.sequence < between.payload.sequence);
  assert.ok(between.payload.sequence < second.payload.sequence);
});

test("a cancel names the sender's own origin and a well-formed id", async () => {
  const { native, router } = harness();
  const sender = contentScriptSender({ frameUrl: PAGE_URL });

  await router.dispatch(request({ requestId: REQUEST_ID }), sender);
  assert.equal(native.calls[0].payload.requestId, REQUEST_ID);

  await router.dispatch(
    { type: "passkeyCancel", requestId: REQUEST_ID, origin: "https://bank.example" },
    sender
  );
  assert.deepEqual(native.callsOf("passkeyCancel"), [
    { type: "passkeyCancel", payload: { origin: ORIGIN, requestId: REQUEST_ID } },
  ]);

  for (const requestId of [undefined, 7, "", "x".repeat(36)]) {
    await router.dispatch({ type: "passkeyCancel", requestId }, sender);
  }
  await router.dispatch(
    { type: "passkeyCancel", requestId: REQUEST_ID },
    extensionPageSender()
  );
  assert.equal(native.callsOf("passkeyCancel").length, 1);
});

test("only a confirmed exclusion, a takeover and a failed check differ from no", async () => {
  const { native, router } = harness();
  const sender = contentScriptSender({ frameUrl: PAGE_URL });
  const reasons = {
    excluded: { ok: false, excluded: true },
    superseded: { ok: false, notAllowed: true },
    not_verified: { ok: false, notAllowed: true },
    verification_unavailable: { ok: false },
    declined: { ok: false },
    no_credential: { ok: false },
  };

  for (const [reason, expected] of Object.entries(reasons)) {
    native.response = native.createResponse = { ok: true, data: { reason } };
    assert.deepEqual(await router.dispatch(createRequest(), sender), expected);
    if (reason === "excluded") continue;
    assert.deepEqual(await router.dispatch(request(), sender), expected);
  }
});

test("userVerification is carried, and nothing is made up for it", async () => {
  const { native, router } = harness();
  const sender = contentScriptSender({ frameUrl: PAGE_URL });

  for (const value of ["required", "preferred", "discouraged", undefined, "yes", 1]) {
    await router.dispatch(request({ userVerification: value }), sender);
    await router.dispatch(createRequest({ userVerification: value }), sender);
  }

  // Null is "not said", which the app treats as preferred.
  const expected = ["required", "preferred", "discouraged", null, null, null];
  for (const type of ["passkeyAssert", "passkeyCreate"]) {
    assert.deepEqual(
      native.callsOf(type).map((call) => call.payload.userVerification),
      expected
    );
  }
});
