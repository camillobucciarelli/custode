# Custode Chrome/Edge extension (Native Messaging v2)

MV3 extension for Chrome and Chromium-based Edge. Current scope: safe metadata
search, pending-association requests, explicit popup-triggered fill for exact
strong matches, an in-page overlay the user turns on with a single switch, and,
behind the same switch, an offer to save or update the account just used.
The extension and native host do **not** read `.kdbx`, request the master
password, cache plaintext passwords, or fill pages silently.

Firefox is not supported: this is an MV3 service-worker extension and a
separate Firefox implementation would be required before advertising support.

## Permissions and store justification

Declared in `manifest.json`, intentionally minimal:

| Permission | Why |
|---|---|
| `nativeMessaging` | Talk to the locally registered Custode native host. All credential flow goes through it; the extension holds no vault data. |
| `activeTab` | Let the popup read the current tab's origin and title after an explicit toolbar click. No `tabs` permission, no background tab access. |
| `scripting` | Register the overlay content script while the overlay is on, and inject the one-shot fill function only after an explicit user action. |
| `storage` | Persist the overlay's on/off switch and the toolbar badge state (host reachable / app unlocked / per-tab match *count*). Never credential data. Survives MV3 worker termination. |
| `optional_host_permissions` (`http://*/*`, `https://*/*`) | Requested **once**, under a user gesture, when the user turns the overlay on. Nothing is granted at install time, and this is the only host access the extension can ever hold. |

Not present, by design: `host_permissions`, static `content_scripts`,
`tabs`, `webNavigation`, `clipboardRead`, `clipboardWrite`, `<all_urls>`.
The test suite asserts their absence.

### Store justification for the broad host permission

This is the permission reviewers and users should scrutinise, so it is worth
being exact about what it does and does not buy.

**Why it is needed.** The overlay is a content script: to place a suggestion
box next to a login field it has to be injected into the page. Chromium offers
no "ask the user the first time they visit each site" injection mode, and a
site-by-site prompt was tried and abandoned — it required the user to find the
toolbar popup and click *Turn on* before the overlay would ever appear on a
given site, which in practice meant it never appeared. One informed grant
replaces an unusable stream of prompts.

**What it does not mean.**

- The extension reads login forms, and nothing else of a page. When the user
  submits one on HTTPS, it passes the user name and password to the Custode app
  on the same computer (see "Saving an account"). It sends nothing over the
  network, and its content script talks only to this extension's own worker.
- Holding the permission is **not** the same as the feature being on. The
  durable opt-in is a separate stored value and is the authorization source of
  truth; a granted permission with the switch off does nothing at all.
- Broad **injection** did not widen **disclosure**. The overlay lists only
  entries already in the user's vault whose stored site matches the frame's
  exact origin — scheme, host and port — and the app reveals a password only
  after an explicit click on such a match.
- No page data, browsing history or origin list is written to disk. The stored
  config is `{version, revision, enabled}`, and the choice about saving logins
  is one boolean. While an offer to save is open, the
  browser's in-memory session storage holds its opaque id, its origin and
  whether the password was a new one; never the user name or the password.

**Turning it off** revokes the host permission, unregisters the content script
and tears down every live overlay. See below.

## Passkey sign-in (spec 023)

On granted sites the extension can answer a site's passkey sign-in request
with a passkey stored in the open Custode database. It rides the same single
switch as the overlay: turning the overlay off unregisters the passkey scripts
too.

**What changes on this update.** Two more scripts are registered on the same
`http://*/*`, `https://*/*` patterns you already granted. One of them,
`passkey_page.js`, runs in the **page's own world** — the only world where
`navigator.credentials.get` can be wrapped so the site sees it. No new
permission is requested.

**What the page world does and does not get.**

- The private key never leaves the Custode app. The extension and the native
  host carry a challenge one way and a signature the other; neither ever holds
  a key. The page world holds neither.
