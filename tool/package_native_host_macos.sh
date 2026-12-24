#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
MANIFEST="${ROOT_DIR}/desktop/native_host/production/dev.camillobucciarelli.keyvault_native_host.json"
PAYLOAD_ROOT=""

usage() {
  cat <<'EOF'
Usage: bash tool/package_native_host_macos.sh --payload <dir>
       bash tool/package_native_host_macos.sh --smoke-host <path-to-keyvault_native_host>

--payload leaves in <dir> what the Custode Chrome Support pkg installs from /,
with ad hoc signed hosts (arm64 and x86_64). officina's release pipeline signs,
packages and notarizes it (tool/ci/release_extra.sh).

--smoke-host runs only the launch smoke check against an already staged host.

Optional environment:
  DART_BIN (default: the Dart of the Flutter pinned in .fvmrc)
EOF
}

fail() {
  printf 'Error: %s\n' "$1" >&2
  exit 1
}

# Launch the host the way Chrome does (argv[1] = extension origin, framed
# `hello` on stdin) once per shipped architecture and require a framed
# {"ok": true} reply. `hello` answers ok even when the app bridge is down, so
# no running app is needed. Guards against a host that starts but dies at
# launch (e.g. a lipo-merged Dart AOT exe: "... is not an AOT snapshot", 255).
smoke_host() {
  local host="$1" host_arch home_dir
  home_dir="$(mktemp -d "${TMPDIR:-/tmp}/keyvault-smoke.XXXXXX")"
  for host_arch in arm64 x86_64; do
    if [[ "${host_arch}" == "x86_64" ]] && ! arch -x86_64 /usr/bin/true 2>/dev/null; then
      printf 'Skipping x86_64 smoke check: Rosetta 2 is not available.\n'
      continue
    fi
    HOME="${home_dir}" python3 - "${host}" "${host_arch}" <<'PY' || { rm -rf "${home_dir}"; fail "Native host smoke check failed for ${host_arch}."; }
import json, struct, subprocess, sys
host, arch = sys.argv[1:]
msg = json.dumps({"version": 2, "type": "hello"}).encode()
p = subprocess.run(
    ["arch", "-" + arch, host, "chrome-extension://abcdefghijklmnopabcdefghijklmnop/"],
    input=struct.pack("<I", len(msg)) + msg, capture_output=True, timeout=30)
out = p.stdout
try:
    n = struct.unpack("<I", out[:4])[0]
    assert len(out) == 4 + n
    ok = json.loads(out[4:])["ok"] is True
except Exception:
    ok = False
print("%s: rc=%s ok=%s stderr=%r" % (arch, p.returncode, ok, p.stderr[:200]))
sys.exit(0 if ok else 1)
PY
  done
  rm -rf "${home_dir}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --payload)
      [[ $# -ge 2 ]] || fail "--payload requires a path."
      PAYLOAD_ROOT="$2"
      shift 2
      ;;
    --smoke-host)
      [[ $# -ge 2 ]] || fail "--smoke-host requires a path."
      smoke_host "$2"
      exit 0
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      fail "Unknown option: $1"
      ;;
  esac
done

[[ "$(uname -s)" == "Darwin" ]] || fail "macOS is required."
[[ -n "${PAYLOAD_ROOT}" ]] || fail "--payload is required."

for command_name in arch codesign curl ditto install lipo plutil shasum xattr; do
  command -v "${command_name}" >/dev/null 2>&1 || fail "${command_name} command not found."
done

[[ -f "${MANIFEST}" ]] || fail "Production manifest not found: ${MANIFEST}"
plutil -convert json -o /dev/null "${MANIFEST}" || fail "Production manifest is invalid JSON: ${MANIFEST}"

if [[ -n "${DART_BIN:-}" ]]; then
  command -v "${DART_BIN}" >/dev/null 2>&1 || fail "DART_BIN is not executable: ${DART_BIN}"
else
  # shellcheck source=tool/pinned_flutter.sh
  source "${SCRIPT_DIR}/pinned_flutter.sh"
  # The Dart next to the verified Flutter, not whichever `dart` PATH finds.
  DART_BIN="$(dirname -- "$(command -v flutter)")/dart"
  [[ -x "${DART_BIN}" ]] || fail "dart not found next to the pinned Flutter: ${DART_BIN}"
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/keyvault-native-host.XXXXXX")"
trap 'rm -rf "${WORK_DIR}"' EXIT
ARM64_HOST="${WORK_DIR}/keyvault_native_host-arm64"
X64_HOST="${WORK_DIR}/keyvault_native_host-x64"  # compile output; staged as -x86_64
X64_SDK_ARCHIVE="${WORK_DIR}/dartsdk-macos-x64-release.zip"
X64_SDK_CHECKSUM="${X64_SDK_ARCHIVE}.sha256sum"
X64_SDK_DIR="${WORK_DIR}/x64-sdk"
HOST_DIR="${PAYLOAD_ROOT}/Library/Application Support/KeyVault/NativeMessagingHosts"
# One manifest per Chromium-family browser: each reads its OWN system-level
# NativeMessagingHosts directory (Arc reads Chrome's, so it needs no entry
# of its own). Same content everywhere — only the directory differs.
MANIFEST_DIRS=(
  "${PAYLOAD_ROOT}/Library/Google/Chrome/NativeMessagingHosts"
  "${PAYLOAD_ROOT}/Library/Microsoft/Edge/NativeMessagingHosts"
  "${PAYLOAD_ROOT}/Library/Application Support/BraveSoftware/Brave-Browser/NativeMessagingHosts"
  "${PAYLOAD_ROOT}/Library/Application Support/Vivaldi/NativeMessagingHosts"
  "${PAYLOAD_ROOT}/Library/Application Support/Chromium/NativeMessagingHosts"
  "${PAYLOAD_ROOT}/Library/Application Support/com.operasoftware.Opera/NativeMessagingHosts"
)
HOST_PATH="${HOST_DIR}/keyvault_native_host"

[[ "$(uname -m)" == "arm64" ]] || fail "Package build requires an Apple Silicon runner."
arch -x86_64 /usr/bin/true || fail "Rosetta 2 is required to build the x64 native host."

printf 'Compiling arm64 native host...\n'
(cd "${ROOT_DIR}" && "${DART_BIN}" compile exe tool/native_host.dart -o "${ARM64_HOST}")

DART_VERSION="$("${DART_BIN}" --version 2>&1 | sed -E 's/^Dart SDK version: ([^ ]+).*/\1/')"
[[ "${DART_VERSION}" =~ ^[0-9]+([.][0-9]+){2}$ ]] || fail "Unable to determine Dart SDK version."
DART_ARCHIVE_BASE="https://storage.googleapis.com/dart-archive/channels/stable/release/${DART_VERSION}/sdk"

printf 'Downloading verified Dart %s x64 SDK...\n' "${DART_VERSION}"
curl --fail --location --silent --show-error \
  "${DART_ARCHIVE_BASE}/dartsdk-macos-x64-release.zip" \
  --output "${X64_SDK_ARCHIVE}"
curl --fail --location --silent --show-error \
  "${DART_ARCHIVE_BASE}/dartsdk-macos-x64-release.zip.sha256sum" \
  --output "${X64_SDK_CHECKSUM}"
(cd "${WORK_DIR}" && shasum -a 256 -c "$(basename -- "${X64_SDK_CHECKSUM}")")

mkdir -p "${X64_SDK_DIR}"
ditto -x -k "${X64_SDK_ARCHIVE}" "${X64_SDK_DIR}"
X64_DART="${X64_SDK_DIR}/dart-sdk/bin/dart"
[[ -x "${X64_DART}" ]] || fail "Downloaded x64 Dart SDK is incomplete."

printf 'Compiling x64 native host under Rosetta...\n'
(cd "${ROOT_DIR}" && arch -x86_64 "${X64_DART}" compile exe tool/native_host.dart -o "${X64_HOST}")

install -d -m 0755 "${HOST_DIR}" "${MANIFEST_DIRS[@]}"
# ponytail: no lipo. A Dart AOT exe locates its snapshot via a Mach-O LC_NOTE
# that a fat file loses (runtime then dies "is not an AOT snapshot", exit 255),
# so ship two thin binaries and a /bin/sh launcher at the manifest path.
ARM64_STAGED="${HOST_DIR}/keyvault_native_host-arm64"
X64_STAGED="${HOST_DIR}/keyvault_native_host-x86_64"
install -m 0755 "${ARM64_HOST}" "${ARM64_STAGED}"
install -m 0755 "${X64_HOST}" "${X64_STAGED}"
lipo "${ARM64_STAGED}" -verify_arch arm64
lipo "${X64_STAGED}" -verify_arch x86_64
printf '%s\n' '#!/bin/sh' 'exec "$(dirname "$0")/keyvault_native_host-$(uname -m)" "$@"' > "${HOST_PATH}"
chmod 0755 "${HOST_PATH}"
# Hardened runtime is required for notarization, but it kills Dart AOT
# binaries at launch (the runtime maps the embedded snapshot as executable
# memory) unless allow-unsigned-executable-memory is granted. See
# tool/native_host_macos.entitlements for the rationale.
#
# The entitlements also declare com.apple.security.application-groups
# (Team-ID-prefixed browser-store group only) so the signed host is a group
# *member* and Sequoia's App Data protection never prompts when it reads the
# store — Sequoia honors membership only for Team-ID-prefixed groups, which
# is why the store has its own group instead of the legacy shared one.
# Notarization accepts application-groups on Developer ID binaries (signed
# metadata, not a restricted entitlement — no provisioning profile involved).
# See tool/native_host_macos.entitlements for the full rationale.
HOST_ENTITLEMENTS="${SCRIPT_DIR}/native_host_macos.entitlements"
[[ -f "${HOST_ENTITLEMENTS}" ]] || fail "Host entitlements file not found: ${HOST_ENTITLEMENTS}"
plutil -lint "${HOST_ENTITLEMENTS}" || fail "Host entitlements file is invalid: ${HOST_ENTITLEMENTS}"
for signed_host in "${ARM64_STAGED}" "${X64_STAGED}"; do
  codesign --force --options runtime \
    --entitlements "${HOST_ENTITLEMENTS}" \
    --sign - "${signed_host}"
  codesign --verify --strict --verbose=2 "${signed_host}"
done
for manifest_dir in "${MANIFEST_DIRS[@]}"; do
  install -m 0644 "${MANIFEST}" "${manifest_dir}/$(basename -- "${MANIFEST}")"
done
# AGPL-3.0: ship the license alongside the separately distributed binary.
install -m 0644 "${ROOT_DIR}/LICENSE" "${HOST_DIR}/LICENSE"
install -m 0644 "${ROOT_DIR}/LICENSE-EXCEPTIONS.txt" "${HOST_DIR}/LICENSE-EXCEPTIONS.txt"
xattr -cr "${PAYLOAD_ROOT}"
smoke_host "${HOST_PATH}"

printf 'Payload ready: %s\n' "${PAYLOAD_ROOT}"
