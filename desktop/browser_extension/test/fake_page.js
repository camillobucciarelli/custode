// One isolated world for one document, for driving `content_overlay.js`.
//
// `content_overlay.js` is the only extension file that runs inside a hostile
// page, and it is an IIFE with no exports: there is nothing to `require()`.
// So this harness does what Chromium does — evaluate the shipped
// `overlay_security.js` and the shipped `content_overlay.js`, in that order,
// in one fresh isolated-world global — and then observes what the script is
// allowed to touch: the messages it sends, the listeners it attaches, and
// (since Slice A4) the DOM it renders.
//
// The context models the DOCUMENT and nothing more. It holds no authorization
// logic, so a test can never pass against a policy the fake invented.
// Answering a `bootstrap` is delegated to `respond`, which the end-to-end
// tests wire straight into a real `OverlayLifecycle` / `OverlayRouter`.
//
// FIDELITY RULES (the smoke lessons — model the REAL behaviour, not the
// convenient one):
//
//   * Structured clone. The real `chrome.runtime.sendMessage` structured-
//     clones BOTH directions across the isolated-world boundary. Requests are
//     JSON round-tripped into the Node realm; responses (and delivered
//     runtime messages) are JSON round-tripped INTO THE VM REALM, so the
//     content script receives objects whose prototype is the vm realm's
//     `Object.prototype` — exactly what its own `isPlainObject` requires.
//     Handing it Node-realm objects would make the shipped validators reject
//     everything and the tests would "fix" it by weakening production.
//   * Focus. `mousedown` moves focus as its default action; `preventDefault`
//     on the mousedown — and nothing else — keeps focus where it is. That is
//     the real click-vs-blur hazard the overlay must survive. `focusout`
//     fires at the old element before `focusin` fires at the new one.
//   * Closed shadow root. `host.shadowRoot` reads `null`, exactly like the
//     platform. The harness keeps its own registry of created roots — the
//     same x-ray DevTools has — so the secret-lifetime tests can scan shadow
//     content without pretending the page could.
//   * Visibility of an element follows `display:none`/`[hidden]` up the
//     ancestor chain, which is what `getClientRects().length` reflects in a
//     real layout.
//   * Events bubble target → ancestors → document → window. COMPOSED events
//     (what Chrome stamps on UA-generated mousedown/mouseup/click/keydown/
//     focusin/focusout) cross the shadow boundary and are RETARGETED: outside
//     the shadow tree, `event.target` reads as the shadow HOST, exactly as in
//     Chrome. Non-composed events (the overlay's own `input`/`change`
//     constructor events, page-synthesized events without `composed`) stop at
//     the shadow root. Without this, "a closed overlay captures no page keys"
//     (A037) would be unfalsifiable: no keydown would ever reach a document
//     listener in the first place.
//   * `value` is an accessor on the element PROTOTYPE (like
//     `HTMLInputElement.prototype.value`), so the framework-controlled-input
//     contract — fill through the native prototype setter, bypassing an
//     instance-level override — is testable against the real mechanism.

"use strict";

const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

// The canonical fake extension id, shared with the worker-side sender fixtures
// so both halves of a test agree on who the runtime is.
const { RUNTIME_ID } = require("./helpers.js");

const EXT_DIR = path.join(__dirname, "..");

function extensionSource(file) {
  return fs.readFileSync(path.join(EXT_DIR, file), "utf8");
}

/** The guard `content_overlay.js` uses. Named here so tests can read it. */
const BOOTSTRAP_GUARD = "__keyVaultOverlayBootstrapV1";

// ---------------------------------------------------------------------------
// Minimal-but-real DOM.
// ---------------------------------------------------------------------------

class FakeEvent {
  constructor(type, init = {}) {
    this.type = type;
    this.bubbles = init.bubbles === true;
    this.cancelable = init.cancelable === true;
    this.composed = init.composed === true;
    // Chrome fidelity: ONLY user-agent-generated events are trusted. A
    // constructor-created event (page-synthetic dispatchEvent, or the
    // overlay's own input/change events) reads isTrusted false. The harness
    // sets `isTrusted: true` exactly where it plays the UA: `click()`,
    // `pressKey()`, and the focus transitions in `_moveFocus`. A test that
    // hand-builds an event models PAGE code by default — the adversarial
    // case — and must opt in to `isTrusted: true` to model a real gesture.
    this.isTrusted = init.isTrusted === true;
    this.key = init.key;
    this.relatedTarget = init.relatedTarget ?? null;
    this.target = null;
    this.defaultPrevented = false;
    this._propagationStopped = false;
    this._immediatePropagationStopped = false;
  }

  /** Like Chrome: nodes inside a CLOSED shadow root are hidden from outside. */
  composedPath() {
    const path = this._path ?? [];
    let from = 0;
    path.forEach((node, at) => {
      if (node instanceof FakeShadowRoot && node.host._shadowMode === "closed") {
        from = at + 1;
      }
    });
    return path.slice(from);
  }