- The page cannot ask for another site's passkey. The origin the app checks
  comes from the browser's own `sender.url`, not from the page's claim, so a
  page that forges a message to the extension gains nothing it could not get
  by calling `navigator.credentials.get` honestly.
- **The app asks you before every signature**, naming the site, the record and
  the account. There is no session, no remembered approval and no silent path.
- A refusal tells the page nothing. Whether the vault is locked, holds no
  passkey for that site, or you declined, the answer is the same: the page
  falls through to the browser's own authenticator, so a security key or a
  platform passkey keeps working exactly as before.

**What the site gets back.** An object that passes
`instanceof PublicKeyCredential` and has `toJSON()`, with
`authenticatorAttachment: "platform"`. `getPublicKey()` returns DER
`SubjectPublicKeyInfo`, as WebAuthn requires.

**Abort and retry.** If the site aborts a sign-in while the app is asking, its
promise rejects at once and the app drops its prompt. An aborted registration
waits for the app: if the user had just approved it, the passkey is in the vault
and the site still gets it. A new request from the same page replaces its own
open prompt, whose promise rejects with `NotAllowedError`; a request from any
other page is declined while a prompt is open. A prompt that follows another one
within a second accepts a yes only after 800 ms, and one top page (its frames
included) may open ten prompts a minute.

**When the extension cannot be reached.** The isolated world acknowledges each
request at once. Without that within a second (the page used `document.open()`),
the browser takes over. An update injects open tabs again: the new wrapper takes
the place of the old one, and the orphaned bridge stays silent so that only the
live one answers. After changing `passkey_page.js`, raise its `GENERATION`.

**Embedded sites.** A frame needs the `publickey-credentials-get` or
`publickey-credentials-create` permission from its embedder, as in the browser.
The prompt names the page around it, and the signed client data says
`crossOrigin: true` with the `topOrigin` from the browser's own tab record.

**What stays with the browser.** Conditional and silent mediation, for sign-in
and registration alike: neither may interrupt the user. A registration on a page
the user has not touched goes to the browser too. So do a request for a security
key (`cross-platform`), the `prf` extension, and a credential list with more than
32 ids or an id over 384 bytes: a shortened list would ask for something else.

**`excludeCredentials`.** When the vault holds a passkey the site excluded, the
app asks whether to tell it. Only after a yes does the site get
`InvalidStateError`; a no looks like any other refusal.

**Time to answer.** The app's prompt stays open for 80 seconds, the native host
waits 90 and the extension 95, for sign-in and registration alike. The order
matters: if the extension gave up first, approving the prompt would save a
passkey the site never heard about.

**Creating a passkey** works the same way, with two extra rules. Custode
creates ES256 credentials only, so a site that will not accept ES256 goes
straight to the browser and you never see a prompt for a registration Custode
could not have served. And a new passkey goes on a record of the site's domain,
or, when there is none, on a new record the app offers to make: the prompt shows
its title, username and website, and it is saved with the passkey in one write.
That wider match only offers records to store a passkey on; it fills nothing.

**Relying-party id.** It must be the page's host or a parent that is not a public
suffix, so `evil.github.io` cannot use `github.io`.

**User verification.** When the site requires or prefers it, the app runs the
system's own check (Touch ID or the login password on a Mac, Windows Hello) after
you choose and before anything is signed or saved, once per request. Only then do
the signed bytes say the user was verified. If you cancel, the site gets
`NotAllowedError`. On a system without such a check (Linux), a site that requires
it is left to the browser; one that prefers it gets a passkey whose signed bytes
say there was no check. `discouraged` never checks. A request from an older
extension does not say what the site wants and is treated as "preferred", the
WebAuthn default.

**Windows and Linux.** There, passkeys work in browsers through this extension
only. Neither platform has a system-level passkey provider for Custode to
register with: Windows 11's provider API requires MSIX packaging, which Custode
does not ship, and Linux has no system provider API. Ed25519 passkeys can now
sign in, alongside ES256. No permission or manifest change is involved.

