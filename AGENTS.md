# Repository Guidelines

`CLAUDE.md` is a symlink to this file — one set of instructions for every agent. Edit this file.

A cross-platform Flutter password manager (Android, iOS, macOS, Windows, Linux) storing vaults in the KeePass `.kdbx` format, with Android/Apple autofill integration and a desktop browser autofill bridge.

The app is named **Custode** (formerly KeyVault). The old name survives only in identifiers that are already published or persisted on users' devices, and those must not be renamed: bundle IDs and `applicationId` (`dev.camillobucciarelli.kdbxKeyVault*`), the App Group and keychain groups, method channels and intent extras (`dev.camillobucciarelli.keyvault*`), the native host name, binary and install directories (`keyvault_native_host`, `Application Support/KeyVault`, `%LOCALAPPDATA%\KeyVault`, `~/.local/share/keyvault`), the Android autofill and credential provider component classes (`KeyVaultAutofillService`, `KeyVaultCredentialProviderService`, which Android stores as the user's chosen provider), the Windows `ProductName` (it names the app data directory), on-disk paths such as `.keyvault_autofill` and `KeyVault/AutofillBrowserV2`, the extension wire protocol and page globals (`KEYVAULT_V2_*`, `keyvault-overlay-v1`, `keyvault-passkey`, `__keyvault*`), release asset names the app downloads (`keyvault-chrome-support-macos.pkg`), and the privacy policy URL. Use Custode everywhere else.

## Project Structure & Module Organization

Cross-feature infrastructure lives in `lib/core/`. Keep one Password Manager feature under `lib/features/password_manager/{data,domain,presentation,di}`; do not split cloud sync, autofill, or vault workflows into new top-level features without an approved spec.

Three BLoCs (`presentation/bloc/{database_selection,database_unlock,vault}`) stay thin: event/state translation only. Put atomic business actions with policy, validation, or transaction value in `domain/usecases/`; put multi-step sequencing and rollback in `presentation/coordinators/` (`database_session_coordinator.dart`, `vault_session_coordinator.dart`, and dedicated integration coordinators). Do not create one-line pass-through use cases only for symmetry. Large screens are split into `*.part.dart` files assembled by the owning screen.

Domain repository/port contracts define application-required behavior; data implements them. Data sources own direct persistence, API, plugin, or platform access. Data services own technical integration and transaction mechanics by composing those sources. Presentation never imports data implementations or provider SDK types.

DI uses `get_it`, split across `lib/core/di/core_di.dart` and `lib/features/password_manager/di/*.dart`, assembled by `lib/injection_container.dart`. `data/services/vault_kdbx_service.dart` owns semantic KDBX parsing/edits. Approved raw-byte replacement, import, and sync writers remain in data services/orchestrator paths under shared `DatabasePathMutex`, backup, and safe-writer invariants; never bypass those protections or imply every vault write routes through `VaultKdbxService`.

officina's release pipeline compiles with three more dart-defines, the same in every app: `APP_VERSION` (`X.Y.Z`), `APP_BUILD` (`N`) and `APP_CHANNEL` (`beta` or `release`). `lib/core/update/update_check_cubit.dart` reads them. Without them, as in a local build and in today's `release.yml`, the version is the literal there and the update check reads `latest.json`; with them it reads the `version.json` of the build's platform and channel. `.env.dart.define.example.json` lists every other key a release needs, with placeholders only: officina refuses to release if `ENV_DART_DEFINE` lacks one of them.

Cloud sync supports Google Drive and Dropbox behind one port, `CloudStorageProvider`; Dropbox is specified in issue #296, on top of [Spec 010](specs/010-multi-cloud-storage/spec.md).