  preventDefault() {
    if (this.cancelable) this.defaultPrevented = true;
  }

  stopPropagation() {
    this._propagationStopped = true;
  }

  stopImmediatePropagation() {
    this._immediatePropagationStopped = true;
    this._propagationStopped = true;
  }
}

class FakeEventTarget {
  constructor() {
    this._listeners = [];
  }

  addEventListener(type, fn, options = {}) {
    const signal = options && options.signal;
    if (signal) {
      if (signal.aborted) return;
      signal.addEventListener("abort", () => this.removeEventListener(type, fn), {
        once: true,
      });
    }
    const capture = options === true || options?.capture === true;
    this._listeners.push({ type, fn, capture });
  }

  removeEventListener(type, fn) {
    const at = this._listeners.findIndex(
      (entry) => entry.type === type && entry.fn === fn
    );
    if (at !== -1) this._listeners.splice(at, 1);
  }

  _invoke(event, capture = false) {
    for (const entry of [...this._listeners]) {
      if (entry.type === event.type && entry.capture === capture) {
        entry.fn.call(this, event);
        if (event._immediatePropagationStopped) return;
      }
    }
  }

  get listenerTypes() {
    return this._listeners.map((entry) => entry.type);
  }
}

/** Only the two selectors the content script uses. Shadow trees excluded. */
function selectInputs(root, selector) {
  if (!["input", 'input[type="password"]'].includes(selector)) {
    throw new Error(`unmodelled ${selector}`);
  }
  root._doc._page.domWork.queries += 1;
  const found = [];
  const walk = (node) => {
    for (const child of node._children) {
      if (child.tagName === "INPUT" && (selector === "input" || child.type === "password")) {
        found.push(child);
      }
      if (child._children) walk(child);
    }
  };
  walk(root);
  return found;
}

class FakeShadowRoot extends FakeEventTarget {
  constructor(host) {
    super();
    this.host = host;
    this.nodeType = 11;
    this.childNodes = [];
    this.parentNode = null; // A shadow root is a tree boundary.
  }

  appendChild(child) {
    if (child.parentNode) child.remove();
    child.parentNode = this;
    this.childNodes.push(child);
    return child;
  }

  get firstChild() {
    return this.childNodes[0] ?? null;
  }
}

const FOCUSABLE_TAGS = new Set(["INPUT", "BUTTON", "SELECT", "TEXTAREA", "IFRAME"]);
const IMPLICIT_SUBMISSION_BLOCKING_INPUT_TYPES = new Set([
  "text",
  "search",
  "tel",
  "url",
  "email",
  "password",
  "date",
  "month",
  "week",
  "time",
  "datetime-local",
  "number",
]);

class FakeElement extends FakeEventTarget {
  constructor(doc, tagName) {
    super();
    this._doc = doc;
    this.tagName = String(tagName).toUpperCase();
    this._attributes = new Map();
    this.dataset = {};
    this.style = {};
    this._children = [];
    this.parentNode = null;
    this._text = "";
    this.id = "";
    this._value = "";
    this.type = this.tagName === "INPUT" ? "text" : "";
    this.disabled = false;
    this.readOnly = false;
    this._shadow = null;
    this._shadowMode = null;
    this._rect = null;
  }

  /** Counted: a script that walks the page by hand pays for each node. */
  get childNodes() {
    this._doc._page.domWork.nodes += 1;
    return this._children;
  }

  set childNodes(nodes) {
    this._children = nodes;
  }

  querySelectorAll(selector) {
    return selectInputs(this, selector);
  }

  contains(other) {
    for (let node = other; node; node = node.parentNode) if (node === this) return true;
    return false;
  }

  // -- attributes -----------------------------------------------------------

  setAttribute(name, value) {
    this._attributes.set(String(name), String(value));
    if (name === "id") this.id = String(value);
    if (name === "type" && this.tagName === "INPUT") this.type = String(value);
  }

  getAttribute(name) {
    this._doc._page.domWork.attributes += 1;
    return this._attributes.has(name) ? this._attributes.get(name) : null;
  }

  hasAttribute(name) {
    return this._attributes.has(name);
  }

  removeAttribute(name) {
    this._attributes.delete(name);
  }

  // -- tree -----------------------------------------------------------------

  appendChild(child) {
    if (child.parentNode) child.remove();
    child.parentNode = this;
    this._children.push(child);
    return child;
  }

  remove() {
    if (this.parentNode) {
      const siblings = this.parentNode.childNodes;
      const at = siblings.indexOf(this);
      if (at !== -1) siblings.splice(at, 1);
    }
    this.parentNode = null;
  }

  get firstChild() {
    return this.childNodes[0] ?? null;
  }

  get isConnected() {
    let node = this;
    while (node) {
      if (node === this._doc) return true;
      node = node.parentNode ?? (node instanceof FakeShadowRoot ? node.host : null);
    }
    return false;
  }