## Saving an account

After a login, a signup or a change of password, a banner at the top right asks
whether to save the account in Custode, or to update its password. It shows the
site, the user name and never the password. Nothing is written without a click
on **Save** or **Update**.

- **Off until the user says yes.** Turning the overlay on does not turn this on.
  The popup, and the page shown after the first install, ask once; the toolbar
  badge says `new` until then. Showing the question stores the no, so closing it
  is an answer. The choice is `saveConsentV1` in `chrome.storage.local`, the
  worker checks it on every message, and without it the page script adds no
  submit listeners. The same row in the popup turns it on or off later, in open
  pages too. Autofill does not depend on it. At every start the worker closes
  `chrome.storage.local` to content scripts, so a page that took over its process
  cannot say yes for the user.
- **What is read.** The user name and password of a form, when the user submits
  it with a real click or Enter, on HTTPS, in a frame the overlay supports. On a
  login in two steps, the user name of the first step is kept in the worker's
  memory for that tab and origin for at most 5 minutes. Not read: "Forgot
  password?" and "Cancel" presses, a PIN, a form with card fields, and a form or
  region with more than 100 inputs.
- **Who decides.** The app. The page's script gets the same answer whatever the
  vault holds. Same origin (or its `www.` twin) and user name with the same
  password: nothing. Another password: an update. No such account: a save.
  Several matching entries: nothing, since choosing could overwrite the wrong
  one. An update keeps the old password in the entry's history, as far as the
  vault's history limits allow; the banner does not promise it.
- **Placeholders.** Other KeePass apps replace text such as `{TITLE}` or
  `{REF:P@I:...}` when a field is copied or typed. Braces in a user name are
  stored as parentheses. A password cannot be changed, so one that holds such a
  placeholder is refused on **Save** or **Update**, and the app says why without
  showing it. Generated passwords never hold one.
- **With the entry open in the editor.** The editor keeps a password updated
  meanwhile, unless the user typed another one: that is saved, the app says so,
  and the other one is in the history. If the vault's limits would drop it, the
  app asks first. An update never replaces a password that
  changed after the login was submitted.
- **Where the password is.** In the app's memory, for at most 5 minutes. It is
  dropped on any answer, on expiry, when the app locks (for inactivity too) or
  changes vault, when the tab closes and when saving or the overlay is turned
  off, also by taking the site permission back in the browser. Only removing or
  disabling the whole extension tells nobody: the 5 minutes apply. While locked the app takes nothing in, and an accept that has not reached
  the file yet writes nothing. The banner asks the app every 5 seconds and goes
  away when the offer is gone.
- **Where the banner shows.** In the top page of the same tab, on the same
  registrable domain. Not while the login or sign-up form is still there, or the
  first step of a login is, which is how a failed one looks.
  A login sent from a frame also waits for that frame: the worker, which has the
  frame's id from the browser, asks the content script there, and only its origin
  and a yes or no come back. If the frame is gone, or is now on a blank page or
  another site, the other frames on the login's registrable domain are asked
  instead. Frames of other sites are never asked and cannot hold the banner
  back. No answer within 2 seconds means wait. The top page asks again every 5
  seconds. A form hidden or moved off screen counts as gone, except when a page
  of another origin hides the whole frame: that cannot be seen from inside, so
  the banner keeps waiting.
- **Who can answer.** A trusted click, after the browser has reported the banner
  uncovered and still for half a second (Intersection Observer v2). **Not now**
  and **Never for this site** work at once. If something of the page covers them,
  a press there only puts the banner away.
- **Never for this site** is stored by the app as the site's origin. Undo it in
  Settings > Autofill & browsers > the browser setup page.
- **What the page can see.** That an element was added, its size, and clicks on
  it. So a page can tell that an offer was made for a login it already knows, but
  not whether it is a save or an update: both look the same from outside, and the
  text is drawn by the style sheet, where `window.find()` does not look.

