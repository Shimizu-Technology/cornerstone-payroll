#!/usr/bin/env bash
# Refresh apt package indexes on a GitHub-hosted Ubuntu runner, then install any packages named as
# arguments: apt-refresh.sh [package...]
#
# Some runners intermittently fail to resolve Ubuntu's archive hosts. apt-get update only warns when
# that happens, and the next install then fails with "Unable to locate package". This retries until
# every index downloads and switches to public DNS resolvers if the runner's resolver keeps failing.
#
# A mirror can also accept a request and then send nothing, which apt's own timeout doesn't always
# end: one refresh sat silent for 17 minutes, until its job was cancelled. So each download has a
# time limit, and a failed or stalled one moves the mirror it started with to the end of the list.
set -uo pipefail

APT_DIR="${APT_DIR:-/etc/apt}"
REFRESH_LIMIT="${APT_REFRESH_LIMIT:-90}"
DOWNLOAD_LIMIT="${APT_DOWNLOAD_LIMIT:-180}"
RETRY_DELAY="${APT_RETRY_DELAY:-10}"

echo 'Acquire::Retries "5";' | sudo tee "$APT_DIR"/apt.conf.d/80-retries >/dev/null

# The runner image ships Microsoft's package repository, which CI never installs from. When that
# repository returns 403, every refresh fails (here and inside `playwright install --with-deps`), so
# turn it off for this job.
disable_microsoft_repo() {
  local file
  for file in "$APT_DIR"/sources.list.d/*; do
    [ -f "$file" ] || continue
    if grep -q 'packages\.microsoft\.com' "$file"; then
      sudo mv "$file" "$file.disabled"
      echo "Disabled $(basename "$file") for this job."
    fi
  done
}
disable_microsoft_repo

# Hosted runners read their Ubuntu mirrors from a mirror list that names the
# runner's EC2 regional mirror. When that mirror stalls, each package waits out
# a long timeout before apt moves on, and the install outlasts the job. List
# other mirrors ahead of the runner's own and give up on a stalled one sooner.
# The rewrite keeps each mirror once, so running this script twice in a job
# leaves the same list. Only amd64 runners use these archive mirrors.
prefer_responsive_mirrors() {
  local list="$APT_DIR/apt-mirrors.txt" tmp
  [ -f "$list" ] || return 0
  [ "$(dpkg --print-architecture)" = "amd64" ] || return 0
  tmp=$(mktemp)
  # Fields are tab-separated: the mirror URI, then its metadata.
  if awk -F'\t' '
    BEGIN {
      first = "http://azure.archive.ubuntu.com/ubuntu/"
      second = "http://archive.ubuntu.com/ubuntu/"
      print first "\tpriority:1"; seen[first] = 1
      print second "\tpriority:2"; seen[second] = 1
    }
    /^[ \t]*(#|$)/ { next }
    {
      uri = $1
      if (uri in seen) next
      seen[uri] = 1
      meta = ""
      for (i = 2; i <= NF; i++) {
        gsub(/priority:[0-9]+/, "", $i)
        gsub(/^ +| +$/, "", $i)
        if ($i != "") meta = (meta == "" ? $i : meta " " $i)
      }
      print uri "\t" (meta == "" ? "priority:3" : meta " priority:3")
    }
  ' "$list" > "$tmp"; then
    sudo install -m 0644 -o root -g root "$tmp" "$list"
  fi
  rm -f "$tmp"
  echo 'Acquire::http::Timeout "15";' | sudo tee "$APT_DIR"/apt.conf.d/81-timeout >/dev/null
  echo "Mirror list:"
  cat "$list"
}
prefer_responsive_mirrors

# Move the first mirror to the end, and number the list again in its new order.
demote_first_mirror() {
  local list="$APT_DIR/apt-mirrors.txt" tmp
  [ -f "$list" ] || return 0
  tmp=$(mktemp)
  if awk -F'\t' '
    /^[ \t]*(#|$)/ { next }
    { uri[++n] = $1; $1 = ""; gsub(/priority:[0-9]+/, ""); gsub(/^[ \t]+|[ \t]+$/, ""); meta[n] = $0 }
    END {
      for (i = 1; i <= n; i++) {
        j = i % n + 1
        print uri[j] "\t" (meta[j] == "" ? "" : meta[j] " ") "priority:" i
      }
    }
  ' "$list" > "$tmp"; then
    sudo install -m 0644 "$tmp" "$list"
    echo "Trying another mirror first:"
    cat "$list"
  fi
  rm -f "$tmp"
}

use_public_dns() {
  echo "::warning::Package index refresh keeps failing; switching this runner to public DNS resolvers."
  sudo mkdir -p /etc/systemd/resolved.conf.d
  printf '[Resolve]\nDNS=1.1.1.1 8.8.8.8\nFallbackDNS=9.9.9.9\nDomains=~.\n' |
    sudo tee /etc/systemd/resolved.conf.d/90-ci-public-dns.conf >/dev/null
  sudo systemctl restart systemd-resolved
}

refresh() { sudo timeout --kill-after=10 "$REFRESH_LIMIT" apt-get update --error-on=any; }

# Only the download is time-limited: stopping dpkg halfway would leave packages half installed.
download() { sudo timeout --kill-after=10 "$DOWNLOAD_LIMIT" apt-get install -y --no-install-recommends --download-only "$@"; }

for attempt in 1 2 3 4 5 6; do
  if refresh && { [ "$#" -eq 0 ] || download "$@"; }; then
    [ "$#" -eq 0 ] && exit 0
    sudo apt-get install -y --no-install-recommends "$@"
    exit
  fi
  echo "::warning::Package download attempt $attempt failed or stalled."
  demote_first_mirror
  [ "$attempt" -eq 2 ] && use_public_dns
  sleep $((attempt * RETRY_DELAY))
done

echo "::error::Packages could not be downloaded after 6 attempts."
exit 1