  get textContent() {
    return (
      this._text + this._children.map((child) => child.textContent ?? "").join("")
    );
  }

  set textContent(value) {
    for (const child of this.childNodes) child.parentNode = null;
    this.childNodes = [];
    this._text = String(value);
  }

  // -- forms ----------------------------------------------------------------

  /** Real `HTMLInputElement.form`: the nearest FORM ancestor. */
  get form() {
    let node = this.parentNode;
    while (node) {
      if (node.tagName === "FORM") return node;
      node = node.parentNode ?? null;
    }
    return null;
  }

  /** Real `HTMLFormElement.elements`, as an array of listed descendants. */
  get elements() {
    if (this.tagName !== "FORM") return undefined;
    const found = [];
    const walk = (node) => {
      for (const child of node._children ?? node.childNodes ?? []) {
        if (child instanceof FakeElement) {
          if (FOCUSABLE_TAGS.has(child.tagName)) found.push(child);
          walk(child);
        }
      }
    };
    walk(this);
    return found;
  }

  /** Real `HTMLInputElement.labels`, for `<label for=id>` and wrapping labels. */
  get labels() {
    this._doc._page.domWork.labels += 1;
    const found = [];
    for (let node = this.parentNode; node; node = node.parentNode ?? null) {
      if (node.tagName === "LABEL") found.push(node);
    }
    const walk = (node) => {
      for (const child of node._children ?? node.childNodes ?? []) {
        if (child.tagName === "LABEL" && this.id && child.getAttribute("for") === this.id) {
          found.push(child);
        }
        walk(child);
      }
    };
    walk(this._doc.documentElement);
    return found;
  }

  /** The real method never fires a `submit` event; it still submits. */
  submit() {
    this._doc._page.submitCount += 1;
  }

  requestSubmit() {
    this._doc._page.submitCount += 1;
  }

  // -- layout ---------------------------------------------------------------

  _isRendered() {
    let node = this;
    while (node) {
      if (node instanceof FakeElement) {
        if (node.hasAttribute("hidden") || node.style.display === "none") {
          return false;
        }
      }
      node = node.parentNode ?? (node instanceof FakeShadowRoot ? node.host : null);
    }
    return true;
  }

  scrollLeft = 0;
  scrollTop = 0;

  get parentElement() {
    return this.parentNode instanceof FakeElement ? this.parentNode : null;
  }

  getClientRects() {
    return this._isRendered() ? [this.getBoundingClientRect()] : [];
  }

  getBoundingClientRect() {
    // A field on screen has a size; the rest is placed by the tests that care.
    const [width, height] = this.tagName === "INPUT" ? [100, 20] : [0, 0];
    return (
      this._rect ?? {
        x: 0,
        y: 0,
        top: 0,
        left: 0,
        bottom: height,
        right: width,
        width,
        height,
      }
    );
  }

  // -- value ----------------------------------------------------------------

  /**
   * Accessor on the PROTOTYPE, like `HTMLInputElement.prototype.value`: an
   * instance-level override (what a framework installs) shadows it, and the
   * fill path must reach this one through the prototype descriptor.
   */
  get value() {
    return this._value;
  }

  set value(next) {
    this._value = String(next);
  }

  // -- shadow ---------------------------------------------------------------

  attachShadow({ mode } = {}) {
    if (this._shadow) throw new Error("Shadow root cannot be created twice");
    this._shadow = new FakeShadowRoot(this);
    this._shadowMode = mode;
    this._doc._page._shadowRoots.push(this._shadow);
    return this._shadow;
  }

  /** Closed mode reads null — exactly the platform behaviour (SR-6/A034). */
  get shadowRoot() {
    return this._shadowMode === "open" ? this._shadow : null;
  }

  // -- focus and events -----------------------------------------------------

  get _focusable() {
    return FOCUSABLE_TAGS.has(this.tagName) && this.disabled !== true;
  }

  focus() {
    if (!this._focusable) return;
    this._doc._page._moveFocus(this);
  }

  blur() {
    if (this._doc.activeElement === this) {
      this._doc._page._moveFocus(this._doc.body);
    }
  }

  dispatchEvent(event) {
    this._doc._page._propagate(this, event);
    return !event.defaultPrevented;
  }
}

class FakeDocument extends FakeEventTarget {
  constructor(page) {
    super();
    this._page = page;
    this.documentElement = new FakeElement(this, "html");
    this.documentElement.parentNode = this;
    this.body = new FakeElement(this, "body");
    this.documentElement.appendChild(this.body);
    this.activeElement = this.body;
    this._visibilityState = "visible";
    this.focused = true;
    /**
     * `document.title` is SHARED DOM state: the isolated world and the page
     * write and read the very same value (Chrome shares the DOM between
     * worlds, only the JS globals are isolated), and it further leaks into
     * history and the OS task switcher. It is therefore an observable surface
     * the secret scan must cover — see `captureObservableState`.
     *
     * Element EXPANDOS (`el.someProp = x`) are deliberately NOT such a
     * surface: a plain JS property set in the isolated world lives on that
     * world's wrapper object and is invisible to page code, so the fake does
     * not model them as observable. Attributes/dataset ARE shared DOM and are
     * scanned.
     */
    this.title = "";
  }

