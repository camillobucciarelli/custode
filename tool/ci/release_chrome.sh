#!/usr/bin/env bash
# Hook of officina's release pipeline (chrome.yml): leaves the extension in
# build/chrome/ as the only zip there, with the manifest version X.Y.Z.N.
# The source tree is not touched.
# Usage: VERSION=X.Y.Z BUILD=N release_chrome.sh
set -euo pipefail
: "${VERSION:?}" "${BUILD:?}"
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

# Chrome refuses a version part above 65535.
[[ "${BUILD}" =~ ^[0-9]{1,5}$ ]] && (( 10#${BUILD} <= 65535 )) || {
  echo "::error::Build ${BUILD} is not a Chrome extension version part (0-65535)." >&2
  exit 1
}

./desktop/browser_extension/package_extension.sh
rm -rf build/chrome
mkdir -p build/chrome
zip="${PWD}/build/chrome/custode-${VERSION}.${BUILD}.zip"
cp desktop/browser_extension/dist/keyvault-browser-extension.zip "${zip}"

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
jq --arg version "${VERSION}.${BUILD}" '.version = $version' \
  desktop/browser_extension/manifest.json > "${tmp}/manifest.json"
# Replaces the manifest already in the zip.
(cd "${tmp}" && zip -X "${zip}" manifest.json)
