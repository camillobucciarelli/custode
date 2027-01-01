// Enter belongs to the page unless the user moved into the list; typing closes
// the overlay.

"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

const { FakeEvent } = require("./fake_page.js");
const { loginPage, overlayCount, optionRows } = require("./session_helpers.js");

const key = (el, name, extra = {}) => {
  const event = new FakeEvent("keydown", {
    bubbles: true, composed: true, cancelable: true, isTrusted: true, key: name,
  });
  Object.assign(event, extra);
  el.dispatchEvent(event);
  return event;
};
const typed = async (page, el, type = "input") => {
  el.dispatchEvent(new FakeEvent(type, { bubbles: true, composed: true, isTrusted: true }));
  await page.settle();
};

test("no row is preselected and Enter submits the form", async () => {
  const { page, form, password } = await loginPage();
  const submit = page.document.createElement("button");
  form.appendChild(submit);
  password.value = "restored-by-browser";
  await page.focus(password);
  assert.equal(optionRows(page)[0].getAttribute("aria-selected"), "false");
  assert.equal(password.getAttribute("aria-activedescendant"), null);
  const event = await page.pressKey("Enter");
  assert.equal(event.defaultPrevented, false);
  assert.equal(page.submitCount, 1);
  assert.equal(page.sentOfType("fill").length, 0);
  assert.equal(password.value, "restored-by-browser");
});

test("typing closes the overlay; a late answer renders nothing", async () => {
  const { page, password } = await loginPage();
  password.focus(); // matches still in flight
  await typed(page, password);
  assert.equal(overlayCount(page), 0);
  await page.pressKey("Enter");
  assert.equal(page.sentOfType("fill").length, 0);
});

test("typing after an arrow selection drops the selection with the overlay", async () => {
  const { page, password } = await loginPage();
  await page.focus(password);
  await page.pressKey("ArrowDown");
  await typed(page, password);
  assert.equal(overlayCount(page), 0);
  assert.equal((await page.pressKey("Enter")).defaultPrevented, false);
});

test("a script-made input event does not close it", async () => {
  const { page, password } = await loginPage();
  await page.focus(password);
  password.dispatchEvent(new FakeEvent("input", { bubbles: true, composed: true }));
  await page.settle();
  assert.equal(overlayCount(page), 1);
});

test("IME composition closes the overlay and its Enter is never taken", async () => {
  const { page, username } = await loginPage();
  await page.focus(username);
  await page.pressKey("ArrowDown");
  const commit = key(username, "Enter", { isComposing: true });
  assert.equal(commit.defaultPrevented, false);
  assert.equal(page.sentOfType("fill").length, 0);
  await typed(page, username, "compositionstart");
  assert.equal(overlayCount(page), 0);
});

test("ArrowDown reopens a closed overlay, then selects", async () => {
  const { page, password } = await loginPage();
  await page.focus(password);
  await typed(page, password);
  const open = await page.pressKey("ArrowDown");
  assert.equal(open.defaultPrevented, false);
  assert.equal(overlayCount(page), 1);
  await page.pressKey("ArrowDown");
  await page.pressKey("Enter");
  assert.equal(page.sentOfType("fill").length, 1);
  assert.equal(page.submitCount, 0);
});

test("ArrowDown on an unrelated field opens nothing", async () => {
  const { page } = await loginPage();
  const other = page.document.createElement("input");
  page.document.body.appendChild(other);
  other.setAttribute("name", "city");
  await page.focus(other);
  await page.pressKey("ArrowDown");
  assert.equal(overlayCount(page), 0);
});
