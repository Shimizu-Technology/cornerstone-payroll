#!/usr/bin/env bash
# Pull the pinned Playwright image with a bounded, retried `docker pull`.
#   pull-playwright-image.sh <image>
# GitHub's `container:` job option pulls with no retry and no timeout, so one stalled
# layer burned the whole job (#1314). Each attempt here is killed after
# PULL_ATTEMPT_TIMEOUT_SECONDS; docker keeps the layers it already finished, so the
# next attempt resumes. An image already on the runner (self-hosted) is not pulled.
# Killing the docker client does not stop dockerd's download, so a retry re-attaches to
# the same wedged layer. On a GitHub-hosted runner (its own VM, daemon not shared) a timed
# out attempt therefore restarts dockerd before the next one. Never on any other runner:
# a self-hosted daemon may be serving sibling jobs.
# On GitHub-hosted runners the quality workflow's prepare-playwright-image job pulls once
# and saves the image to the Actions cache (save-playwright-image.sh), so the E2E shards
# restore it into PLAYWRIGHT_IMAGE_CACHE_DIR instead of all pulling from mcr.microsoft.com
# at once. A missing or unloadable archive falls back to the pull below.
set -euo pipefail

image="${1:?image required}"
attempts="${PULL_ATTEMPTS:-3}"
attempt_timeout="${PULL_ATTEMPT_TIMEOUT_SECONDS:-90}"
backoff="${PULL_BACKOFF_SECONDS:-5}"
daemon_wait_seconds="${DOCKER_READY_WAIT_SECONDS:-15}"
cache_dir="${PLAYWRIGHT_IMAGE_CACHE_DIR:-}"

# Load the image from the restored cache archive. The archive is deleted either way to
# give the runner its disk back; any failure (corrupt archive, load error, image still
# missing afterwards) returns non-zero so the caller falls back to pulling.
load_cached_image() {
  [[ -n "$cache_dir" ]] || return 1
  local archive decompress
  for archive in "$cache_dir/image.tar.zst" "$cache_dir/image.tar.gz"; do
    [[ -s "$archive" ]] || continue
    case "$archive" in
      *.zst) decompress=(zstd -dc) ;;
      *) decompress=(gzip -dc) ;;
    esac
    echo "Loading $image from the Actions cache archive ${archive##*/}"
    if "${decompress[@]}" "$archive" | docker load && docker image inspect "$image" >/dev/null 2>&1; then
      rm -f "$archive"
      echo "Loaded $image from cache; no pull from mcr.microsoft.com needed."
      return 0
    fi
    rm -f "$archive"
    echo "::warning::Could not load $image from the cache archive; falling back to docker pull."
  done
  return 1
}

# Reset dockerd's wedged download, then wait for it to answer again.
restart_docker_daemon() {
  echo "Restarting the Docker daemon to drop the stalled download."
  if ! sudo -n systemctl restart docker; then
    echo "::warning::Docker daemon restart failed; retrying the pull anyway."
    return 0
  fi
  local waited
  for ((waited = 0; waited < daemon_wait_seconds; waited++)); do
    if docker info >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  echo "::warning::Docker daemon not ready after ${daemon_wait_seconds}s; retrying the pull anyway."
}

# Positive integers; the backoff and daemon wait may be 0 but never negative, non-numeric
# or zero-padded (08 is not a valid arithmetic operand).
for setting in attempts attempt_timeout; do
  [[ "${!setting}" =~ ^[1-9][0-9]*$ ]] || { echo "::error::$setting must be a positive integer, got '${!setting}'." >&2; exit 2; }
done
for setting in backoff daemon_wait_seconds; do
  [[ "${!setting}" =~ ^(0|[1-9][0-9]*)$ ]] || { echo "::error::$setting must be a non-negative integer without leading zeros, got '${!setting}'." >&2; exit 2; }
done

if docker image inspect "$image" >/dev/null 2>&1; then
  echo "Playwright image already present on this runner: $image"
  exit 0
fi

if load_cached_image; then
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
    if ((attempt < attempts)) && [[ "${RUNNER_ENVIRONMENT:-}" == "github-hosted" ]]; then
      restart_docker_daemon
    fi
  else
    echo "::warning::docker pull exited $status (attempt $attempt/$attempts)."
  fi
  if ((attempt < attempts)); then
    sleep "$((backoff * attempt))"
  fi
done

echo "::error::Could not pull $image after $attempts attempts."
exit 1
