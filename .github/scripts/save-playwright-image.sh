#!/usr/bin/env bash
# Save the pulled Playwright image as a compressed archive for the Actions cache.
#   save-playwright-image.sh <image> <cache-dir>
# Writes <cache-dir>/image.tar.zst (zstd), or image.tar.gz when zstd is missing, and
# verifies the archive is non-empty and intact. pull-playwright-image.sh loads it.
set -euo pipefail

image="${1:?image required}"
dir="${2:?cache directory required}"

mkdir -p "$dir"
rm -f "$dir"/image.tar.zst "$dir"/image.tar.gz

if command -v zstd >/dev/null 2>&1; then
  archive="$dir/image.tar.zst"
  docker save "$image" | zstd -T0 -3 -q -o "$archive"
  check=(zstd -tq "$archive")
else
  echo "::warning::zstd not found; saving a gzip archive."
  archive="$dir/image.tar.gz"
  docker save "$image" | gzip -1 > "$archive"
  check=(gzip -t "$archive")
fi

if [[ ! -s "$archive" ]] || ! "${check[@]}"; then
  rm -f "$archive"
  echo "::error::Saved archive for $image is empty or corrupt." >&2
  exit 1
fi
echo "Saved $image to $archive ($(wc -c < "$archive") bytes)."
