// Where generation is offered (signup and change-password forms only) and what
// a generated password is written into.

"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

const { FakePage } = require("./fake_page.js");
const {
  APPROVED,
  matchesResult,
  generateResult,
} = require("./session_helpers.js");

const VALUE = ["canary", "generated"].join("-");

/** `fields`: [id, attributes]. Password type unless `type` says otherwise. */
async function form(fields, { url = "https://example.com/", attrs = {}, button, formless } = {}) {
  const page = new FakePage({
    url,
    respond: async (m) => {
      if (m.type === "bootstrap") return APPROVED;
      if (m.type === "requestMatches") return matchesResult(m, { items: [], generateAvailable: true });
      if (m.type === "generate") return generateResult(m, { generated: VALUE });
      throw new Error(m.type);
    },
  });
  const doc = page.document;
  const root = doc.createElement(formless ? "div" : "form");
  for (const [name, value] of Object.entries(attrs)) root.setAttribute(name, value);
  const made = {};
  for (const [id, fieldAttrs = {}] of fields) {
    const el = doc.createElement("input");
    for (const [n, v] of Object.entries({ type: "password", id, ...fieldAttrs })) el.setAttribute(n, v);
    const wrapper = doc.createElement("div");
    wrapper.appendChild(el);
    root.appendChild(formless ? wrapper : el);
    made[id] = el;
  }
  if (button) {
    const el = doc.createElement("button");
    el.textContent = button;
    root.appendChild(el);
  }
  doc.body.appendChild(root);
  await page.inject();
  return { page, made };
}

const offered = (page) =>
  page.allElements().some((el) => el.id === "kv-generate" && el.isConnected);

async function generatePrefilled(ctx, id, values) {
  for (const [name, value] of Object.entries(values)) ctx.made[name].value = value;
  return generate(ctx, id);
}

/** Focus `id`, take the Generate row, and return every field value by id. */
async function generate({ page, made }, id) {
  await page.focus(made[id]);
  assert.equal(offered(page), true, `generation offered on ${id}`);
  await page.pressKey("ArrowDown");
  await page.pressKey("Enter");
  return Object.fromEntries(Object.entries(made).map(([k, el]) => [k, el.value]));
}

const NEW = { autocomplete: "new-password" };
const CURRENT = { autocomplete: "current-password" };

test("signup with one new-password field", async () => {
  const ctx = await form([["e", { type: "email", autocomplete: "email" }], ["p", NEW]]);
  assert.equal((await generate(ctx, "p")).p, VALUE);
});

test("signup fills the confirmation too, hinted or not", async () => {
  for (const second of [NEW, { name: "password_confirmation" }]) {
    const ctx = await form([["p", NEW], ["c", second]]);
    assert.deepEqual(await generate(ctx, "p"), { p: VALUE, c: VALUE });
  }
});

test("signup without hints: two fields and a confirm name or a signup form", async () => {
  for (const [second, options] of [
    [{ name: "password2" }, {}],
    [{ name: "ripeti" }, {}],
    [{}, { url: "https://example.com/register" }],
    [{}, { button: "Sign up" }],
    [{}, { formless: true, button: "Create account" }],
  ]) {
    const ctx = await form([["p"], ["c", second]], options);
    assert.deepEqual(await generate(ctx, "p"), { p: VALUE, c: VALUE }, JSON.stringify(options));
  }
});

test("change password never touches the current one", async () => {
  for (const [fields, options] of [
    [[["old", CURRENT], ["p", NEW], ["c", NEW]], {}],
    [[["old", CURRENT], ["p"], ["c"]], {}],
    [[["old", { name: "current_password" }], ["p"], ["c"]], {}],
    [[["old"], ["p"], ["c"]], {}],
    [[["old"], ["p", NEW], ["c", { name: "confirm" }]], {}],
  ]) {
    const ctx = await form(fields, options);
    assert.deepEqual(await generate(ctx, "p"), { old: "", p: VALUE, c: VALUE }, JSON.stringify(fields));
    await ctx.page.focus(ctx.made.old);
    assert.equal(offered(ctx.page), false, "not offered on the current password");
  }
});

test("two unexplained fields: the first is assumed current and left alone", async () => {
  const ctx = await form([["old"], ["p"]], { url: "https://example.com/account" });
  assert.deepEqual(await generate(ctx, "p"), { old: "", p: VALUE });
});

test("a prefilled current password is never written", async () => {
  for (const [fields, options, order] of [
    [[["o"], ["p"]], { attrs: { class: "registered-user" } }],
    [[["o", { name: "txtOldPassword" }], ["p", { name: "txtNewPassword" }]], { button: "Create new password" }],
    [[["p", NEW], ["c", NEW], ["o", { name: "password" }]], {}],
    [[["p0", { name: "a" }], ["p", { name: "b" }], ["o", { name: "c" }]], {}],
    [[["o", { "aria-label": "Aktuelles Passwort" }], ["p"]], {}],
  ]) {
    const ctx = await form(fields, options);
    const values = await generatePrefilled(ctx, "p", { o: "CURRENT" });
    assert.equal(values.o, "CURRENT", JSON.stringify(fields));
    assert.equal(values.p, VALUE, JSON.stringify(fields));
  }
});

test("after a new-password hint only hinted or confirm-named fields are filled", async () => {
  const ctx = await form([["p", NEW], ["c", NEW], ["o", { name: "password" }]]);
  assert.deepEqual(await generate(ctx, "p"), { p: VALUE, c: VALUE, o: "" });
});

test("two unexplained fields that only look like an account: fill the focused one", async () => {
  for (const options of [
    { attrs: { class: "registered-user" } },
    { button: "Create new password" },
    { url: "https://example.com/reset" },
  ]) {
    const ctx = await form([["o"], ["p"]], options);
    assert.deepEqual(await generate(ctx, "p"), { o: "", p: VALUE }, JSON.stringify(options));
  }
});

test("targets are taken before page handlers run", async () => {
  const ctx = await form([["p", NEW], ["c", NEW], ["z", { type: "text", name: "city" }]]);
  ctx.made.c.addEventListener("input", () => ctx.made.z.focus());
  assert.deepEqual(await generate(ctx, "p"), { p: VALUE, c: VALUE, z: "" });
});

for (const [name, fields, options] of [
  ["a plain login", [["p"]]],
  ["a current-password login", [["p", CURRENT]]],
  ["a login that misuses new-password", [["p", NEW]], { url: "https://example.com/login", button: "Log in" }],
]) {
  test(`no generation on ${name}`, async () => {
    const { page, made } = await form(fields, options);
    await page.focus(made.p);
    assert.equal(offered(page), false);
    await page.pressKey("ArrowDown");
    await page.pressKey("Enter");
    assert.equal(page.sentOfType("generate").length, 0);
    assert.equal(made.p.value, "");
  });
}