  hasFocus() {
    return this.focused;
  }

  createElement(tagName) {
    return new FakeElement(this, tagName);
  }

  querySelectorAll(selector) {
    return selectInputs(this.documentElement, selector);
  }

  get visibilityState() {
    return this._visibilityState;
  }

  dispatchEvent(event) {
    this._page._propagate(this, event);
    return !event.defaultPrevented;
  }
}

// ---------------------------------------------------------------------------

class FakePage {
  /**
   * @param {object} options
   * @param {string} options.url        Document URL. `location.href` reads it.
   * @param {Function} [options.respond] `async (message) => response` for
   *        `chrome.runtime.sendMessage`. Throwing models a dead worker:
   *        `chrome.runtime.lastError` is set for that callback only.
   * @param {boolean} [options.loadSecurity] Set false to model the isolated
   *        world where `overlay_security.js` never ran.
   */
  constructor({ url, respond, loadSecurity = true } = {}) {
    this.url = url;
    this.respond = respond ?? (async () => ({ ok: true, enabled: true, revision: 1 }));
    /** Every payload passed to `chrome.runtime.sendMessage`, deep-copied. */
    this.sent = [];
    /** Live `chrome.runtime.onMessage` listeners. */
    this.listeners = [];
    /** Every shadow root ever attached — the harness x-ray (see header). */
    this._shadowRoots = [];
    /** `console.*` output from the content world, line per call. */
    this.consoleLines = [];
    /** Form submissions of any kind. The overlay contract keeps this at 0. */
    this.submitCount = 0;

    this._pending = [];
    this._activeLastError = undefined;
    this._intervals = new Map();
    this._timeouts = new Map();
    this._timerId = 0;
    this._timeOffsetMs = 0;
    /** True while focus lives in a child browsing context (see `_moveFocus`). */
    this._windowBlurred = false;

    /** What the script did to the page's DOM, for tests of its cost. */
    this.domWork = { nodes: 0, attributes: 0, queries: 0, labels: 0 };
    this.document = new FakeDocument(this);
    this.window = new FakeEventTarget();
    // Viewport, controllable per test (`setViewport`). Real defaults.
    this.window.innerWidth = 1024;
    this.window.innerHeight = 768;

    const self = this;
    const chrome = {
      runtime: {
        /**
         * Real Chrome exposes the extension id here in every live content
         * script. It is modelled because it is the canonical liveness probe:
         * an ORPHANED instance (extension reloaded/updated/disabled while the
         * page stayed open) reads `chrome.runtime` as `undefined`, or keeps a
         * handle whose `id` is gone. See `invalidateExtensionContext`.
         */
        id: RUNTIME_ID,
        get lastError() {
          return self._activeLastError;
        },
        sendMessage(message, callback) {
          // The real API structured-clones across the isolated-world boundary,
          // so the worker never sees the page realm's object. Copying here is
          // not a shortcut: without it the receiver would be handed an object
          // whose prototype belongs to the vm realm, and the shape validator
          // rejects exotic prototypes by design.
          const delivered = JSON.parse(JSON.stringify(message));
          self.sent.push(delivered);
          self._pending.push(
            (async () => {
              let response;
              let failure = null;
              try {
                response = await self.respond(delivered);
              } catch (error) {
                failure = error;
              }
              // `lastError` exists only for the duration of the callback, the
              // way the real API scopes it.
              self._activeLastError = failure
                ? { message: String(failure?.message ?? failure) }
                : undefined;
              try {
                if (typeof callback === "function") {
                  // Clone INTO the vm realm — see the fidelity rules above.
                  callback(self._toRealm(response));
                }
              } finally {
                self._activeLastError = undefined;
              }
            })()
          );
        },
        onMessage: {
          addListener(fn) {
            self.listeners.push(fn);
          },
          removeListener(fn) {
            const at = self.listeners.indexOf(fn);
            if (at !== -1) self.listeners.splice(at, 1);
          },
          hasListener(fn) {
            return self.listeners.includes(fn);
          },
        },
      },
    };

    const RealDate = Date;
    /** `Date.now()` honours `advanceTime`, everything else is the real Date. */
    class ControlledDate extends RealDate {
      static now() {
        return RealDate.now() + self._timeOffsetMs;
      }
    }

    /** `navigator.userActivation.isActive`; the test plays the browser. */
    this.userActive = false;
    /** Live IntersectionObservers, driven by `reportVisibility`. */
    this._observers = new Set();
    /** What the next observer is told first; undefined: nothing yet. */
    this.inSight = undefined;

    this.context = vm.createContext({
      navigator: {
        userActivation: {
          get isActive() {
            return self.userActive;
          },
        },
      },
      performance: { now: () => performance.now() + self._timeOffsetMs },
      IntersectionObserver: class {
        constructor(callback, options) {
          this.callback = callback;
          this.options = options;
        }
        observe(target) {
          this.target = target;
          self._observers.add(this);
          // The browser always reports once, in the next frame.
          setTimeout(() => {
            if (self._observers.has(this) && self.inSight !== undefined) this.report(self.inSight);
          }, 0);
        }
        report(isVisible, intersectionRatio = isVisible ? 1 : 0) {
          // Without `trackVisibility` the browser never vouches for anything.
          const vouched = this.options.trackVisibility === true && isVisible;
          this.callback([{ target: this.target, isVisible: vouched, intersectionRatio }]);
        }
        disconnect() {
          self._observers.delete(this);
        }
      },
      URL,
      crypto,
      Buffer,
      console: this._recordingConsole(),
      chrome,
      AbortController,
      Event: FakeEvent,
      Date: ControlledDate,
      document: this.document,
      window: this.window,
      setInterval: (fn, _ms) => {
        this._timerId += 1;
        this._intervals.set(this._timerId, fn);
        return this._timerId;
      },
      clearInterval: (id) => {
        this._intervals.delete(id);
      },
      // Zero-delay task queue, drained deterministically by `settle()` AFTER
      // the current event/response cascade — which is exactly the "after the
      // current pointer task" semantics the deferred-blur teardown relies on.
      setTimeout: (fn, _ms) => {
        this._timerId += 1;
        this._timeouts.set(this._timerId, fn);
        return this._timerId;
      },
      clearTimeout: (id) => {
        this._timeouts.delete(id);
      },
      location: {
        get href() {
          return self.url;
        },
        get origin() {
          return new URL(self.url).origin;
        },
      },
    });

    /** The live `runtime` handle, kept so it can be put back (see restore). */
    this._liveRuntime = chrome.runtime;

    this._vmParse = vm.runInContext("(s) => JSON.parse(s)", this.context);

    if (loadSecurity) this.evaluate("overlay_security.js");
  }

