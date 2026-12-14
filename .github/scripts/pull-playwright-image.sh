#!/usr/bin/env bash
# Pull the pinned Playwright image with a bounded, retried `docker pull`.
#   pull-playwright-image.sh <image>
# GitHub's `container:` job option pulls with no retry and no timeout, so one stalled
# layer burned the whole job (#1314). Each attempt here is killed after
# PULL_ATTEMPT_TIMEOUT_SECONDS; docker keeps the layers it already finished, so the
# next attempt resumes. An image already on the runner (self-hosted) is not pulled.
set -euo pipefail

image="${1:?image required}"
attempts="${PULL_ATTEMPTS:-3}"
attempt_timeout="${PULL_ATTEMPT_TIMEOUT_SECONDS:-120}"
backoff="${PULL_BACKOFF_SECONDS:-5}"

# Positive integers; the backoff may be 0 (tests) but never negative or non-numeric.
for setting in attempts attempt_timeout; do
  [[ "${!setting}" =~ ^[1-9][0-9]*$ ]] || { echo "::error::$setting must be a positive integer, got '${!setting}'." >&2; exit 2; }
done
[[ "$backoff" =~ ^[0-9]+$ ]] || { echo "::error::backoff must be a non-negative integer, got '$backoff'." >&2; exit 2; }

if docker image inspect "$image" >/dev/null 2>&1; then
  echo "Playwright image already present on this runner: $image"
  exit 0
fi

for ((attempt = 1; attempt <= attempts; attempt++)); do
  echo "Pulling $image (attempt $attempt/$attempts, ${attempt_timeout}s limit)"
  status=0
  timeout --kill-after=10s "${attempt_timeout}s" docker pull "$image" || status=$?
  if [[ "$status" -eq 0 ]]; then
    echo "Pulled $image"
    exit 0
  fi
  if [[ "$status" -eq 124 || "$status" -eq 137 ]]; then
    echo "::warning::docker pull stalled past ${attempt_timeout}s (attempt $attempt/$attempts)."
  else
    echo "::warning::docker pull exited $status (attempt $attempt/$attempts)."
  fi
  if ((attempt < attempts)); then
    sleep "$((backoff * attempt))"
  fi
done

echo "::error::Could not pull $image after $attempts attempts."
exit 1
