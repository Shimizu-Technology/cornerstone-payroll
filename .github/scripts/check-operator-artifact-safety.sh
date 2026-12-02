#!/usr/bin/env bash
set -euo pipefail

# Lightweight equivalent of api/spec/security/operator_artifact_safety_spec.rb
# for pull_request fast paths that skip the full backend RSpec suite.

repo_root="${1:-$(git rev-parse --show-toplevel)}"

retired_paths=(
  "scripts/download_mosa_attachments.sh"
  "scripts/download_mosa_attachments.py"
  "scripts/mosa_run.sh"
  "api/scripts/mosa_full_year_validation.rb"
  "api/scripts/mosa_backfill_employees.rb"
)

for rel in "${retired_paths[@]}"; do
  if [[ -e "${repo_root}/${rel}" ]]; then
    echo "::error::Retired operator artifact present: ${rel}" >&2
    exit 1
  fi
done

set +e
# -l: report file names only, so a matched password never reaches the CI log.
grep_output="$(git -C "$repo_root" grep -l -I -E 'GOG_KEYRING_PASSWORD[[:space:]]*=' -- scripts docs 2>&1)"
grep_status=$?
set -e

if [[ "$grep_status" -eq 0 ]]; then
  echo "::error::Found embedded keyring-password assignments in these files (values not shown):" >&2
  printf '%s\n' "$grep_output" >&2
  exit 1
elif [[ "$grep_status" -ne 1 ]]; then
  echo "::error::git grep failed while scanning scripts/ and docs/ (exit ${grep_status})." >&2
  exit 1
fi

guidance_files=(
  "docs/rollout/02-MOSA-CYCLE-RUNBOOK.md"
  "docs/OPERATOR_AND_RECOVERY_ACCEPTANCE.md"
)
forbidden_terms=(
  "mosa_run.sh"
  "mosa_full_year_validation.rb"
  "mosa_backfill_employees.rb"
  "payroll_items.destroy_all"
)

for rel in "${guidance_files[@]}"; do
  path="${repo_root}/${rel}"
  if [[ -f "$path" ]]; then
    for term in "${forbidden_terms[@]}"; do
      if grep -Fq "$term" "$path"; then
        echo "::error::Retired workflow reference '${term}' found in ${rel}" >&2
        exit 1
      fi
    done
  fi
done

echo "Operator artifact safety checks passed."
