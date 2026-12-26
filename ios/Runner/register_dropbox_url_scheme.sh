#!/bin/sh
# Adds db-<DROPBOX_APP_KEY>, the Dropbox sign-in callback (issue #296), to the
# URL schemes of the built app. The key comes from the dart-defines, which
# Flutter passes as comma-separated base64. Without it no scheme is added.
# Never print the defines: the same list holds the Google credentials.
set -eu

plist="$TARGET_BUILD_DIR/$INFOPLIST_PATH"
buddy=/usr/libexec/PlistBuddy
name=dropbox-sign-in

key=
for define in $(printf %s "${DART_DEFINES:-}" | tr , ' '); do
  value=$(printf %s "$define" | base64 --decode 2>/dev/null) || continue
  case $value in DROPBOX_APP_KEY=*) key=${value#DROPBOX_APP_KEY=} ;; esac
done
# Same rule as android/app/build.gradle.kts.
case $key in *[!A-Za-z0-9-]* | your-dropbox-app-key)
  echo "error: DROPBOX_APP_KEY is not valid (letters, digits and - only, not the example)" >&2
  exit 1
  ;;
esac

# An incremental build keeps the plist of the previous one, maybe with another key.
if [ "$("$buddy" -c 'Print :CFBundleURLTypes:0:CFBundleURLName' "$plist" 2>/dev/null)" = "$name" ]; then
  "$buddy" -c 'Delete :CFBundleURLTypes:0' "$plist"
fi

[ -n "$key" ] || exit 0
"$buddy" \
  -c 'Add :CFBundleURLTypes:0 dict' \
  -c "Add :CFBundleURLTypes:0:CFBundleURLName string $name" \
  -c 'Add :CFBundleURLTypes:0:CFBundleTypeRole string Editor' \
  -c 'Add :CFBundleURLTypes:0:CFBundleURLSchemes array' \
  -c "Add :CFBundleURLTypes:0:CFBundleURLSchemes:0 string db-$key" \
  "$plist"