- Remote identity is always `(providerId, remoteFileId)`. A database is linked to one provider, and its mapping names it.
- `CloudStorageProviderLookup` is the only place that picks a provider. It holds exactly two, with no registry, factory or fallback; an unknown id fails with `unsupportedProvider` before any I/O. Dropbox is registered only when the build has `DROPBOX_APP_KEY`; without it, Dropbox is unsupported.
- `DROPBOX_APP_KEY` is a public dart-define. The release workflow stops before the version bump when the `ENV_DART_DEFINE` secret has no valid one. An app secret must never reach the repository, CI or a build.
- Providers throw only `CloudStorageException`. Sync compares content through the provider's `checksumOf`, never with a direct MD5.
- Pass `updateFile` the revision of the metadata read the decision was based on, never one fetched just before the upload. Dropbox enforces it and refuses a stale write with `conflict`; Google ignores it.
- The UI takes a provider's name and texts from `SyncProviderPresentation` (`presentation/utils/sync_provider_presentation.dart`) and offers only the ids in `availableProviderIds`. Do not promise for one provider what only the other does: only Google Drive is known to keep the version not picked in a conflict.
- Sign-ins started from an open vault go through `CloudReconnectCoordinator`, not a BLoC handler.
- The remote is one normal `.kdbx` at every instant. A new adapter needs sanitized live evidence under `specs/010-multi-cloud-storage/evidence/`.

Autofill has two live paths: Apple (`apple_autofill_v2_coordinator.dart` + `ios/CredentialProviderExtension`, `macos/CredentialProviderExtension`) and desktop browsers (`desktop_browser_autofill_*.dart` + `desktop/native_host/` + `desktop/browser_extension/`). The native messaging protocol is Dart in `tool/native_host_protocol.dart`, entry point `tool/native_host.dart`.

## Build, Test, and Development Commands

```bash
flutter run --dart-define-from-file=.env.dart.define.json   # OAuth ids required; see .env.dart.define.example.json
flutter test
flutter test test/features/password_manager/data/services/vault_kdbx_service_test.dart
flutter analyze
tool/build_prod_packages.sh --platforms android,linux        # artifacts -> dist/prod_packages/<timestamp>/
tool/build_native_host.sh                                    # compile desktop native host
desktop/browser_extension/package_extension.sh               # zip the extension
flutter pub run flutter_launcher_icons                       # after changing assets/logo/
```

### Flutter toolchain pin

Flutter is pinned to the exact version **3.50.0** (stable, revision `ab2912035e`, Dart 3.14.0).

**`.fvmrc` is the single source of truth.** It holds `{"flutter": "3.50.0"}` and
nothing else restates the version:

- Locally, `fvm flutter …` reads it.
- In CI, every `subosito/flutter-action@v2` step passes
  `flutter-version-file: .fvmrc` (the action parses that file's `flutter` key
  directly). Do **not** add a `flutter-version:` next to it — the action refuses
  both at once, and a second copy of the version is how local and CI drift apart.
- `tool/pinned_flutter.sh`, sourced by `tool/build_prod_packages.sh` and
  `tool/package_native_host_macos.sh`, reads it too, prepends a matching fvm SDK to
  `PATH` when it finds one, and then **fails the build** if the resolved
  `flutter --version` is not the pinned one.

The pin is an exact version, not the `stable` channel, because a channel moves
under the repo: when stable advanced from 3.44.8 to 3.47.1 a clean checkout of
`main` went from 1318 passing tests to 42 golden failures (sub-1% antialiasing
diffs) plus a `pub get --enforce-lockfile` failure, with no change to the code.
A moving toolchain means the test gate is not reproducible from the repository —
a fresh clone and CI can disagree with each other and with yesterday's green run.

**To upgrade the toolchain** (a dedicated change, never a side effect of
something else):

1. Bump the version in `.fvmrc`. That is the only place it is written.
2. `fvm install && fvm use <version>`, then `fvm flutter pub get`.
3. Regenerate the golden files and review the diffs — confirm they are rendering
   changes from the new engine, not real UI regressions.
4. Run `fvm flutter analyze` and the full `fvm flutter test`, and record the
   before/after counts in the PR.
5. Update the version and revision quoted in this section.
6. Install the new version on the self-hosted runners (below) *before* the next
   release, or their jobs will fail the version check by design.

#### Self-hosted release runners

