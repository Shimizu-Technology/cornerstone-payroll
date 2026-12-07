#!/usr/bin/env bash
# Downloads this run's artifacts matching a pattern, with a hard time limit and retries.
#
# actions/download-artifact can finish downloading and then never exit (an open socket
# keeps Node alive), which cancelled a required aggregator in merge-group run 46910169538.
# `gh` is a single Go binary, and `timeout` bounds every attempt.
#
# A rerun keeps the same run id, so the run holds one artifact per name for every attempt that
# uploaded it. `gh run download` fetches all of them into one directory, where a stale failed
# shard JSON from attempt 1 overwrote the passing one from attempt 3 (run 47717982854, #1037).
# This lists the run's artifacts, keeps only the newest (latest created_at, then highest id)
# per name, and downloads
# those. That is the current attempt for every job that reran. A job that did not rerun
# ("Re-run failed jobs") keeps its earlier, still-valid artifact, so a name is never lost.
#
# Usage: download-run-artifacts.sh <pattern> <dest> [--merge]
#   Reads another run's artifacts when ARTIFACT_RUN_ID is set (a workflow_run follow-up).
#   --merge copies every artifact's files straight into <dest> (like merge-multiple: true);
#   otherwise each artifact lands in <dest>/<artifact-name>/.
set -euo pipefail

pattern="$1"
dest="$2"
merge="${3:-}"
attempts="${ARTIFACT_DOWNLOAD_ATTEMPTS:-3}"
run_id="${ARTIFACT_RUN_ID:-$GITHUB_RUN_ID}"
if [[ ! "$run_id" =~ ^[0-9]+$ ]]; then
  echo "::error::Run id '$run_id' is not a number." >&2
  exit 2
fi
limit="${ARTIFACT_DOWNLOAD_TIMEOUT:-60}"
retry_delay="${ARTIFACT_DOWNLOAD_RETRY_DELAY:-5}"
staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT

# Prints "<id> <name>" for the newest unexpired artifact of every name matching the glob.
select_latest() {
  python3 -I - "$pattern" "$1" <<'PY'
import fnmatch
import json
import sys

pattern, path = sys.argv[1:3]
text = open(path).read()
decoder = json.JSONDecoder()
# name -> (created_at, id). GitHub doesn't hand out artifact ids in creation order: a
# rerun's artifact can get a lower id than the attempt it replaces. created_at decides;
# the id only breaks a tie (or orders artifacts that have no created_at).
latest = {}
position = 0
# `gh api --paginate` prints one JSON document per page, back to back.
while position < len(text):
    if text[position].isspace():
        position += 1
        continue
    page, position = decoder.raw_decode(text, position)
    for artifact in page['artifacts']:
        name = artifact['name']
        if artifact.get('expired') or not fnmatch.fnmatchcase(name, pattern):
            continue
        key = (artifact.get('created_at') or '', artifact['id'])
        if name not in latest or key > latest[name]:
            latest[name] = key
for name, (_, artifact_id) in sorted(latest.items()):
    print(artifact_id, name)
PY
}

# Every gh call shares one deadline per attempt, so many artifacts cannot stretch the limit.
fetch_artifacts() {
  local deadline=$((SECONDS + limit))
  time_left() {
    local left=$((deadline - SECONDS))
    ((left > 0)) || left=1
    echo "$left"
  }

  timeout --kill-after=5 "$(time_left)" \
    gh api --paginate "repos/$GITHUB_REPOSITORY/actions/runs/$run_id/artifacts?per_page=100" > "$staging/list.json" || return 1
  select_latest "$staging/list.json" > "$staging/selected.txt" || return 1
  if [[ ! -s "$staging/selected.txt" ]]; then
    echo "No unexpired artifact matches '$pattern' on run $run_id." >&2
    return 1
  fi

  local id name
  while read -r id name; do
    timeout --kill-after=5 "$(time_left)" \
      gh api "repos/$GITHUB_REPOSITORY/actions/artifacts/$id/zip" > "$staging/$id.zip" || return 1
    mkdir -p "$staging/out/$name"
    python3 -I -m zipfile -e "$staging/$id.zip" "$staging/out/$name" || return 1
  done < "$staging/selected.txt"
}

for ((attempt = 1; attempt <= attempts; attempt++)); do
  rm -rf "${staging:?}"/*
  if fetch_artifacts; then
    mkdir -p "$dest"
    if [[ "$merge" == "--merge" ]]; then
      for artifact in "$staging"/out/*/; do
        cp -R "$artifact". "$dest"/
      done
    else
      cp -R "$staging"/out/. "$dest"/
    fi
    echo "Downloaded artifacts matching '$pattern' on attempt $attempt: $(tr '\n' ',' < "$staging/selected.txt" | sed 's/,$//')."
    exit 0
  fi
  echo "::warning::Artifact download for '$pattern' failed or timed out (attempt $attempt of $attempts)."
  if ((attempt < attempts)); then sleep $((attempt * retry_delay)); fi
done

echo "::error::Could not download artifacts matching '$pattern' after $attempts attempts."
exit 1
