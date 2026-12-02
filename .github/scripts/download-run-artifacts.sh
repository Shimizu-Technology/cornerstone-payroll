#!/usr/bin/env bash
# Downloads this run's artifacts matching a pattern, with a hard time limit and retries.
#
# actions/download-artifact can finish downloading and then never exit (an open socket
# keeps Node alive), which cancelled a required aggregator in merge-group run 46910169538.
# `gh run download` is a single Go binary, and `timeout` bounds every attempt.
#
# Usage: download-run-artifacts.sh <pattern> <dest> [--merge]
#   --merge copies every artifact's files straight into <dest> (like merge-multiple: true);
#   otherwise each artifact lands in <dest>/<artifact-name>/.
set -euo pipefail

pattern="$1"
dest="$2"
merge="${3:-}"
attempts="${ARTIFACT_DOWNLOAD_ATTEMPTS:-3}"
limit="${ARTIFACT_DOWNLOAD_TIMEOUT:-60}"
staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT

for ((attempt = 1; attempt <= attempts; attempt++)); do
  rm -rf "${staging:?}"/*
  if timeout --kill-after=5 "$limit" \
    gh run download "$GITHUB_RUN_ID" --repo "$GITHUB_REPOSITORY" --pattern "$pattern" --dir "$staging"; then
    mkdir -p "$dest"
    if [[ "$merge" == "--merge" ]]; then
      for artifact in "$staging"/*/; do
        cp -R "$artifact". "$dest"/
      done
    else
      cp -R "$staging"/. "$dest"/
    fi
    echo "Downloaded artifacts matching '$pattern' on attempt $attempt."
    exit 0
  fi
  echo "::warning::Artifact download for '$pattern' failed or timed out (attempt $attempt of $attempts)."
  if ((attempt < attempts)); then sleep $((attempt * 5)); fi
done

echo "::error::Could not download artifacts matching '$pattern' after $attempts attempts."
exit 1
