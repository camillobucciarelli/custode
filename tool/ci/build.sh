#!/usr/bin/env bash
# The native build of officina's Gate PR for one platform, without secrets or
# signing. When this file exists the gate runs it instead of its own commands:
# keep the ones below in line with those, plus what only Custode checks.
# Usage: build.sh android|ios|macos|windows|linux
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

case "${1:?usage: build.sh android|ios|macos|windows|linux}" in
  # Debug: today's release build wants the upload key.
  android) flutter build apk --debug ;;
  ios) flutter build ios --release --no-codesign ;;
  macos)
    # `flutter build macos` has no --no-codesign: Flutter hands FLUTTER_XCODE_*
    # variables to xcodebuild.
    export FLUTTER_XCODE_CODE_SIGNING_ALLOWED=NO
    flutter build macos --release
    # The Mac App Store app is a target of its own: a Swift file or a build
    # phase added to Runner only must fail here, not at release time.
    flutter build macos --release --flavor store
    products=build/macos/Build/Products
    # Both must hold the same files, the AutoFill extension included.
    diff <(cd "${products}/Release/Custode.app" && find . | LC_ALL=C sort) \
      <(cd "${products}/Release-store/Custode.app" && find . | LC_ALL=C sort) ||
      { echo "::error::The store app and the site app have different files"; exit 1; }
    test -d "${products}/Release-store/Custode.app/Contents/PlugIns/CredentialProviderExtension.appex"
    ;;
  windows)
    flutter build windows --release
    # The runner has the Visual C++ runtime installed, a PC may not. officina's
    # release reads every import of the .exe and .dll files.
    for dll in msvcp140.dll vcruntime140.dll vcruntime140_1.dll; do
      test -e "build/windows/x64/runner/Release/${dll}" ||
        { echo "::error::${dll} is not next to the exe"; exit 1; }
    done
    ;;
  linux) flutter build linux --release ;;
  *)
    echo "Unknown platform: $1" >&2
    exit 2
    ;;
esac