  _recordingConsole() {
    const record = (...args) => {
      this.consoleLines.push(args.map(String).join(" "));
    };
    return { log: record, info: record, warn: record, error: record, debug: record };
  }

  /** JSON round trip into the vm realm; `undefined` stays `undefined`. */
  _toRealm(value) {
    if (value === undefined) return undefined;
    return this._vmParse(JSON.stringify(value));
  }

  /** Evaluate a shipped extension file in this world, as the browser does. */
  evaluate(file) {
    vm.runInContext(extensionSource(file), this.context, { filename: file });
  }

  /**
   * Run the content-script bootstrap and settle its round trips. Calling this
   * twice is exactly the registered-script + `executeScript` double injection.
   */
  async inject() {
    this.evaluate("content_overlay.js");
    await this.settle();
  }

  /**
   * MV3 ORPHANED INSTANCE — extension reloaded, updated, or disabled while
   * this page stayed open. Chrome does not notify the already-injected
   * content script; it removes the API bridge underneath it. Every later
   * `chrome.runtime.*` access from that instance throws, and no `lastError`
   * is ever produced, because the call that would schedule the callback is
   * the call that throws.
   *
   * Two shapes are observed in the wild depending on when the teardown lands,
   * and a guard is only proven if it survives both:
   *
   *   "runtime-undefined"  `chrome.runtime` reads back `undefined`. Any
   *                        access THROWS TypeError — the shape in the 009 QA
   *                        CDP trace ("Cannot read properties of undefined
   *                        (reading 'sendMessage')").
   *   "id-undefined"       the `runtime` handle survives but `id` is gone.
   *                        Nothing throws, so ONLY an explicit liveness probe
   *                        can catch it; without one the instance keeps
   *                        talking into a void.
   *
   * Deliberately models the BROWSER, not the policy: it removes capability
   * and asserts nothing about what the content script should do next.
   */
  invalidateExtensionContext(mode = "runtime-undefined") {
    if (mode === "runtime-undefined") {
      this.context.chrome.runtime = undefined;
    } else if (mode === "id-undefined") {
      delete this.context.chrome.runtime.id;
    } else {
      throw new Error(`unknown invalidation mode ${mode}`);
    }
  }

  /**
   * The counterpart of `invalidateExtensionContext`. This extension has no
   * `content_scripts` manifest block: instances arrive only through
   * `scripting.registerContentScripts` / `executeScript`. A re-injection
   * therefore comes from a NEW worker and runs against a LIVE bridge, which is
   * what this restores — so "an orphaned tab can be re-served" is drivable end
   * to end instead of being asserted at the guard flag and hoped for.
   */
  restoreExtensionContext() {
    this.context.chrome.runtime = this._liveRuntime;
    this._liveRuntime.id = RUNTIME_ID;
  }

