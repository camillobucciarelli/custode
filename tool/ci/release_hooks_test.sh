#!/usr/bin/env bash
# Runs the release hooks for the system it is on and checks what officina
# expects from them. No signing identity or secret is needed.
# Usage: release_hooks_test.sh   (after `flutter pub get`)
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

fail() {
  echo "::error::$1" >&2
  exit 1
}
tmp="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/release-hooks.XXXXXX")"
trap 'rm -rf "${tmp}"' EXIT
export VERSION=9.8.7 BUILD=654 CHANNEL=beta PUBLIC=9.8.7-beta.654

# Every path the hook left under a directory must be the expected one, no more.
same_files() { # <dir>, expected list on stdin
  diff <(LC_ALL=C sort) <(cd "$1" && find . -type f | sed 's|^\./||' | LC_ALL=C sort) ||
    fail "Unexpected files in $1"
}

case "$(uname -s)" in
  Darwin)
    tool/ci/release_extra.sh macos "${tmp}"
    root="${tmp}/keyvault-chrome-support-macos.pkg/dev.camillobucciarelli.keyvault.native-host"
    manifest=NativeMessagingHosts/dev.camillobucciarelli.keyvault_native_host.json
    same_files "${tmp}" <<EOF
$(for f in keyvault_native_host keyvault_native_host-arm64 keyvault_native_host-x86_64 LICENSE LICENSE-EXCEPTIONS.txt; do
  echo "${root#"${tmp}"/}/Library/Application Support/KeyVault/NativeMessagingHosts/${f}"
done
for d in Google/Chrome Microsoft/Edge "Application Support/BraveSoftware/Brave-Browser" "Application Support/Vivaldi" \
  "Application Support/Chromium" "Application Support/com.operasoftware.Opera"; do
  echo "${root#"${tmp}"/}/Library/${d}/${manifest}"
done)
EOF
    # officina signs again and takes the entitlements from this signature.
    for arch in arm64 x86_64; do
      codesign -d --entitlements - --xml \
        "${root}/Library/Application Support/KeyVault/NativeMessagingHosts/keyvault_native_host-${arch}" 2> /dev/null |
        plutil -convert json -o - - |
        jq -e '."com.apple.security.cs.allow-unsigned-executable-memory" and
          ."com.apple.security.application-groups" == ["A8QUU5F9G3.dev.camillobucciarelli.kdbxKeyVault.browser"]' \
          > /dev/null || fail "Wrong entitlements in the ${arch} host"
    done
    # The Dropbox scheme of the iOS app: added for a good key, none without a
    # key, and the build stops on a malformed one.
    scheme() { # <key>
      echo '{}' | plutil -convert xml1 -o "${tmp}/Info.plist" -
      TARGET_BUILD_DIR="${tmp}" INFOPLIST_PATH=Info.plist \
        DART_DEFINES="$(printf 'OTHER=x' | base64),$(printf 'DROPBOX_APP_KEY=%s' "$1" | base64)" \
        sh ios/Runner/register_dropbox_url_scheme.sh 2> /dev/null || return
      plutil -extract CFBundleURLTypes.0.CFBundleURLSchemes.0 raw "${tmp}/Info.plist" 2> /dev/null || echo none
    }
    [[ "$(scheme abc-123)" == db-abc-123 ]] || fail "No Dropbox scheme for a good key"
    [[ "$(scheme '')" == none ]] || fail "A Dropbox scheme without a key"
    for bad in 'abc 123' your-dropbox-app-key; do
      ! scheme "${bad}" > /dev/null || fail "The Dropbox key ${bad} was accepted"
    done
    ;;
  Linux)
    tool/ci/release_extra.sh linux "${tmp}"
    same_files "${tmp}" <<'EOF'
desktop/native_host/install_host_linux.sh
desktop/native_host/keyvault_native_host
desktop/native_host/keyvault_native_host.sh
desktop/native_host/manifests/chrome/dev.camillobucciarelli.keyvault_native_host.json
share/icons/hicolor/512x512/apps/dev.camillobucciarelli.kdbxKeyVault.png
EOF
    for f in install_host_linux.sh keyvault_native_host keyvault_native_host.sh; do
      [[ -x "${tmp}/desktop/native_host/${f}" ]] || fail "${f} is not executable"
    done
    ;;
  MINGW* | MSYS*)
    tool/ci/release_extra.sh windows "${tmp}"
    same_files "${tmp}" <<'EOF'
desktop/native_host/install_host_windows.ps1
desktop/native_host/keyvault_native_host.exe
desktop/native_host/manifests/chrome/dev.camillobucciarelli.keyvault_native_host.json
EOF
    echo "release hooks ok (no zip here: the Chrome hook runs on Linux)"
    exit
    ;;
esac

mkdir -p build/chrome
touch build/chrome/old.zip
before="$(git status --porcelain)"
tool/ci/release_chrome.sh
[[ "$(git status --porcelain)" == "${before}" ]] || fail "release_chrome.sh changed the source tree"
zips=(build/chrome/*)
[[ "${#zips[@]}" -eq 1 && "${zips[0]}" == *.zip ]] || fail "Not exactly one zip: ${zips[*]}"
unzip -tq "${zips[0]}"
unzip -p "${zips[0]}" manifest.json | jq -e '.version == "9.8.7.654" and .manifest_version == 3' > /dev/null ||
  fail "Wrong manifest in ${zips[0]}"
# Same content as package_extension.sh's own package, manifest version aside.
diff <(unzip -Z1 "${zips[0]}" | LC_ALL=C sort) \
  <(unzip -Z1 desktop/browser_extension/dist/keyvault-browser-extension.zip | LC_ALL=C sort) ||
  fail "The zip does not have the files of package_extension.sh"
! BUILD=65536 tool/ci/release_chrome.sh > /dev/null 2>&1 || fail "Build 65536 was accepted"
echo "release hooks ok"
