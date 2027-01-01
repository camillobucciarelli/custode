// Regressions found by review: fill targets, page suggestions, field
// detection, upgrade takeover and what a page script can learn.

"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

const vm = require("node:vm");

const { FakePage, FakeEvent } = require("./fake_page.js");
const { FakeBrowser } = require("./fake_browser.js");
const security = require("../overlay_security.js");
const { OverlayLifecycle, retireOrphanedOverlay } = require("../overlay_lifecycle.js");
const {
  APPROVED,
  item,
  matchesResult,
  fillResult,
  loginPage,
  overlayCount,
  lightOptions,
} = require("./session_helpers.js");

const fillFirst = async (page) => {
  await page.pressKey("ArrowDown");
  await page.pressKey("Enter");
};

/** A page whose body is `fields`: [id, attributes]. */
async function world(fields, { setup } = {}) {
  const page = new FakePage({
    url: "https://example.com/login",
    respond: async (m) => {
      if (m.type === "bootstrap") return APPROVED;
      if (m.type === "requestMatches") return matchesResult(m);
      if (m.type === "fill") return fillResult(m);
      throw new Error(m.type);
    },
  });
  const form = page.document.createElement("form");
  const made = { form };
  for (const [id, attrs] of fields) {
    const el = page.document.createElement("input");
    for (const [n, v] of Object.entries({ id, ...attrs })) el.setAttribute(n, v);
    form.appendChild(el);
    made[id] = el;
  }
  page.document.body.appendChild(form);
  setup?.(page, made);
  await page.inject();
  return { page, made };
}

const USER = ["u", { type: "text", autocomplete: "username" }];
const PASS = ["p", { type: "password" }];

test("filling from the password field keeps what the companion already holds", async () => {
  const { page, made } = await world([USER, PASS]);
  made.u.value = "typed@new.example";
  await page.focus(made.p);
  await fillFirst(page);
  assert.equal(made.u.value, "typed@new.example");
  assert.notEqual(made.p.value, "");
});

test("a username-only step never receives the password", async () => {
  const { page, made } = await world([USER], {
    setup: (p, m) =>
      m.u.addEventListener("input", () => {
        const added = p.document.createElement("input");
        added.setAttribute("type", "password");
        m.form.appendChild(added);
        m.added = added;
        added.focus();
      }),
  });
  await page.focus(made.u);
  await fillFirst(page);
  assert.equal(made.u.value, "alice");
  assert.equal(made.added.value, "");
});

test("both fill targets are taken before page handlers run", async () => {
  const { page, made } = await world([USER, PASS, ["z", { type: "text", name: "city" }]], {
    setup: (p, m) => m.u.addEventListener("input", () => m.z.focus()),
  });
  await page.focus(made.u);
  await fillFirst(page);
  assert.notEqual(made.p.value, "");
  assert.equal(made.z.value, "");
});

test("ArrowDown is left to a field with its own suggestions", async () => {
  for (const [attrs, prevent] of [
    [{ list: "cities" }, false],
    [{ "aria-expanded": "true", role: "combobox" }, false],
    [{}, true],
  ]) {
    const { page, made } = await world([[USER[0], { ...USER[1], ...attrs }], PASS], {
      setup: (p, m) => prevent && m.u.addEventListener("keydown", (e) => e.preventDefault()),
    });
    await page.focus(made.u);
    await page.pressKey("Escape");
    await page.pressKey("ArrowDown");
    assert.equal(overlayCount(page), 0, JSON.stringify(attrs));
  }
});

test("hex-like ids are not one-time codes; real ones still are", async () => {
  for (const id of ["x2fa91", "input-a2fa3"]) {
    const { page, made } = await world([USER, [id, { type: "password" }]]);
    await page.focus(made[id]);
    assert.equal(overlayCount(page), 1, id);
  }
  for (const id of ["2fa", "user_2fa", "user2fa", "2facode", "mfaCode"]) {
    const { page, made } = await world([[id, { type: "password" }]]);
    await page.focus(made[id]);
    assert.equal(overlayCount(page), 0, id);
  }
});

test("an unfocused document queries nothing until its window is focused", async () => {
  const { page, made } = await world([USER, PASS], {
    setup: (p, m) => {
      p.document.activeElement = m.p;
      p.document.focused = false;
    },
  });
  assert.equal(page.sentOfType("requestMatches").length, 0);
  page.document.focused = true;
  page.window._invoke(new FakeEvent("focus", { isTrusted: true }));
  await page.settle();
  assert.equal(page.sentOfType("requestMatches").length, 1);
});

test("a synthetic focusin opens nothing", async () => {
  const { page, password } = await loginPage();
  password.dispatchEvent(new FakeEvent("focusin", { bubbles: true, composed: true }));
  await page.settle();
  assert.equal(overlayCount(page), 0);
  assert.equal(page.sentOfType("requestMatches").length, 0);
});

test("focus moved by script shows the page no count and no vault state", async () => {
  const domFor = async (items) => {
    const { page, password, handlers } = await loginPage();
    handlers.matches = (m) => matchesResult(m, { items });
    password.focus(); // page script: no gesture follows
    await page.settle();
    return lightOptions(page).length;
  };
  assert.equal(await domFor([]), 0);
  assert.equal(await domFor([item(), item({ entryId: "entry-2" })]), 0);
});

test("a click, Tab or arrow on the field offers the rows to assistive tech", async () => {
  for (const [name, gesture] of [
    ["click", (page, el) => page.click(el)],
    ["arrow", (page) => page.pressKey("ArrowDown")],
    ["tab", (page, el) => page.focus(el)],
  ]) {
    const { page, password } = await loginPage();
    if (name !== "tab") {
      password.focus();
      await page.settle();
    }
    await gesture(page, password);
    assert.equal(lightOptions(page).length, 1, name);
  }
});

// The published build (v1.1.1) stays listening in its own world after an update
// and answers the next focus with a "reload this page" notice.
test("after an update the orphan is retired and its notice removed", async () => {
  const { page, made } = await world([USER, PASS]);
  let dead = false;
  page.document.addEventListener("focusin", () => {
    if (dead) return;
    dead = true;
    const notice = page.document.createElement("div");
    notice.setAttribute("lang", "en");
    page.document.body.appendChild(notice);
  });
  const before = page.document.body.childNodes.length;
  vm.runInContext(`(${retireOrphanedOverlay})()`, page.context);
  assert.equal(dead, true);
  assert.equal(page.document.body.childNodes.length, before);
  assert.equal(made.p.value, "");
});

test("only an update retires orphans", async () => {
  for (const afterUpdate of [false, true]) {
    const browser = new FakeBrowser({ tabs: [{ id: 1 }], granted: [...security.GLOBAL_PERMISSION_PATTERNS] });
    const funcs = [];
    browser.scripting.executeScript = async ({ func }) => funcs.push(func);
    const worker = new OverlayLifecycle({ browser });
    await worker.enable({});
    funcs.length = 0;
    await worker.injectOpenTabs({ afterUpdate });
    assert.equal(funcs.includes(retireOrphanedOverlay), afterUpdate);
  }
});

test("an orphan of this version retires without a notice too", async () => {
  const { page, made } = await world([USER, PASS]);
  page.invalidateExtensionContext();
  vm.runInContext(`(${retireOrphanedOverlay})()`, page.context);
  await page.focus(made.p);
  assert.equal(overlayCount(page), 0);
});