The extension sends a login only when `hello` lists `saveCredentialV1`, which the
native host copies from the running, unlocked app. Messages: `saveCapture`,
`saveOffer`, `saveAnswer`. The last `hello` counts, usually the one sent when a
field got the focus, and one that times out is asked again once. The save messages
have a long timeout: on a busy computer giving up on one would lose the offer.

## One global switch, and revoke

- The overlay is **off by default**. The user turns it on from the popup or
  from the page opened on first install (`popup.html#welcome`), which request
  both optional host patterns in the same user gesture. While it is off the
  toolbar badge reads "off"; if Chrome took the permission back, the popup says
  so. Updating never opens the page.
- Turning it off commits the durable `enabled: false` first, then tears down:
  live documents are told to remove themselves, the content script is
  unregistered, and the host permission is handed back. The commit precedes
  every side effect, so a browser crash mid-teardown can never leave the
  feature authorized.
- The *off* switch is reachable from any page, including `chrome://` pages —
  a permission the user cannot withdraw from where they are standing is one
  they effectively cannot withdraw.
- Revoking the permission from `chrome://extensions` (outside the popup) is
  also honored: the worker reconciles on cold start, popup open, permission
  removal and disable, and durably disables the overlay. Losing *either* of
  the two patterns counts as a revocation.

### Upgrading from the per-origin build

Earlier builds stored a list of individually enabled origins under
`overlayConfigV1`. That value is not readable by this build and is never
interpreted: the overlay comes up **off** after the upgrade regardless of how
many origins were enabled before, because consent to three named sites is not
consent to all sites. The upgrade also revokes every leftover per-origin host
permission and unregisters every per-origin content script, so no orphan grant
survives it. The user is asked once, explicitly, or the feature stays off.

### Port granularity

Chromium host-permission patterns have no port component, and the granted
patterns now cover every host anyway. **Authorization does not widen with
them**: each frame is bound to its own canonical origin *including the port*,
the native query is made with that exact origin, and a frame claiming a
different one is refused. `https://example.com` and `https://example.com:8443`
remain two different sites to the vault.

## Dynamic injection and teardown

No static content scripts. `content_overlay.js` is registered via
`scripting.registerContentScripts` as a **single** isolated-world registration
over `http://*/*` and `https://*/*` (`document_idle`, `allFrames: true`) while
the switch is on, and unregistered on disable/revoke. The in-page overlay is
a closed-shadow host that renders **metadata only** (title + display service),
and tears down on Escape, focus loss, navigation, page hide, visibility
change, timeout, disable, permission removal, and stale config revision —
removing the host, aborting listeners/observers/timers, and restoring ARIA.

## When the overlay appears

- On a real focus or click of a credential field, and on a field that was
  already focused when the script started (autofocus). Open shadow roots are
  followed; closed ones are not.
- Password fields, and username fields recognised from type, `name`, `id`,
  `autocomplete` and label, with or without a `<form>`. On username-first pages
  only the username is filled and Generate is not offered.
- Never on search, newsletter, contact or comment fields, or on one-time and
  card codes.
- Tabs already open when the switch goes on, or when the extension updates, are
  injected; no reload needed.

- No row is preselected: Enter stays with the page until the user arrows into
  the list. Typing or IME composition closes the overlay; ArrowDown, a click or
  a new focus brings it back.

## Where Generate is offered

Only on a signup or change-password form: a password field marked
`autocomplete="new-password"`, or two or more password fields. The generated
value goes into the focused field and into other empty new or confirmation
fields, never into the current password. After a `new-password` hint only
hinted or confirm-named fields are filled. With two fields and nothing saying
what they are, only the second is offered, and only it is filled. A lone
`new-password` field on a page that says it is a login is ignored.

A page can focus a field by script, so the page-readable rows for assistive
technology appear only after a click, Tab or arrow key on the field. The
visible overlay still has a size the page can measure, which hints at whether
there are matches and how many.