The `ios` and `macos` jobs in `release.yml` run on `runs-on: self-hosted` and have
no `flutter-action` step, so nothing in the workflow installs a toolchain — they
build with whatever Flutter the machine provides. These jobs produce the
*published* artifacts, so a wrong version there ships a binary rather than merely
reddening a test.

The repo cannot install software on those machines, so instead it refuses to build
with the wrong one: `tool/build_prod_packages.sh` (the single entry point for all
five build jobs) resolves and verifies the version as described above. A
mismatched runner now fails loudly with an actionable message instead of silently
shipping.

Whoever administers those runners must therefore keep the pinned version present,
by either:

- installing fvm and running `fvm install 3.50.0` once, so the SDK is at
  `~/fvm/versions/3.50.0/` where the script looks; or
- putting Flutter 3.50.0 itself on the runner's `PATH`.

The `ios-app-store-publish` and `macos-app-store-publish` jobs are also
self-hosted but do not need Flutter: they download an artifact built by an earlier
job and upload it.

### Two macOS targets

`macos/Runner.xcodeproj` has two app targets with the same sources: `Runner`, and `Store` (scheme `Store`, configuration `Release-store`, `flutter build macos --flavor store`) for the Mac App Store build of officina's release pipeline. Add every Swift file, resource, build phase or build setting of the app to both. `tool/ci/build.sh`, which the gate runs, builds them and fails if their files differ.

## Coding Style & Naming Conventions

`analysis_options.yaml` includes `package:flutter_lints/flutter.yaml` with no overrides. Default `dart format` (2-space indent). Files are snake_case; test files mirror the `lib/` path under `test/` with a `_test.dart` suffix.

## Testing Guidelines