  /** Live zero-delay timers + intervals. Proves the exit path leaves none. */
  get pendingTimerCount() {
    return this._timeouts.size + this._intervals.size;
  }

  /**
   * Await every in-flight `sendMessage` callback (including nested ones),
   * then drain due zero-delay timeouts, honouring `clearTimeout` calls made
   * by earlier callbacks in the same drain.
   */
  async settle() {
    for (;;) {
      while (this._pending.length > 0) {
        const inflight = this._pending;
        this._pending = [];
        await Promise.all(inflight);
      }
      if (this._timeouts.size === 0) return;
      const next = this._timeouts.entries().next().value;
      this._timeouts.delete(next[0]);
      next[1]();
    }
  }

  /**
   * Run every due zero-delay timeout WITHOUT awaiting in-flight sendMessage
   * responses — the observation point between "scheduled" and "announced"
   * that the M13 live-region tests (and any gated-response test) need, since
   * `settle()` would block on a deliberately gated response.
   */
  flushTimers() {
    while (this._timeouts.size > 0) {
      const next = this._timeouts.entries().next().value;
      this._timeouts.delete(next[0]);
      next[1]();
    }
  }

  /** Deliver a runtime message to every live listener, then settle. */
  async deliver(message) {
    const delivered = this._toRealm(
      message === undefined ? undefined : JSON.parse(JSON.stringify(message ?? null))
    );
    for (const listener of [...this.listeners]) {
      listener(delivered, { id: "kv" }, () => {});
    }
    await this.settle();
  }

  // -- DOM driving ----------------------------------------------------------

  /**
   * `focusout` at the old element, then `focusin` at the new one.
   *
   * IFRAME FIDELITY (M7 — 6th fake/real divergence, measured live in real
   * Chrome): focus entering a child browsing context delivers NO `focusin`
   * to the parent document. The parent observes only (a) `focusout`/blur at
   * the previously focused element with a null relatedTarget, (b) a window
   * `blur` event, and (c) `document.activeElement` reading the iframe
   * ELEMENT. The old fake delivered `focusin` at the iframe element — the
   * convenient behaviour, not the real one — which made the cross-origin
   * hint pass against a mechanism Chrome never fires.
   *
   * IFRAME → IFRAME (the same divergence, one step further): the top window
   * blurs on the way INTO a child browsing context, and it is already blurred
   * once focus is in one. Moving straight from iframe A to iframe B therefore
   * fires NO second window `blur` — the top window never regained focus, so it
   * has none to lose. `_windowBlurred` models exactly that edge, and clears
   * when focus lands back on an element of this document. Emitting the second
   * blur (what this fake used to do) let a hint that only re-derives on window
   * blur look correct against a signal Chrome does not send.
   */
  _moveFocus(next) {
    const prev = this.document.activeElement;
    if (prev === next) return;
    this.document.activeElement = next;
    const intoFrame = next != null && next.tagName === "IFRAME";
    // Chrome: a focus move within ONE shadow tree retargets to equal
    // target/relatedTarget outside it, so the event never leaves the root.
    const rootOf = (el) => {
      let node = el;
      while (node && !(node instanceof FakeShadowRoot)) node = node.parentNode;
      return node ?? null;
    };
    const shared = prev && next && rootOf(prev) === rootOf(next) ? rootOf(next) : null;
    if (prev && prev !== this.document.body) {
      this._propagate(
        prev,
        new FakeEvent("focusout", {
          bubbles: true,
          composed: true,
          isTrusted: true,
          relatedTarget: intoFrame ? null : next,
        }),
        shared
      );
    }
    if (intoFrame) {
      // Parent loses focus to the child browsing context: window blur, no
      // focusin anywhere in this document — and only on the TRANSITION, never
      // again while focus stays inside some child frame.
      if (this._windowBlurred !== true) {
        this._windowBlurred = true;
        this.window._invoke(new FakeEvent("blur", { bubbles: false }));
      }
      return;
    }
    this._windowBlurred = false;
    if (next && next !== this.document.body) {
      this._propagate(
        next,
        new FakeEvent("focusin", {
          bubbles: true,
          composed: true,
          isTrusted: true,
          relatedTarget: prev,
        }),
        shared
      );
    }
  }