## Matching hosts

Exact origin (scheme, host, port), with one exception: `www.X` and `X` are
fillable for each other when both page and entry are HTTPS on the same port.
IP addresses, `localhost` and shared suffixes (`co.uk`, `github.io`, ...) are
excluded, using the Public Suffix List bundled in
`lib/core/utils/public_suffix_list_data.dart` (refresh it with
`python3 tool/update_public_suffix_list.py`). The rule lives in `browser_exact_origin.dart`, so it needs the
matching native host and app, not just a new extension. Passkeys are unchanged.

## Frame and restricted-page limits

- Supported: the top frame and same-origin child frames.
- Cross-origin child frames are supported and are bound to the **child's** own
  origin, never the top document's — an authorized top page cannot make the
  app answer on behalf of an embedded third-party frame.
- A child frame whose **top document** has no canonicalizable origin (an
  http(s) iframe inside a `file://`, `view-source:`, `data:` or PDF-viewer tab)
  is classified unsupported and never queries or fills. The broad grant makes
  this case more common, not less: such frames used to go uninjected.
- Restricted pages (`chrome://`, the Web Store, other extensions' pages,
  `file://` without explicit permission) cannot be injected. Where a limit is
  detectable the overlay shows an unsupported state directing the user to copy
  manually from the Custode app. The extension has **no clipboard path**.

## Worker cold-start recovery

MV3 terminates the service worker at will. All durable state (the overlay
switch, badge state) lives in `chrome.storage`; on cold start the worker
reconciles registered content scripts and granted permissions against committed
config, sweeps orphans, and rebuilds the badge. A worker restart costs a re-read and
redraw, never a lost authorization and never a widened one.

## Native host capability (exact origin)

The native messaging host manifest lists exactly **one**
`chrome-extension://<id>/` entry in `allowed_origins`. The v2 protocol
(metadata search, pending association, explicit reveal-for-fill) requires no
broader registration. Reinstall/re-register the host only when the host binary
path or the extension ID changes; a Chrome restart picks up manifest changes.

## Secret policy

- Overlay and popup DOM, attributes, datasets, logs, globals, and storage are
  metadata-only. No username or password appears anywhere in them.
- Plaintext is revealed only on an explicit fill action: the native host
  re-validates the strong match and asks the running unlocked app over a
  loopback token bridge; the injected function writes the values into the page
  inputs, dispatches `input`/`change`, never submits, then drops every
  reference.
- Never via clipboard. Never persisted. Never logged.
- Do not put vault passwords, key file paths, database paths, or other secrets
  in extension files, console output, DOM nodes, or browser storage.

## Password generation (Slice B)

The overlay's **Generate** row is active only when the running Custode app
advertises the `generatePendingEntryV1` capability through the native host
(`hello`). With an older host or app the row stays disabled and reads "Open
Custode to generate a password." — it directs the user to the app and never
promises in-page generation; there is **no fallback** generation in the
extension or native host, and no default settings.

How a generation actually works, and who owns what:

- **The app generates and the app saves.** An explicit click (or Enter on the
  arrow-selected row) asks the running unlocked app — via the native host —
  to generate a password with the app's own committed generator settings. The
  extension cannot send, override, or even express settings: the request
  schema has no field for them.
- The app creates an **app-owned pending entry** for the exact origin. The
  user completes the save **inside the Custode app** through the normal
  new-entry confirmation; the page and the extension cannot auto-save
  anything into the vault.
- The pending entry **expires after at most 5 minutes** (or on lock, vault
  switch, vault close, or app exit). If it expires, generate again.
- The extension fills the generated password into the focused password field
  **once**, never submits the form, then tears the overlay down. It does
  **not save and does not remember** the generated password, and it never
  receives or stores the pending-entry id. A worker/page reload cannot replay
  a generation: the one-shot token is consumed before the native request is
  issued.

