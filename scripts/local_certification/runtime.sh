#!/usr/bin/env bash
# Source from the certification drill; only changes the caller's subshell environment.
certification_use_ruby() {
  local application_dir="$1" explicit_bin_dir="$2" expected_version runtime_root actual_version
  expected_version="$(<"${application_dir}/.ruby-version")"
  if [[ -n "${explicit_bin_dir}" ]]; then
    [[ -x "${explicit_bin_dir}/ruby" && -x "${explicit_bin_dir}/bundle" ]] || {
      echo "The supplied certification Ruby directory must contain ruby and bundle." >&2
      return 1
    }
    export PATH="${explicit_bin_dir}:$PATH"
    unset RBENV_VERSION
  else
    runtime_root="$(rbenv root 2>/dev/null)" || {
      echo "Use rbenv or supply AIRE_RUBY_BIN_DIR and PAYROLL_RUBY_BIN_DIR." >&2
      return 1
    }
    export PATH="${runtime_root}/shims:$PATH"
    export RBENV_VERSION="${expected_version}"
  fi
  actual_version="$(ruby -e 'print RUBY_VERSION')" || return 1
  [[ "${actual_version}" == "${expected_version}" ]] || {
    echo "Certification requires Ruby ${expected_version}; selected ${actual_version}." >&2
    return 1
  }
  export BUNDLE_GEMFILE="${application_dir}/Gemfile"
}

# Call only inside each Rails subshell, after selecting its pinned Ruby. Utility
# Ruby commands in the parent shell keep the real clock and cannot load the shim.
certification_use_clock() {
  export RAILS_ENV=test E2E_TEST_MODE=true TEST_DATABASE_URL="$1"
  export CERTIFICATION_CLOCK_FILE CERTIFICATION_POLICY_FIXTURE_PATH
  # Resolve locked gems before the shim requires URI (also a Ruby default gem).
  export RUBYOPT="-rbundler/setup ${RUBYOPT:+$RUBYOPT }-r${ROOT_DIR}/scripts/local_certification/clock.rb"
}

# Record a server this run started with the caller's dev-lifecycle session.
# Without a session (CI) there is nothing to record. With one, a refused claim
# is an error: the caller stops the run, and its exit trap stops the servers.
certification_claim_server() {
  local pid="$1" reason="$2"
  [[ -n "${DEV_LIFECYCLE_SESSION_ID:-}" ]] || return 0
  dev-lifecycle claim process "$pid" --session "$DEV_LIFECYCLE_SESSION_ID" --reason "$reason"
}

# Claim each started server the moment its own PID listens on its port: after
# the launcher has exec'd (its command line no longer carries the database URL,
# which dev-lifecycle's protected postgres pattern refuses) and before the app
# answers health checks. Polls every server together, so one slow boot never
# leaves another unclaimed. Arguments: repeated "PID PORT REASON" triples.
# Without a session (CI) there is nothing to record.
certification_claim_listening_servers() {
  [[ -n "${DEV_LIFECYCLE_SESSION_ID:-}" ]] || return 0
  local pending=("$@") still index pid port reason attempt
  for ((attempt = 0; attempt < ${CERTIFICATION_LISTEN_ATTEMPTS:-480}; attempt++)); do
    still=()
    for ((index = 0; index < ${#pending[@]}; index += 3)); do
      pid="${pending[index]}" port="${pending[index + 1]}" reason="${pending[index + 2]}"
      if lsof -nP -a -p "$pid" -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then
        certification_claim_server "$pid" "$reason" || {
          echo "dev-lifecycle refused to record PID $pid on port $port ($reason)" >&2
          return 1
        }
      elif ! kill -0 "$pid" 2>/dev/null; then
        echo "PID $pid exited before listening on port $port ($reason)" >&2
        return 1
      else
        still+=("$pid" "$port" "$reason")
      fi
    done
    (( ${#still[@]} )) || return 0
    pending=("${still[@]}")
    sleep 0.25
  done
  echo "PID ${pending[0]} did not listen on port ${pending[1]} in time (${pending[2]})" >&2
  return 1
}

# A process's start time and command line, as ps (and dev-lifecycle) report them.
certification_process_started() { ps -o lstart= -p "$1" 2>/dev/null; }
certification_process_command() { ps -o command= -p "$1" 2>/dev/null; }

# Stop a server only while PID is still the process this run started: the same
# start time (exec keeps it) and, once recorded, the same final command line.
# A reused PID is left alone. Claimed servers are then released in the session.
certification_stop_server() {
  local pid="$1" started="$2" command="${3:-}"
  [[ -n "$pid" && -n "$started" ]] || return 0
  if [[ "$(certification_process_started "$pid")" != "$started" ]] ||
     [[ -n "$command" && "$(certification_process_command "$pid")" != "$command" ]]; then
    kill -0 "$pid" 2>/dev/null && echo "PID $pid is no longer the server this run started; leaving it alone." >&2
    return 0
  fi
  kill "$pid" 2>/dev/null || return 0
  wait "$pid" 2>/dev/null || true
  if [[ -n "${DEV_LIFECYCLE_SESSION_ID:-}" ]]; then
    dev-lifecycle release process "$pid" --session "$DEV_LIFECYCLE_SESSION_ID" >/dev/null 2>&1 || true
  fi
}