  /**
   * target → ancestors → document → window. A composed event crosses a
   * shadow root and is RETARGETED to the host for every node outside the
   * shadow tree (Chrome semantics); a non-composed event stops at the root.
   */
  _propagate(target, event, stopAt = null) {
    const original = event.target ?? target;
    if (event.type === "submit") this.submitCount += 1;
    const path = [target];
    let ancestor = target;
    while (ancestor !== this.window && ancestor !== stopAt) {
      if (ancestor === this.document) ancestor = this.window;
      else if (ancestor instanceof FakeShadowRoot) {
        if (!event.composed) break;
        ancestor = ancestor.host;
      } else ancestor = ancestor.parentNode ?? null;
      if (ancestor === null) break;
      path.push(ancestor);
    }
    event._path = path;
    // Retargeting applies in BOTH phases: a listener outside a shadow tree
    // reads the host as `event.target`.
    const targetAt = [];
    let seen = original;
    for (const node of path) {
      targetAt.push(seen);
      if (node instanceof FakeShadowRoot) seen = node.host;
    }
    for (let at = path.length - 1; at >= 0; at -= 1) {
      event.target = targetAt[at];
      path[at]._invoke(event, true);
      if (event._propagationStopped) return;
    }
    for (let at = 0; at < path.length; at += 1) {
      event.target = targetAt[at];
      path[at]._invoke(event, false);
      if (!event.bubbles || event._propagationStopped) return;
    }
  }

  /** Focus an element the way a user click/tab would, then settle. */
  async focus(el) {
    el.focus();
    // The user got there by Tab or click; a script's `focus()` sends neither.
    el.dispatchEvent(
      new FakeEvent("keyup", { bubbles: true, composed: true, isTrusted: true, key: "Tab" })
    );
    await this.settle();
  }

  /**
   * A real pointer press: `mousedown` (whose DEFAULT ACTION moves focus,
   * unless prevented), then `click`. This is what makes the click-vs-blur
   * hazard reproducible instead of assumed away.
   */
  async click(el) {
    const mousedown = new FakeEvent("mousedown", {
      bubbles: true,
      cancelable: true,
      composed: true,
      isTrusted: true,
    });
    this._propagate(el, mousedown);
    if (!mousedown.defaultPrevented) {
      if (el._focusable) el.focus();
      else this._moveFocus(this.document.body);
    }
    this._propagate(
      el,
      new FakeEvent("mouseup", {
        bubbles: true,
        cancelable: true,
        composed: true,
        isTrusted: true,
      })
    );
    this._propagate(
      el,
      new FakeEvent("click", {
        bubbles: true,
        cancelable: true,
        composed: true,
        isTrusted: true,
      })
    );
    await this.settle();
  }

  /**
   * Key press delivered at the focused element, bubbling (composed, like a
   * real UA keydown) to the document. Returns the event so callers can assert
   * on `defaultPrevented`/propagation — the A037 "prevent ONLY the fill
   * action" contract.
   */
  async pressKey(key) {
    const target = this.document.activeElement ?? this.document.body;
    const event = new FakeEvent("keydown", {
      bubbles: true,
      cancelable: true,
      composed: true,
      isTrusted: true,
      key,
    });
    this._propagate(target, event);
    // HTML implicit submission: Enter activates the form's default submitter.
    // Without one, submission occurs only when at most one field blocks it.
    if (
      key === "Enter" &&
      !event.defaultPrevented &&
      target.tagName === "INPUT" &&
      target.form != null
    ) {
      const form = target.form;
      const typeOf = (el) =>
        (el.getAttribute("type") ?? (el.tagName === "BUTTON" ? "submit" : el.type))
          .toLowerCase();
      const submitter = form.elements.find(
        (el) =>
          (el.tagName === "BUTTON" && typeOf(el) === "submit") ||
          (el.tagName === "INPUT" && ["submit", "image"].includes(typeOf(el)))
      );
      let shouldSubmit = false;
      if (submitter != null && submitter.disabled !== true) {
        const click = new FakeEvent("click", {
          bubbles: true,
          cancelable: true,
          composed: true,
          isTrusted: true,
        });
        this._propagate(submitter, click);
        shouldSubmit = !click.defaultPrevented;
      } else if (submitter == null) {
        const blockingFields = form.elements.filter(
          (el) =>
            el.tagName === "INPUT" &&
            IMPLICIT_SUBMISSION_BLOCKING_INPUT_TYPES.has(typeOf(el))
        ).length;
        shouldSubmit = blockingFields <= 1;
      }
      if (shouldSubmit) {
        this._propagate(
          form,
          new FakeEvent("submit", {
            bubbles: true,
            cancelable: true,
            composed: true,
            isTrusted: true,
          })
        );
      }
    }
    await this.settle();
    return event;
  }

  /** What the browser would report about every observed element. */
  reportVisibility(isVisible, intersectionRatio) {
    this.inSight = isVisible;
    for (const observer of this._observers) observer.report(isVisible, intersectionRatio);
  }

  /** Resize the viewport and fire `resize` at the window, then settle. */
  async setViewport(width, height) {
    this.window.innerWidth = width;
    this.window.innerHeight = height;
    this.window._invoke(new FakeEvent("resize", { bubbles: false }));
    await this.settle();
  }

  /** Fire a scroll at the document (capture-phase listeners see it), settle. */
  async fireScroll() {
    this._propagate(this.document, new FakeEvent("scroll", { bubbles: false }));
    await this.settle();
  }

  async setVisibility(state) {
    this.document._visibilityState = state;
    this._propagate(this.document, new FakeEvent("visibilitychange", { bubbles: false }));
    await this.settle();
  }