## Production setup

1. Install Custode from Chrome Web Store. Published extension ID:
   `ogjmlkogmogijgpflnjifiobdmnmommh`.
2. Open **Desktop browser extension** in the Custode app.
3. On Windows/Linux, click **Configure Chrome**. On macOS, download and run
   the signed **Custode Chrome Support** package offered by the app.
4. Restart the browser, unlock the vault, then open the extension popup.

Users never need to copy the ID, enable Developer mode, install Dart, or run
terminal commands.

### macOS signing/TCC notes

- The host is a Dart AOT binary. The Apple hardened runtime blocks Dart AOT's
  snapshot mapping, so signing with `--options runtime` requires the
  `com.apple.security.cs.allow-unsigned-executable-memory` entitlement — a
  hardened-runtime-signed host without it dies on launch (SIGKILL) and the
  extension only sees "host unavailable". `tool/package_native_host_macos.sh`
  signs it ad hoc with the hardened runtime (required for notarization) and
  `tool/native_host_macos.entitlements`; officina's release pipeline signs it
  again with the Developer ID and the same entitlements.
- On macOS Sequoia, group containers are covered by "App Data protection": a
  process reading one without being a member of the group triggers the
  "would like to access data from other apps" TCC prompt — and because the
  host is ephemeral (spawned per browser request, <1s lifetime) the grant
  does not attribute reliably, so the prompt reappears on every spawn
  (observed with the legacy group). Signature *membership* suppresses the
  prompt entirely, but Sequoia only honors it for group IDs prefixed with
  the signing Team ID (observed: per-spawn prompts on the non-prefixed
  `group.dev.camillobucciarelli.kdbxKeyVault`, zero prompts on the
  Team-prefixed group across repeated third-party-parented spawns of a
  Developer-ID-signed probe). The browser store therefore lives in a
  dedicated Team-ID-prefixed group container,
  `A8QUU5F9G3.dev.camillobucciarelli.kdbxKeyVault.browser`. Two groups by
  design: the legacy group stays with the app and the Apple autofill
  CredentialProviderExtension; the host declares only the browser group
  (least privilege — it cannot read the credential provider's container).
  On first bridge start the app deletes the old `browser_v2` store from the
  legacy container so no stale bearer token is left behind. The production
  package already signs with `tool/native_host_macos.entitlements`; a
  locally built host (`tool/build_native_host.sh`) is unsigned and must be
  re-signed for the promptless path to work in development:

  ```bash
  codesign --force --options runtime \
    --entitlements tool/native_host_macos.entitlements \
    --sign "Developer ID Application: <name> (<TEAM_ID>)" \
    desktop/native_host/keyvault_native_host
  ```

  Security analysis (why this does not weaken anything): pre-Sequoia the
  Group Container never protected this store from other non-sandboxed
  processes of the same user, so membership restores the pre-Sequoia status
  quo rather than widening access. The store directory and files are written
  `0700`/`0600` (same-user POSIX protection, equivalent to any user-level
  secret store). The bearer token in `bridge.json` is not sufficient to
  reveal secrets on its own: a caller also needs loopback access to the
  bridge port, the descriptor's triple binding
  (`databaseId`/`cacheGeneration`/`bridgeGeneration`) to match the live
  cache, the vault to be unlocked in the app, and a page origin the reveal
  policy authorizes. The `.kdbx` vault itself is never in this store.

## Development install

1. Open `chrome://extensions` or `edge://extensions`, enable **Developer
   mode**, click **Load unpacked**, select `desktop/browser_extension`.
2. Copy the extension ID and register the native host as described in
   `../../docs/desktop_browser_autofill.md`.

Host registration helpers from the repository root:

```powershell
.\desktop\native_host\install_host_windows.ps1 -Browser Chrome -ExtensionId <EXTENSION_ID>
```

```bash
./desktop/native_host/install_host_linux.sh <EXTENSION_ID>   # --browser chromium for Chromium
./desktop/native_host/install_host_macos.sh <EXTENSION_ID>   # pass `edge` for Microsoft Edge
```

Expected Native Messaging host name:

```text
dev.camillobucciarelli.keyvault_native_host
```

## Automated and manual checks

Automated (CI runs the first two on every PR):

```bash
node --test desktop/browser_extension/test/*.test.js   # Gate A0 harness
node --check desktop/browser_extension/<each runtime .js>
node tool/mutation_runner.mjs --check                  # mutation gate
python3 -m json.tool desktop/browser_extension/manifest.json
./desktop/browser_extension/package_extension.sh
```

Manual: keyboard-only navigation, screen reader smoke (NVDA/VoiceOver), and
the Chrome/Edge install/grant/revoke matrix (spec 009 A046).

### Visual baselines

Pixel acceptance for the overlay runs in ONE canonical environment: a Linux
x86_64 OCI image pinned by immutable digest plus an exact Chrome for Testing
build (version, archive SHA-256, and binary SHA-256), all locked in
`test/visual_environment_v1.json` together with timezone, locale, the
installed font-set hash, and the full rendering flag list. Any mismatch —
image contents, Chrome hash, fonts, timezone — fails loudly before capture;
there is no skip path and no mutable-tag fallback.

```bash
# Recapture into test/screenshots/actual/ and compare decoded pixels + the
# approved sha256 per baseline against test/screenshots/expected/. Never
# rewrites expected/. Exit 0 = all 18 baselines match.
./desktop/browser_extension/test/run_visual_baselines.sh --verify

# Regenerate expected/ + visual_baselines_v1.sha256. ONLY after human design
# review; commit both together or the inventory test and --verify reject the
# unapproved edit.
./desktop/browser_extension/test/run_visual_baselines.sh --approve
```

Requires `podman`. On Apple Silicon the amd64 image must run under a
Rosetta-enabled podman machine (qemu TCG cannot run Chrome — the run then
fails on CDP timeouts, never silently):

```bash
printf '[machine]\nprovider = "applehv"\nrosetta = true\n' > /tmp/kv-machine.conf
CONTAINERS_CONF_OVERRIDE=/tmp/kv-machine.conf podman machine init kv-visual-amd64
CONTAINERS_CONF_OVERRIDE=/tmp/kv-machine.conf podman machine start kv-visual-amd64
KEYVAULT_VISUAL_PODMAN_CONNECTION=kv-visual-amd64 \
  ./desktop/browser_extension/test/run_visual_baselines.sh --verify
```

Every run captures the 18 scenarios TWICE with fresh browser profiles and
requires the two passes to be byte-identical (determinism proof re-established
on every run). The capture drives the UNMODIFIED production
`overlay_security.js` + `content_overlay.js` loaded as an unpacked extension in
Chrome for Testing; scenario states come from a test-only background stub under
`test/visual/harness/` that is never packaged. The supplemental inventory test
(`test/visual_inventory.test.js`, runs in the normal Gate A0 suite) asserts the
exact 18 basenames and that every committed expected PNG still matches its
approved hash. Windows/macOS/Edge remain DOM/geometry/manual-smoke
environments, never pixel authorities.

## Package contents

`./desktop/browser_extension/package_extension.sh` builds
`dist/keyvault-browser-extension.zip` from an explicit allowlist:
`manifest.json`, `background.js`, `overlay_security.js`,
`overlay_lifecycle.js`, `overlay_routes.js`, `content_overlay.js`,
`popup.html`, `popup.js`, `popup.css`, `tokens.css`, this README, the four
declared icons, and the AGPL license files. Nothing under `test/` (including
the `session_helpers.js` harness), no fixtures, screenshots, source maps,
visual manifests, or environment files. The test suite asserts both the
presence of every runtime file and the absence of the excluded ones; any task
that adds a runtime file updates the allowlist in the same commit.
