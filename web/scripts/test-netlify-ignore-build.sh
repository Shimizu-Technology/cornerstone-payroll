#!/usr/bin/env bash
set -euo pipefail

web_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
git -C "$fixture" init -q
git -C "$fixture" config user.name "Netlify ignore test"
git -C "$fixture" config user.email "netlify-ignore@example.invalid"
mkdir -p "$fixture"/{web/scripts,docs,api}
cp "$web_dir"/netlify.toml "$fixture"/web/
cp "$web_dir"/scripts/netlify-ignore-build.sh "$fixture"/web/scripts/
git -C "$fixture" add .
git -C "$fixture" commit -qm baseline
baseline="$(git -C "$fixture" rev-parse HEAD)"
ignore_command="$(sed -n 's/^  ignore = "\(.*\)"$/\1/p' "$fixture/web/netlify.toml")"
test -n "$ignore_command"

expect_status() {
  local expected="$1" context="$2" cached="$3" commit="$4" actual=0
  (
    cd "$fixture/web"
    CONTEXT="$context" CACHED_COMMIT_REF="$cached" COMMIT_REF="$commit" bash -c "$ignore_command"
  ) || actual=$?
  if [[ "$actual" != "$expected" ]]; then
    echo "Expected exit $expected, got $actual ($context, $cached..$commit)" >&2
    exit 1
  fi
}

# Each case is the expected exit followed by every file one commit changes.
for case_spec in \
  '0 docs/runbook.md' \
  '0 api/example.rb' \
  '0 scripts/certify_example.sh' \
  '0 scripts/connector_certification/example.rb' \
  '0 web/e2e/example.spec.ts' \
  '0 web/e2e/fixtures/example-harness.tsx' \
  '0 scripts/certify_example.sh web/e2e/example.spec.ts docs/runbook.md' \
  '1 scripts/certify_example.sh web/src/example.tsx' \
  '1 web/e2e/example.spec.ts web/src/example.tsx' \
  '1 web/e2e/example.spec.ts package-lock.json' \
  '1 web/example.ts' \
  '1 web/src/example.tsx' \
  '1 web/src/index.css' \
  '1 web/public/_redirects' \
  '1 web/deploy/_headers.template' \
  '1 web/scripts/finalize-surface-dist.mjs' \
  '1 web/netlify/edge-functions/example.js' \
  '1 web/e2e-example.ts' \
  '1 web/package.json' \
  '1 package-lock.json' \
  '1 .gitignore' \
  '1 web/.gitignore'; do
  read -r expected files <<< "$case_spec"
  echo "$files"
  for file in $files; do
    mkdir -p "$(dirname "$fixture/$file")"
    echo "$case_spec" >> "$fixture/$file"
    git -C "$fixture" add -f "$file"
  done
  git -C "$fixture" commit -qm "$files"
  expect_status "$expected" production "$baseline" "$(git -C "$fixture" rev-parse HEAD)"
  git -C "$fixture" reset -q --hard "$baseline"
  git -C "$fixture" clean -qfdx
done
# Missing, invalid or repeated commit metadata always builds, even for a test-only change.
mkdir -p "$fixture/web/e2e"
touch "$fixture/web/e2e/example.spec.ts"
git -C "$fixture" add -f web/e2e/example.spec.ts
git -C "$fixture" commit -qm "e2e only"
test_only="$(git -C "$fixture" rev-parse HEAD)"
expect_status 0 production "$baseline" "$test_only"
expect_status 1 production "$baseline" "$baseline"
expect_status 1 production "$test_only" "$test_only"
expect_status 1 production "" "$baseline"
expect_status 1 production "" "$test_only"
expect_status 1 production "$baseline" ""
expect_status 1 production "" ""
expect_status 1 production "0000000000000000000000000000000000000000" "$baseline"
expect_status 1 production "0000000000000000000000000000000000000000" "$test_only"
expect_status 1 production "$baseline" "not-a-commit"
git -C "$fixture" reset -q --hard "$baseline"
expect_status 1 deploy-preview "$baseline" "$baseline"

# Employee site (same netlify.toml, VITE_APP_SURFACE=employee in the site's environment).
expect_employee_status() {
  local expected="$1" context="$2" cached="$3" commit="$4" actual=0
  (
    cd "$fixture/web"
    VITE_APP_SURFACE=employee CONTEXT="$context" CACHED_COMMIT_REF="$cached" COMMIT_REF="$commit" bash -c "$ignore_command"
  ) || actual=$?
  if [[ "$actual" != "$expected" ]]; then
    echo "Employee site: expected exit $expected, got $actual ($context)" >&2
    exit 1
  fi
}

for case_spec in '0 docs/runbook.md' '0 api/example.rb' '1 web/example.ts' '1 package-lock.json'; do
  read -r expected file <<< "$case_spec"
  echo "employee: $file"
  mkdir -p "$(dirname "$fixture/$file")"
  touch "$fixture/$file"
  git -C "$fixture" add -f "$file"
  git -C "$fixture" commit -qm "employee $file"
  expect_employee_status "$expected" production "$baseline" "$(git -C "$fixture" rev-parse HEAD)"
  git -C "$fixture" reset -q --hard "$baseline"
done
web_change() {
  touch "$fixture/web/example.ts"
  git -C "$fixture" add -f web/example.ts
  git -C "$fixture" commit -qm "employee web change"
  git -C "$fixture" rev-parse HEAD
}
changed="$(web_change)"
expect_employee_status 0 deploy-preview "$baseline" "$changed"
expect_employee_status 0 branch-deploy "$baseline" "$changed"
expect_employee_status 0 "" "$baseline" "$changed"
expect_employee_status 1 production "$baseline" "$baseline"
expect_employee_status 1 production "" "$changed"
git -C "$fixture" reset -q --hard "$baseline"
# Payroll's site (no surface set) still builds a changed web/ in every context.
changed="$(web_change)"
expect_status 1 deploy-preview "$baseline" "$changed"
expect_status 1 branch-deploy "$baseline" "$changed"
git -C "$fixture" reset -q --hard "$baseline"
echo "ignore rules ok"