  async firePagehide() {
    this.window._invoke(new FakeEvent("pagehide", { bubbles: false }));
    await this.settle();
  }

  /** Shift the content world's `Date.now()` without waiting. */
  advanceTime(ms) {
    this._timeOffsetMs += ms;
  }

  /** Run every live interval callback once (the overlay watchdog). */
  async tick() {
    for (const fn of [...this._intervals.values()]) fn();
    await this.settle();
  }

  // -- observation ----------------------------------------------------------

  /** True while the idempotence guard is held. */
  get guarded() {
    return this.context[BOOTSTRAP_GUARD] === true;
  }

  get listenerCount() {
    return this.listeners.length;
  }

  /**
   * Timers the content world still holds. A teardown that leaves either count
   * above zero has leaked a callback that will fire against a dead session —
   * the property the M7 re-check must not break by adding a poll of its own.
   */
  get timerCounts() {
    return { intervals: this._intervals.size, timeouts: this._timeouts.size };
  }

  /** Payloads of a given `type`. */
  sentOfType(type) {
    return this.sent.filter((message) => message?.type === type);
  }

  /** Every element in the page tree AND in every shadow root ever created. */
  allElements() {
    const found = new Set();
    const walk = (node) => {
      for (const child of node._children ?? node.childNodes ?? []) {
        if (child instanceof FakeElement && !found.has(child)) {
          found.add(child);
          if (child._shadow) walk(child._shadow);
          walk(child);
        }
      }
    };
    found.add(this.document.documentElement);
    walk(this.document.documentElement);
    // Detached hosts too: a removed overlay must still be scannable.
    for (const root of this._shadowRoots) walk(root);
    return [...found];
  }

  /** The overlay hosts currently attached to the page tree. */
  overlayHosts() {
    return this._shadowRoots
      .map((root) => root.host)
      .filter((host) => host.isConnected);
  }

  /**
   * A032 — every observable surface EXCEPT input values, as one string:
   * tag names, ids, attributes, dataset, inline style, text (page tree and
   * all shadow roots, attached or not), the content world's globals, and its
   * console output. Input values are excluded because the filled input is
   * the single allowed secret sink; callers assert on it separately via
   * `inputValues()`.
   */
  captureObservableState() {
    const chunks = [];
    // Shared-DOM document state that the generic walks below cannot reach:
    // `document` itself is cyclic (its JSON.stringify in the globals loop
    // throws and is skipped), so its scannable string leaves are named here
    // explicitly. `title` is the one a content script can write.
    chunks.push(this.document.title);
    for (const el of this.allElements()) {
      chunks.push(el.tagName, el.id, el._text);
      for (const [name, value] of el._attributes) chunks.push(name, value);
      for (const [name, value] of Object.entries(el.dataset)) {
        chunks.push(name, String(value));
      }
      for (const [name, value] of Object.entries(el.style)) {
        chunks.push(name, String(value));
      }
    }
    for (const key of Object.keys(this.context)) {
      chunks.push(key);
      const value = this.context[key];
      if (["string", "number", "boolean"].includes(typeof value)) {
        chunks.push(String(value));
      } else {
        try {
          const json = JSON.stringify(value);
          if (typeof json === "string") chunks.push(json);
        } catch (_) {
          // Cyclic/exotic global (document, chrome): structure is not
          // serializable, but its own enumerable string leaves are what a
          // secret would live in, and those are covered by the DOM walk.
        }
      }
    }
    chunks.push(...this.consoleLines);
    return chunks.join("\n");
  }

  /**
   * A040 — every observable surface of the LIGHT DOM ONLY: the page tree
   * (tags, ids, attributes, dataset, inline style, text) with every shadow
   * root EXCLUDED, plus `document.title`. This is exactly what page code can
   * read without shadow access; the extended A032 scan asserts that entry
   * TITLES (not only secrets) never appear here — the light fallback listbox
   * may carry indices and static labels only.
   */
  captureLightDomState() {
    const chunks = [this.document.title];
    const walk = (node) => {
      for (const child of node._children ?? node.childNodes ?? []) {
        if (child instanceof FakeElement) {
          chunks.push(child.tagName, child.id, child._text);
          for (const [name, value] of child._attributes) chunks.push(name, value);
          for (const [name, value] of Object.entries(child.dataset)) {
            chunks.push(name, String(value));
          }
          for (const [name, value] of Object.entries(child.style)) {
            chunks.push(name, String(value));
          }
          walk(child); // NEVER descends into child._shadow — light DOM only.
        }
      }
    };
    walk(this.document.documentElement);
    return chunks.join("\n");
  }

  /** Values of every input in the page tree. */
  inputValues() {
    return this.allElements()
      .filter((el) => el.tagName === "INPUT")
      .map((el) => el.value);
  }
}

module.exports = { FakePage, FakeEvent, BOOTSTRAP_GUARD };
