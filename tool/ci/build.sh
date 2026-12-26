#!/usr/bin/env bash
# The native build of officina's Gate PR for one platform, without secrets or
# signing. When this file exists the gate runs it instead of its own commands:
# keep the ones below in line with those, plus what only Custode checks.
# Usage: build.sh android|ios|macos|windows|linux
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

case "${1:?usage: build.sh android|ios|macos|windows|linux}" in
  # The two release builds of officina's android.yml. It signs them elsewhere.
  android)
    flutter build apk --release --flavor site
    flutter build appbundle --release --flavor store
    ;;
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
    # Same files, the AutoFill extension included, but for Sparkle.
    diff <(cd "${products}/Release/Custode.app" && find . ! -path '*Sparkle.framework*' | LC_ALL=C sort) \
      <(cd "${products}/Release-store/Custode.app" && find . | LC_ALL=C sort) ||
      { echo "::error::The store app and the site app have different files"; exit 1; }
    test -d "${products}/Release/Custode.app/Contents/Frameworks/Sparkle.framework"
    test -d "${products}/Release-store/Custode.app/Contents/PlugIns/CredentialProviderExtension.appex"
    # Info.plist and entitlements exist twice: equal but for what Sparkle needs.
    json() { plutil -convert json -o - "macos/Runner/$1" | jq -S "$2"; }
    diff <(json Info.plist 'with_entries(select(.key | startswith("SU") | not))') <(json Store-Info.plist .)
    diff <(json Release.entitlements 'del(."com.apple.security.temporary-exception.mach-lookup.global-name")') \
      <(json Store.entitlements .)
    # Last, so that everything above is checked even without the key: an app
    # released with a wrong one could never be updated.
    key="$(json Info.plist .SUPublicEDKey | tr -d '"')"
    [[ "$(printf %s "${key}" | base64 -d 2> /dev/null | wc -c)" -eq 32 ]] || {
      echo "::error::SUPublicEDKey in macos/Runner/Info.plist is not a Sparkle public key: see AGENTS.md, Sparkle key"
      exit 1
    }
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
