#!/usr/bin/env bash
# Hook of officina's release pipeline (site.yml): leaves in build/site the whole
# website, keys of the bucket as paths. The pipeline replaces __VERSION__,
# __SHORT_VERSION__ and __BUILD__. Today's release.yml does not use it.
# Checked by tool/release/download_check.sh --release.
# Usage: site.sh
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

rm -rf build/site
python3 site/build.py build/site --release
# Every app up to 1.1.0 reads this file for its update check: it must stay, and
# with a strict X.Y.Z. Later ones read <platform>/<channel>/version.json.
printf '{"version":"__SHORT_VERSION__","build":__BUILD__}\n' > build/site/latest.json
