#!/usr/bin/env bash
# Run from web/. Lists a Playwright lane's tests, then runs it, writing
# inventory-<lane>.json and results-<lane>.json under $BROWSER_REPORT_DIR so
# quality_browser.py can prove each test ran exactly once across shards.
#   quality-browser-lane.sh <lane> <npm-script>
set -euo pipefail

lane="${1:?lane name required}"
npm_script="${2:?npm script required}"
report_dir="${BROWSER_REPORT_DIR:?BROWSER_REPORT_DIR required}"

mkdir -p "$report_dir"
rm -f "$report_dir/inventory-$lane.json" "$report_dir/results-$lane.json"

# Listing loads each spec file but starts no servers or browsers.
PLAYWRIGHT_JSON_OUTPUT_NAME="$report_dir/inventory-$lane.json" \
  npm run "$npm_script" --silent -- --list --reporter=json >/dev/null

E2E_JSON_REPORT="$report_dir/results-$lane.json" npm run "$npm_script"
