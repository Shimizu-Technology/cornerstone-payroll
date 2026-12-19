#!/bin/sh
set -eu

# Verify that the pinned Playwright container image matches web/package-lock.json.
# Written in strict POSIX sh so it fails closed even if invoked under dash/sh.

expected_version="${1:-${PLAYWRIGHT_IMAGE_VERSION:-}}"
lockfile="${2:-package-lock.json}"

if [ -z "$expected_version" ]; then
  echo "::error::PLAYWRIGHT_IMAGE_VERSION is empty; cannot verify Playwright container version." >&2
  exit 1
fi

if [ ! -f "$lockfile" ]; then
  echo "::error::Lockfile not found at '$lockfile'; cannot verify Playwright container version." >&2
  exit 1
fi

lockfile_version="$(node -e "const fs = require('node:fs'); const lock = JSON.parse(fs.readFileSync(process.argv[1], 'utf8')); const v = lock.packages && lock.packages['node_modules/@playwright/test'] && lock.packages['node_modules/@playwright/test'].version; if (!v) { console.error('Could not resolve @playwright/test version'); process.exit(1); } console.log(v);" "$lockfile")"

if [ "$lockfile_version" != "$expected_version" ]; then
  echo "::error::Playwright version drift: web/package-lock.json has @playwright/test@$lockfile_version, but the Playwright E2E image is pinned to v$expected_version. Update PLAYWRIGHT_IMAGE and PLAYWRIGHT_IMAGE_VERSION in .github/workflows/quality.yml." >&2
  exit 1
fi

echo "Playwright container version verified: v$lockfile_version"
