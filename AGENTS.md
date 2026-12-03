# Cornerstone Payroll — Agent Instructions

## Rules

- **Merge authority:** The lead (or the named merge owner) merges ready PRs under Leon's standing preference unless he says hold. Workers never merge.
- **Merge queue:** `main` uses a GitHub merge queue and `gh pr merge` fails here. After required checks (`backend`, `frontend`, `browser`) pass on the current head, the lead enqueues the PR via GraphQL:
  ```bash
  id=$(gh pr view <N> --json id --jq .id)
  gh api graphql -f query="mutation{enqueuePullRequest(input:{pullRequestId:\"$id\"}){mergeQueueEntry{position state}}}"
  ```
  Watch the PR with T3's PR watch; do not poll the merge queue in a background loop.
- **Unresolved review threads:** Before dismissing reviews or enqueueing a PR, list all review threads (GraphQL `reviewThreads` where `isResolved` is `false`) and confirm every thread is fixed or answered.
- **Database safety:** Local Postgres is shared across Shimizu Rails apps. Quote env values (`env DATABASE_URL='...' <cmd>`) rather than sourcing unquoted env files. Before any `db:*`, seed, or import command, print and confirm the connected database is `cornerstone_payroll_development` (or `cornerstone_payroll_test` for test runs, per `api/config/database.yml`):
  ```bash
  cd api && bin/rails runner 'puts ActiveRecord::Base.connection.current_database'
  ```
  Never run `db:drop`, `db:reset`, or `db:schema:load` without confirming the connected database first.
