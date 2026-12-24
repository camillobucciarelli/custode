#!/usr/bin/env bash
# Hook of officina's release pipeline: adds the browser native host to what the
# app ships outside the stores. Contract: the officina README, "Contratto
# dell'app" of windows.yml, linux.yml and macos.yml.
#   windows, linux: <dir> is the app folder about to be archived.
#   macos: <dir> gets keyvault-chrome-support-macos.pkg/<package id>/, the
#     unsigned content of the Chrome Support installer. officina signs it,
#     builds the package and notarizes it. That name must not change: installed
#     apps download it (BrowserSetupService.macOSChromeSupportPackageUrl).
# tool/build_prod_packages.sh uses it for its Windows and Linux bundles too.
# Usage: release_extra.sh <windows|linux|macos> <dir, absolute>
set -euo pipefail
platform="${1:?usage: release_extra.sh <windows|linux|macos> <dir>}"
dir="${2:?usage: release_extra.sh <windows|linux|macos> <dir>}"
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

host="${dir}/desktop/native_host"
manifest=manifests/chrome/dev.camillobucciarelli.keyvault_native_host.json

case "${platform}" in
  macos)
    bash tool/package_native_host_macos.sh --payload \
      "${dir}/keyvault-chrome-support-macos.pkg/dev.camillobucciarelli.keyvault.native-host"
    exit
    ;;
  windows)
    mkdir -p "${host}/manifests/chrome"
    cp desktop/native_host/install_host_windows.ps1 "${host}/"
    ;;
  linux)
    mkdir -p "${host}/manifests/chrome"
    cp desktop/native_host/install_host_linux.sh desktop/native_host/keyvault_native_host.sh "${host}/"
    icons="${dir}/share/icons/hicolor/512x512/apps"
    mkdir -p "${icons}"
    cp linux/packaging/dev.camillobucciarelli.kdbxKeyVault.png "${icons}/"
    ;;
  *)
    echo "Unknown platform: ${platform}" >&2
    exit 2
    ;;
esac
cp "desktop/native_host/${manifest}" "${host}/${manifest}"
# On Windows the script adds .exe.
NATIVE_HOST_OUT_PATH="${host}/keyvault_native_host" ./tool/build_native_host.sh
