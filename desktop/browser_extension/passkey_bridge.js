// spec 023 T503 — isolated-world relay between the page's wrapped
// `navigator.credentials.get` and the service worker.
//
// This world can talk to the worker; the page's world cannot. Everything it
// receives over `postMessage` comes from the page and is treated as such:
// shapes and sizes are checked here, and every decision that matters — which
// origin is asking, which passkey may answer, whether the user agreed — is
// made by the worker and the app from `sender.url`, never from what this
// message claims.
(() => {
  "use strict";

  // One live bridge per document. The mark asks its owner whether it still has
  // an extension behind it: a copy orphaned by an update must not keep the new
  // one out. Versions up to 1.1.2 left `true`, in a world of their own.
  const runtime = chrome.runtime;
  const isAlive = () => {
    try {
      return Boolean(runtime?.id);
    } catch {
      return false;
    }
  };
  const installed = window.__keyvaultPasskeyBridgeInstalled;
  if (typeof installed === "function" && installed()) return;
  window.__keyvaultPasskeyBridgeInstalled = isAlive;

  const CHANNEL = "keyvault-passkey";
  const MAX_RP_ID = 253;
  const MAX_CHALLENGE = 2048;
  const MAX_CREDENTIAL_ID = 512;
  const MAX_CREDENTIAL_IDS = 32;
  const MAX_USERNAME = 512;
  // WebAuthn caps `user.id` at 64 bytes; 88 covers its base64url form with
  // room to spare, and anything longer is not a handle this authenticator
  // could have been given.
  const MAX_USER_HANDLE = 88;

  /// Page request id -> the id the app knows the request by. The second one
  /// never reaches the page's world.
  const inFlight = new Map();

  function post(message) {
    window.postMessage({ channel: CHANNEL, ...message }, window.location.origin);
  }

  function refuse(requestId, kind) {
    post({ kind, requestId, ok: false });
  }

  /// Takes the app's prompt back. Best effort: nobody waits for the answer.
  function cancel(requestId) {
    const nativeRequestId = inFlight.get(requestId);
    if (!nativeRequestId) return;
    inFlight.delete(requestId);
    try {
      runtime.sendMessage(
        { type: "passkeyCancel", requestId: nativeRequestId },
        () => void runtime.lastError
      );
    } catch {
      // The extension was reloaded: there is no one left to tell.
    }
  }

  /// Whether this frame may use passkeys at all. The browser enforces the same
  /// policy on its own API; answering in its place means asking first. Read in
  /// this world, where the page cannot replace the object.
  function allowedByPolicy(feature) {
    const policy = document.featurePolicy ?? document.permissionsPolicy;
    return policy ? policy.allowsFeature(feature) : window === window.top;
  }

  /// True when any ancestor frame has another origin. The worker adds its own
  /// check of the top frame; this covers the frames in between.
  function hasCrossOriginAncestor() {
    return [...(window.location.ancestorOrigins ?? [])].some(
      (origin) => origin !== window.location.origin
    );
  }

  /// The list unchanged, or null when one id does not fit. Cutting it would
  /// change what it means: an empty list is "any passkey".
  function credentialIds(value) {
    if (value === undefined || value === null) return [];
    if (!Array.isArray(value) || value.length > MAX_CREDENTIAL_IDS) return null;
    return value.every((id) => boundedString(id, MAX_CREDENTIAL_ID)) ? value : null;
  }

  function boundedString(value, maxLength) {
    return typeof value === "string" && value.length > 0 && value.length <= maxLength
      ? value
      : null;
  }

  window.addEventListener("message", function onMessage(event) {
    // Orphaned by an update: say nothing, not even no. The live copy answers,
    // and without one the page stops waiting for the ack.
    if (!isAlive()) {
      window.removeEventListener("message", onMessage);
      return;
    }
    if (event.source !== window) return;
    const data = event.data;
    if (!data || data.channel !== CHANNEL) return;
    if (data.kind === "passkey-cancel") {
      cancel(data.requestId);
      return;
    }
    const isCreate = data.kind === "passkey-create";
    if (data.kind !== "passkey-get" && !isCreate) return;
    const resultKind = isCreate ? "passkey-create-result" : "passkey-get-result";
    const requestId = data.requestId;
    if (typeof requestId !== "number") return;

    // The browser offers WebAuthn only to a secure page with an origin, in a
    // frame its embedder allowed. The page can post here without going through
    // that API, so the same three conditions hold here.
    if (
      !window.isSecureContext ||
      window.origin === "null" ||
      !allowedByPolicy(
        isCreate ? "publickey-credentials-create" : "publickey-credentials-get"
      )
    ) {
      refuse(requestId, resultKind);
      return;
    }

    // A registration always follows something the user did on the page, and it
    // brings the Custode window to the front. A page nobody has touched yet
    // does not get to do that. An embedded site needs a click of its own,
    // just now, which is the browser's rule too.
    const crossOrigin = hasCrossOriginAncestor();
    const activation = navigator.userActivation;
    if (
      isCreate &&
      (crossOrigin ? activation?.isActive : activation?.hasBeenActive) === false
    ) {
      refuse(requestId, resultKind);
      return;
    }

    const rpId = boundedString(data.rpId, MAX_RP_ID);
    const challenge = boundedString(data.challenge, MAX_CHALLENGE);
    if (!rpId || !challenge) {
      refuse(requestId, resultKind);
      return;
    }
    const ids = credentialIds(
      isCreate ? data.excludeCredentials : data.allowCredentials
    );
    if (ids === null) {
      refuse(requestId, resultKind);
      return;
    }

    // No origin is sent: the worker reads it from `sender.url`, so a page
    // cannot ask for a passkey belonging to another site by claiming to be
    // it. The same reason `_requestMatches` forwards the authority rather
    // than the claim (A024).
    const nativeRequestId = crypto.randomUUID();
    const request = isCreate
      ? {
          type: "passkeyCreate",
          requestId: nativeRequestId,
          crossOrigin,
          rpId,
          challenge,
          excludeCredentials: ids,
          userVerification: boundedString(data.userVerification, 16),
          username: boundedString(data.username, MAX_USERNAME) ?? "",
          userHandle: boundedString(data.userHandle, MAX_USER_HANDLE) ?? "",
        }
      : {
          type: "passkeyGet",
          requestId: nativeRequestId,
          crossOrigin,
          rpId,
          challenge,
          allowCredentials: ids,
          userVerification: boundedString(data.userVerification, 16),
        };

    const onResponse = (response) => {
      inFlight.delete(requestId);
      // A worker that never answered, a disconnected extension, a refusal:
      // all one thing to the page world, which falls back to the browser.
      if (runtime.lastError || response?.ok !== true) {
        post({
          kind: resultKind,
          requestId,
          ok: false,
          // The two answers the page acts on itself. Both come only after the
          // user acted, or after the site's own newer request.
          ...(response?.excluded === true ? { excluded: true } : {}),
          ...(response?.notAllowed === true ? { notAllowed: true } : {}),
        });
        return;
      }
      post(
        isCreate
          ? {
              kind: resultKind,
              requestId,
              ok: true,
              credentialId: response.credentialId,
              attestationObject: response.attestationObject,
              clientDataJSON: response.clientDataJSON,
              publicKeyCose: response.publicKeyCose ?? null,
            }
          : {
              kind: resultKind,
              requestId,
              ok: true,
              credentialId: response.credentialId,
              authenticatorData: response.authenticatorData,
              signature: response.signature,
              clientDataJSON: response.clientDataJSON,
              userHandle: response.userHandle ?? null,
            }
      );
    };

    inFlight.set(requestId, nativeRequestId);
    try {
      runtime.sendMessage(request, onResponse);
    } catch {
      // Orphaned between the check above and here: silent for the same reason.
      inFlight.delete(requestId);
      return;
    }
    post({ kind: "passkey-ack", requestId });
  });

  // A page that is going away answers nobody: its prompts go with it.
  window.addEventListener("pagehide", () => {
    for (const requestId of [...inFlight.keys()]) cancel(requestId);
  });

  post({ kind: "passkey-bridge-ready" });
})();