`flutter_test`; tests live in `test/` mirroring `lib/`, plus `test/tool/native_host_test.dart` for the native host protocol. CI (`.github/workflows/pr.yml`) runs on every PR into `main` and `release/**`, and on every push to `main`. Its `gate` job calls the Gate PR shared by the Flutter apps, [`camillobucciarelli/officina`](https://github.com/camillobucciarelli/officina), pinned to a commit SHA: `dart format`, `flutter analyze --fatal-infos`, the tests on Linux and Windows, the goldens on macOS, osv-scanner, gitleaks and an unsigned build for each platform (on a PR only when native code, dependencies or CI files change; on `main` always). `t111-platform-artifact`, `extension-tests` and `release-hooks` are Custode's own jobs. `pr-ok` sums up all of them and is the one to require in branch protection. Still run `dart format .`, `flutter analyze` and `flutter test` before pushing, so a failure shows up locally first.

The shared jobs run the tests through `tool/ci/test.sh`, which also runs the `packages/kdbx` suite, except for goldens. Every test file in `test/goldens` starts with `@Tags(['golden'])` followed by `library;`: without the tag a golden runs on Linux and Windows too, and fails there.

**Test order must not matter.** The PR jobs always run the suite under a fresh `--test-randomize-ordering-seed` (printed in the job log; pass the same value to `flutter test` to reproduce), so a new order dependence fails immediately instead of lying dormant until something reshuffles the suite. Goldens run in their own `golden` job on macOS, also in random order, because the reference PNGs are rendered on macOS and other systems rasterize fonts differently; when it fails, the expected, actual and diff images are in the `golden-failures` artifact. When you touch a golden or its harness, still run `flutter test test/goldens --test-randomize-ordering-seed=$RANDOM` locally as well as the plain run. Two rules keep goldens order-independent: never resolve `di.sl<T>()` inside `dispose()` (capture the dependency in `initState` — teardown must not require the locator to still be registered), and warm any `Image.asset` a golden renders via `warmUpGoldenAssets()` in `setUpAll`, because asset decoding completes on the real event loop and `pumpAndSettle()` never advances it, so whichever test mounts the asset first would otherwise capture a blank image.

**No Mac at hand:** the `Update goldens` workflow (`.github/workflows/update-goldens.yml`, `workflow_dispatch` only) runs the golden suite on a GitHub-hosted macOS runner. With `commit` off it only reports which committed images that runner draws differently; with `commit` on it regenerates them, checks them in random order, and pushes one commit to the dispatched branch. It refuses to commit to `main`.

**Windows prerequisite:** three QA suites build a `/var`→`/private/var`-style path divergence with `Link.create`, which on Windows requires Developer Mode or an elevated shell. Without it these files fail locally for environment reasons only — they are not skipped. The hosted `windows-2022` runner can create symlinks, so they run in CI; macOS and Linux are unaffected. Affected files: `test/features/password_manager/data/portable_path_symlink_qa_test.dart`, `test/core/utils/mobile_file_storage_guard_qa_test.dart`, `test/core/utils/mobile_file_storage_guard_bypass_qa_test.dart`.

### Manual, on-demand QA harnesses

Three harnesses run by hand only, never in CI: the spec 008 T111 safe-writer
platform harness, the spec 011 master-password keystore probe, and the iOS
container-relocation harness. Their full procedures and invariants live in the
`manual-qa-harnesses` skill (`.claude/skills/manual-qa-harnesses/SKILL.md`) —
read it before running or changing any of them.

## Commit & Pull Request Guidelines

Conventional Commits (`feat:`, `fix:`, `chore:`, `docs:`, `refactor:`, `ci:`), scope optional (`fix(ci):`).

### Versioning and releases

`version:` in `pubspec.yaml` is `X.Y.Z+N`. Bump `X.Y.Z` by hand in the PR that warrants it. **Never restart or lower `+N`**, not even with an `X.Y.Z` bump: it is one build counter for the whole app, on every version line. The reason is Android: `+N` is the APK's `versionCode` (`versionCode = flutter.versionCode` in `android/app/build.gradle.kts`), and Android refuses to install an APK whose `versionCode` is lower than the one already installed. The APK ships from GitHub releases, so a counter that restarts with the version (as it did from `0.3.0+99` to `0.5.0+4`) leaves installed users unable to update without uninstalling, which deletes the app's data. App Store Connect and the Chrome Web Store only need the number to grow within their own upload history, so one growing counter satisfies all three. The release workflow enforces this: it takes the higher of `pubspec.yaml`'s `+N` and the highest `+N` of any `v*` tag, adds one, and commits the result, so a hand-edited `pubspec.yaml` cannot ship a lower number. The Chrome Web Store caps each version part at 65535, and the workflow fails the `chrome` job above that. The browser extension ships as `X.Y.Z.N` built from that same `pubspec.yaml` version (the release workflow overwrites `version` in `desktop/browser_extension/manifest.json`), so it rides the same bump; keep the manifest's own `version` equal to `X.Y.Z` for local packaging. Nothing ships on merge: `.github/workflows/release.yml` is `workflow_dispatch` only, with a `channel` input:

- `beta` (default) — bumps `+N`, commits `chore: bump build number to vX.Y.Z-beta+N` to the dispatched branch, tags it, and publishes a GitHub **pre-release** with every artifact.
- `release` — same, tagged `vX.Y.Z+N`, a normal GitHub release.

Both channels run the App Store Connect (TestFlight) and Chrome Web Store publish jobs — there is no separate staged/beta track on those stores, so a beta dispatch reaches their users too. Only the GitHub release's pre-release flag and the tag suffix differ.

The `-beta` suffix lives in the tag only; `pubspec.yaml` stays numeric because `CFBundleShortVersionString` rejects pre-release suffixes. Run it with `gh workflow run release.yml -f channel=beta` (or `release`) from `main` — or from `release/X.Y.x` for a maintenance release, since the workflow bumps and tags whichever branch it is dispatched on (see **Branch model** below).

### Hooks for officina's release pipeline

The release will move to the pipeline shared with the other apps ([`camillobucciarelli/officina`](https://github.com/camillobucciarelli/officina)). What only Custode ships goes through two hooks, whose contract is in the officina README: `tool/ci/release_extra.sh <windows|linux|macos> <dir>` adds the native host to the Windows and Linux packages and prepares the unsigned content of `keyvault-chrome-support-macos.pkg`; `tool/ci/release_chrome.sh` leaves the extension zip in `build/chrome/`. `tool/build_prod_packages.sh` already uses the first one for Windows and Linux. `tool/ci/release_hooks_test.sh` checks both, in the `release-hooks` job of `pr.yml`. Do not add `tool/ci/release.sh`: when it exists, officina runs it instead of its own Android, iOS and macOS builds.

### Website and downloads

`https://custode.camillobucciarelli.dev` is a Cloudflare R2 bucket behind a custom domain. It serves the product website (home, download page, guides, support, privacy policy; English at the root, Italian under `it/`) and the sideloadable builds. The `download` job of `release.yml` fills it on every `release` dispatch: it copies the Android APK and the Windows and Linux bundles from the GitHub release into the bucket (a versioned key and a `latest` key each), then builds the website from `site/`, replaces `__VERSION__` with `X.Y.Z.N` in the built HTML and uploads every file at its relative key. `tool/release/download_check.sh` builds and checks the site first; when you add or rename a download link, change `site/content/*/download.html`, that script and the job together. To publish the website alone, without a release of the app, dispatch `gh workflow run release.yml --ref main -f only=site`: it builds nothing, bumps nothing, reaches no store, and the pages name the version in `latest.json`; when a guide describes something newer than that version, say from which version it works. A `beta` dispatch does not touch the bucket, and a dispatch from a branch other than the default one uploads only the versioned keys. The job needs the secrets `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`, `R2_ACCOUNT_ID` and `R2_BUCKET`; without them it warns and publishes nothing. The root `/` works only through a Cloudflare Transform Rule set by hand in the dashboard (rewrite path `/` to `/index.html`).

Website source is `site/` (`site/README.md` has the fragment conventions and how to add a guide). Build with `python3 site/build.py` (standard library only, output in `build/site`), check with `bash tool/release/download_check.sh`. Four rules: every internal link is relative and names its `.html` file (R2 serves no directory index, so `it/index.html`, never `it/`); fonts are self-hosted from `assets/fonts/` and no page loads anything from another host; content exists in both languages under the same path; downloads come from the bucket only, so no page links to GitHub releases (the check fails on one). The privacy page is rendered from `PRIVACY.md` at build time: when the policy changes, also check the Italian summary in `site/content/it/privacy.html`.

### Passkey browser allowlist

`android/app/src/main/res/raw/passkey_privileged_apps.json` is Google's list of the browsers whose web origin Android passkey sign-in trusts. It is committed: with each `X.Y.Z` bump run `tool/update_passkey_privileged_apps.sh`, which downloads and validates it, and commit the difference in a PR. Never edit it by hand.

### Branch model

`main` is the trunk and the default base for every branch: features, fixes and
spec work all target it, and its `version:` is the line that ships next. Beta is
a **channel, not a branch** — `release.yml` takes it as a dispatch input, so a
beta needs no base branch of its own; what a beta changes is the tag suffix and
the GitHub pre-release flag, not where the code lives.

A `release/X.Y.x` branch exists for exactly one situation: a fix has to ship on a
version line that is already published while `main` has moved past it. Do not
create one preemptively — a line with nothing to fix does not need a branch.

When that situation arrives:

1. Branch `release/X.Y.x` from the released tag it continues (`vX.Y.Z+N`), never
   from `main` — `main` carries a higher `version:`, and basing a maintenance
   line on it would ship a version that moves backwards.
2. Do the work on `hotfix/X.Y.Z` cut from that branch, and open the PR **into
   `release/X.Y.x`**. A PR from this base into `main` reads as a revert of
   everything merged since the tag.
3. Bump the patch digit on that line in the same PR — `0.5.0` → `0.5.1` — and
   leave the build counter after the `+` alone: the release workflow continues
   it from the highest tag on any line (see **Versioning and releases**). Mirror
   `kApplicationVersion` in the settings screen, as any version bump does.
4. Dispatch `release.yml` **from `release/X.Y.x`** to ship it: the workflow bumps
   and tags whichever branch it is dispatched on, so nothing else is needed.
5. **Port the fix to `main`** in its own PR, by cherry-pick. This step is not
   optional: a fix that lives only on a maintenance line is a bug the next
   version reintroduces. Never merge `release/X.Y.x` into `main` — that drags the
   older line's `pubspec.yaml` back with it. Expect the cherry-pick to conflict
   where the two lines have diverged, and resolve in favour of the target
   branch's own API.

The branch stays after the release, so the next fix on that line has a base.

## Agent skills

### Issue tracker

Ordinary requests use GitHub Issues. A roadmap spec is also a GitHub issue, labelled `spec`, and that issue is the spec: its body holds the document and the task checklist. `specs/` is an archive. See `docs/agents/issue-tracker.md`.

### Triage labels

Ordinary issues use the seven default triage labels: `bug` and `enhancement` for category, `needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, and `wontfix` for state. Issues labelled `spec` are excluded. See `docs/agents/triage-labels.md`.

### Domain docs

Single-context: one `GLOSSARY.md` at the repo root and ADRs in `docs/adr/`, both created when the first term or decision is recorded. See `docs/agents/domain.md`.

### External peers

`auto`: `code-review` and `jury` call a Claude or Codex peer only when the host supports it, default model, effort `high`. See `docs/agents/cross-model.json`.

## Agent Instructions

Per `.github/copilot-instructions.md`: if `graphify-out/GRAPH_REPORT.md` exists, read it before answering structural questions about the repo.

## Spec Task Tracking

A roadmap spec lives in its GitHub issue (label `spec`), on Projects v2 #2. The issue body is the source of truth: the spec in the `to-spec` shape (Problem Statement, Solution, User Stories, Implementation Decisions, Testing Decisions, Out of Scope, Further Notes) and then a `## Tasks` checklist. Nothing generates or overwrites it. There is no sync script and no sync workflow.

When work that completes a task merges into `main`, tick that task's box in the issue body (`- [ ]` to `- [x]`). Tick a box only when that task's own acceptance criteria are met and its tests pass, and only for merged work: an open PR never counts. Edit the body with care, change only the lines you mean to change, and keep the task ids (`T001`, ...) stable.

The board does not follow by itself. When you tick the last box, close the issue as completed and set its card to `Done`. When the first box is ticked or a PR for the spec opens, set the card to `In Progress`. Report the board state after a spec change.

`specs/NNN-slug/` is an archive of the documents the issues were written from. For the specs that were open at the conversion (010 to 017 and 023), `spec.md` and `tasks.md` are frozen: do not tick or edit them, the issue has replaced them. Their supporting documents (`plan.md`, `data-model.md`, `contracts/`, evidence files) stay live and the issue links to them. A new spec is a new issue, not a new `specs/` directory.

## Agent Branch Workflow

- Before changing files for an isolated development task, create a dedicated branch from `origin/main`, unless the user names another base.
- Use branch names `feat/<slug>`, `fix/<slug>`, `refactor/<slug>`, or `chore/<slug>`.
- A fix for an already-published version line uses `hotfix/<X.Y.Z>` cut from `release/X.Y.x`, not from `origin/main`. See **Branch model** above for the whole sequence, including the mandatory port back to `main`.
- If the shared worktree contains unrelated changes, do not switch branches. Create a separate Git worktree for the task instead.
- Do not reuse or modify another agent's branch or worktree.
- Do not push, merge, rebase, delete branches, open pull requests, or commit unless the user explicitly requests it.
- Before finishing, run relevant tests and report the branch name, worktree path when applicable, and verification performed.

## Agent Memory

- Update this file only when a repeated practice becomes a stable repository convention.
- Do not persist passwords, tokens, personal data, private keys, or other secrets in agent memory.

## Approach

- Read existing files before writing. Don't re-read unless changed.
- Thorough in reasoning, concise in output.
- Skip files over 100KB unless required.
- No sycophantic openers or closing fluff.
- In agent responses, avoid emojis and em-dashes.
- Do not guess APIs, versions, flags, commit SHAs, or package names. Verify by reading code or docs before asserting.
