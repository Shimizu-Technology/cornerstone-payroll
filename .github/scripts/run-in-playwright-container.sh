#!/usr/bin/env bash
# Run a command inside the pinned Playwright image, from the current directory.
#   PLAYWRIGHT_IMAGE=<image> run-in-playwright-container.sh [--env NAME]... -- <command> [args...]
# Run from web/ after actions/setup-node and `npm ci`. The checkout is mounted at the
# same path, and so is the host Node (the version from .node-version), so
# node_modules and the Node version match what the job installed. The container
# runs as the runner's own uid/gid, so test-results/ and playwright-report/ stay
# owned by the runner: artifact upload and workspace cleanup never meet root-owned
# files. Each --env NAME forwards that variable from this shell, including an empty value.
set -euo pipefail

image="${PLAYWRIGHT_IMAGE:?PLAYWRIGHT_IMAGE required}"
forward=(CI GITHUB_ACTIONS)
while [[ $# -gt 0 ]]; do
  case "$1" in
    --env) forward+=("${2:?--env needs a variable name}"); shift 2 ;;
    --) shift; break ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[[ $# -gt 0 ]] || { echo "command required after --" >&2; exit 2; }

workdir="$PWD"
workspace="${GITHUB_WORKSPACE:-$(git rev-parse --show-toplevel)}"
node_root="$(dirname "$(dirname "$(readlink -f "$(command -v node)")")")"
case "$node_root" in
  / | /usr | /usr/local | /opt | /bin)
    echo "::error::Refusing to mount system Node root '$node_root'; run actions/setup-node first." >&2
    exit 1
    ;;
esac

name="playwright-${GITHUB_RUN_ID:-local}-$$-${RANDOM}"
env_args=(-e HOME=/tmp/playwright-home -e "PW_NODE_ROOT=$node_root")
for var in "${forward[@]}"; do
  if [[ -n "${!var+set}" ]]; then
    env_args+=(-e "$var=${!var}")
  fi
done

cleanup() { docker rm -f "$name" >/dev/null 2>&1 || true; }
trap cleanup EXIT
trap 'cleanup; exit 143' TERM INT

# Backgrounded so a runner timeout or cancel reaches the trap and removes the container.
docker run --rm --init --ipc=host --name "$name" \
  --user "$(id -u):$(id -g)" \
  --tmpfs /tmp/playwright-home:rw,exec,mode=1777 \
  -v "$workspace:$workspace" -v "$node_root:$node_root:ro" -w "$workdir" \
  "${env_args[@]}" "$image" \
  bash -c 'export PATH="$PW_NODE_ROOT/bin:$PATH"; exec "$@"' playwright-run "$@" &
wait "$!"
