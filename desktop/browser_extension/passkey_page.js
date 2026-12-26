// spec 023 T503 — MAIN-world wrapper for `navigator.credentials.get`.
//
// This file runs in the PAGE's world, which is the only world where patching
// `navigator.credentials` is visible to the site. That is also why it holds
// no secret, no token and no policy: everything here is readable and
// spoofable by the page. It is a courier between the site's promise and the
// isolated world, and nothing more.
//
// The security rules it does NOT enforce, deliberately, because the page
// could defeat them here: which origin is asking (the worker derives that
// from `sender.url`), which relying party a passkey may answer for (the app
// checks rpId against that origin), and whether the user agreed (the app
// asks them). A page that forges a message to the isolated world gains
// nothing it could not get by calling `navigator.credentials.get` honestly.
(() => {
  "use strict";

  // One wrapper per world. A second injection — a re-registration, an
  // `executeScript` against the same document — must not wrap the wrapper,
  // or each layer would add another round trip and the innermost would call
  // a `get` that is itself already wrapped.
  if (window.__keyvaultPasskeyWrapped) return;
  const credentials = navigator.credentials;
  if (!credentials || typeof credentials.get !== "function") return;
  window.__keyvaultPasskeyWrapped = true;

  const CHANNEL = "keyvault-passkey";
  const originalGet = credentials.get.bind(credentials);
  const originalCreate =
    typeof credentials.create === "function"
      ? credentials.create.bind(credentials)
      : null;

  // Correlates one request with its answer. Not a secret — the page can read
  // it — just a way to keep two concurrent sign-ins apart.
  let nextRequestId = 1;
  const pending = new Map();

  window.addEventListener("message", (event) => {
    // Only this frame talks to its own bridge. A message from an iframe or
    // an opener is not an answer to anything asked here.
    if (event.source !== window) return;
    const data = event.data;
    if (
      !data ||
      data.channel !== CHANNEL ||
      (data.kind !== "passkey-get-result" && data.kind !== "passkey-create-result")
    ) {
      return;
    }
    const resolve = pending.get(data.requestId);
    if (!resolve) return;
    pending.delete(data.requestId);
    resolve(data);
  });

  function base64UrlFromBuffer(buffer) {
    const bytes = new Uint8Array(buffer);
    let binary = "";
    for (let i = 0; i < bytes.length; i += 1) binary += String.fromCharCode(bytes[i]);
    return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  }

  function bufferFromBase64Url(value) {
    const padded = value.replace(/-/g, "+").replace(/_/g, "/");
    const binary = atob(padded + "=".repeat((4 - (padded.length % 4)) % 4));
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i += 1) bytes[i] = binary.charCodeAt(i);
    return bytes.buffer;
  }

  function askExtension(kind, request) {
    return new Promise((resolve) => {
      const requestId = nextRequestId++;
      pending.set(requestId, resolve);
      window.postMessage(
        { channel: CHANNEL, kind, requestId, ...request },
        window.location.origin
      );
    });
  }

  /**
   * Resolves like [request], but rejects as soon as [signal] aborts.
   *
   * An aborted sign-in belongs to the site: its promise must settle then, not
   * when somebody answers a dialog in another window.
   */
  function untilAborted(request, signal) {
    if (!signal) return request;
    return new Promise((resolve, reject) => {
      const onAbort = () => reject(signal.reason);
      signal.addEventListener("abort", onAbort, { once: true });
      request.then(resolve, reject).finally(() =>
        signal.removeEventListener("abort", onAbort)
      );
    });
  }

  /**
   * Makes `instanceof PublicKeyCredential` and friends hold.
   *
   * None of these classes has a usable constructor, so the prototype is set on
   * a plain object. The own properties shadow the native accessors, which would
   * throw on an object the browser did not create. That is also why every
   * method a site can call, `toJSON` included, has to be an own property.
   */
  function withPrototype(object, className) {
    const prototype = window[className]?.prototype;
    return prototype ? Object.setPrototypeOf(object, prototype) : object;
  }

  /** The shape a relying party's own JS reads off the resolved promise. */
  function toCredential(result) {
    const response = withPrototype(
      {
        clientDataJSON: bufferFromBase64Url(result.clientDataJSON),
        authenticatorData: bufferFromBase64Url(result.authenticatorData),
        signature: bufferFromBase64Url(result.signature),
        userHandle: result.userHandle ? bufferFromBase64Url(result.userHandle) : null,
      },
      "AuthenticatorAssertionResponse"
    );
    const responseJson = {
      clientDataJSON: result.clientDataJSON,
      authenticatorData: result.authenticatorData,
      signature: result.signature,
    };
    if (result.userHandle) responseJson.userHandle = result.userHandle;
    return publicKeyCredential(result.credentialId, response, responseJson, {});
  }

  function publicKeyCredential(credentialId, response, responseJson, extensions) {
    return withPrototype(
      {
        id: credentialId,
        rawId: bufferFromBase64Url(credentialId),
        type: "public-key",
        authenticatorAttachment: "platform",
        response,
        getClientExtensionResults: () => ({ ...extensions }),
        toJSON: () => ({
          id: credentialId,
          rawId: credentialId,
          type: "public-key",
          authenticatorAttachment: "platform",
          clientExtensionResults: { ...extensions },
          response: { ...responseJson },
        }),
      },
      "PublicKeyCredential"
    );
  }

  credentials.get = async function get(options) {
    const publicKey = options?.publicKey;
    // Anything that is not a WebAuthn sign-in — a federated or password
    // credential, a `create`-shaped call — goes straight to the browser.
    if (!publicKey || !publicKey.challenge) {
      return originalGet(options);
    }

    // An abort the site already fired belongs to the site's own promise: pass
    // it through untouched. One fired while we ask is `untilAborted`'s job.
    if (options?.signal?.aborted) return originalGet(options);

    // Conditional (and silent) mediation is passkey autofill, not a sign-in
    // the user asked for: login pages fire it on load, with no gesture. The
    // contract is that it resolves only if a credential can be offered
    // without interrupting anybody, so answering it with a modal
    // confirmation would pop a dialog on every page load — and holding it for
    // the app's whole budget would keep the browser's own autofill UI waiting
    // that long. Both mediations belong to the browser.
    const mediation = options?.mediation;
    if (mediation === "conditional" || mediation === "silent") {
      return originalGet(options);
    }

    let request;
    try {
      request = {
        rpId: publicKey.rpId || window.location.hostname,
        challenge: base64UrlFromBuffer(publicKey.challenge),
        allowCredentials: Array.isArray(publicKey.allowCredentials)
          ? publicKey.allowCredentials
              .map((entry) => (entry?.id ? base64UrlFromBuffer(entry.id) : null))
              .filter((value) => typeof value === "string")
          : [],
      };
    } catch {
      // A challenge that is not a buffer is the site's bug, not ours: let
      // the browser raise the error it would have raised anyway.
      return originalGet(options);
    }

    const result = await untilAborted(
      askExtension("passkey-get", request),
      options.signal
    );
    // Every refusal — no passkey here, the user declined, the app is locked,
    // the extension never answered — falls through to the browser's own
    // authenticator. Custode having nothing to offer must never stop a
    // security key or a platform passkey from working.
    if (!result || result.ok !== true) {
      return originalGet(options);
    }
    try {
      return toCredential(result);
    } catch {
      return originalGet(options);
    }
  };

  // spec 023 US3 — registration.
  //
  // Wrapped for the same reason `get` is, and with the same fallthrough: a
  // site whose registration Custode declines must still be able to register a
  // platform passkey or a security key.
  if (originalCreate) {
    credentials.create = async function create(options) {
      const publicKey = options?.publicKey;
      if (!publicKey || !publicKey.challenge) return originalCreate(options);
      if (options?.signal?.aborted) return originalCreate(options);
      // The site offers a silent upgrade to a passkey after a password
      // sign-in. The contract is no interruption, so no dialog of ours.
      if (options?.mediation === "conditional") return originalCreate(options);

      // Custode creates ES256 credentials only. A site that will not accept
      // ES256 is one this authenticator cannot serve, so it goes straight to
      // the browser rather than being refused after a confirmation the user
      // did not need to see.
      const params = publicKey.pubKeyCredParams;
      if (
        Array.isArray(params) &&
        params.length > 0 &&
        !params.some((param) => param?.alg === -7)
      ) {
        return originalCreate(options);
      }

      let request;
      try {
        request = {
          rpId: publicKey.rp?.id || window.location.hostname,
          challenge: base64UrlFromBuffer(publicKey.challenge),
          username: publicKey.user?.name || "",
          // The relying party's own account identifier. It is what a
          // discoverable sign-in has to hand back, so a credential stored
          // without it is one the site cannot resolve to an account.
          userHandle: publicKey.user?.id
            ? base64UrlFromBuffer(publicKey.user.id)
            : "",
        };
      } catch {
        return originalCreate(options);
      }

      const result = await askExtension("passkey-create", request);
      if (!result || result.ok !== true) return originalCreate(options);
      try {
        return toRegistrationCredential(result, publicKey);
      } catch {
        return originalCreate(options);
      }
    };
  }

  /** The registration shape a relying party reads. */
  function toRegistrationCredential(result, publicKeyOptions) {
    const attestationObject = bufferFromBase64Url(result.attestationObject);
    const authenticatorData = authenticatorDataFrom(attestationObject);
    const publicKey = result.publicKeyCose
      ? spkiFromCoseP256(bufferFromBase64Url(result.publicKeyCose))
      : null;
    const transports = ["internal", "hybrid"];
    const response = withPrototype(
      {
        clientDataJSON: bufferFromBase64Url(result.clientDataJSON),
        attestationObject,
        // The accessors a modern relying party calls instead of parsing the
        // attestation object itself.
        getTransports: () => [...transports],
        getPublicKeyAlgorithm: () => -7,
        getPublicKey: () => publicKey,
        getAuthenticatorData: () => authenticatorData,
      },
      "AuthenticatorAttestationResponse"
    );
    const responseJson = {
      clientDataJSON: result.clientDataJSON,
      attestationObject: result.attestationObject,
      authenticatorData: base64UrlFromBuffer(authenticatorData),
      transports,
      publicKeyAlgorithm: -7,
    };
    if (publicKey) responseJson.publicKey = base64UrlFromBuffer(publicKey);
    // Every passkey Custode stores can be found without a credential id.
    const extensions = publicKeyOptions.extensions?.credProps
      ? { credProps: { rk: true } }
      : {};
    return publicKeyCredential(
      result.credentialId,
      response,
      responseJson,
      extensions
    );
  }

  /**
   * DER SubjectPublicKeyInfo, which is what `getPublicKey()` must return, out
   * of the COSE key the app sends.
   *
   * The app writes one fixed 77-byte ES256 layout (`_coseKeyFor`): a 10-byte
   * header, x, 3 bytes, y. Anything else answers null, which the WebAuthn spec
   * defines as "not available", instead of a key in the wrong format.
   */
  function spkiFromCoseP256(cose) {
    const bytes = new Uint8Array(cose);
    const header = [0xa5, 0x01, 0x02, 0x03, 0x26, 0x20, 0x01, 0x21, 0x58, 0x20];
    const between = [0x22, 0x58, 0x20];
    if (
      bytes.length !== 77 ||
      !header.every((byte, i) => bytes[i] === byte) ||
      !between.every((byte, i) => bytes[42 + i] === byte)
    ) {
      return null;
    }
    // SEQUENCE { SEQUENCE { id-ecPublicKey, prime256v1 }, BIT STRING } and the
    // 0x04 that starts an uncompressed point.
    const prefix = [
      0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02,
      0x01, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03,
      0x42, 0x00, 0x04,
    ];
    return new Uint8Array([
      ...prefix,
      ...bytes.subarray(10, 42),
      ...bytes.subarray(45, 77),
    ]).buffer;
  }

  /**
   * The authData bytes out of the CBOR attestation object.
   *
   * The object is always `{fmt, attStmt, authData}` with authData last and its
   * own byte-string header, so the payload is whatever follows that header —
   * no CBOR parser needed for a shape this app itself produced.
   */
  function authenticatorDataFrom(attestationObject) {
    const bytes = new Uint8Array(attestationObject);
    // "authData" as CBOR text(8): 0x68 'a' 'u' 't' 'h' 'D' 'a' 't' 'a'.
    const marker = [0x68, 0x61, 0x75, 0x74, 0x68, 0x44, 0x61, 0x74, 0x61];
    for (let i = 0; i + marker.length < bytes.length; i += 1) {
      if (marker.every((byte, offset) => bytes[i + offset] === byte)) {
        let cursor = i + marker.length;
        const header = bytes[cursor++];
        if (header === 0x58) cursor += 1;
        else if (header === 0x59) cursor += 2;
        return bytes.slice(cursor).buffer;
      }
    }
    return new ArrayBuffer(0);
  }
})();
