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
- **Release notes:** Every PR that changes what people see must fill in the `Release note` section of `.github/pull_request_template.md` in plain words (what changed, why, where, who; or "No user-facing change" for internal-only PRs). See `docs/runbooks/RELEASE_NOTES.md`.
- **Database safety:** Local Postgres is shared across Shimizu Rails apps. Quote env values (`env DATABASE_URL='...' <cmd>`) rather than sourcing unquoted env files. Before any `db:*`, seed, or import command, print the database and server that exact command will target, using the same `RAILS_ENV` and database variables as the command (reads config without connecting, so it works before `db:create`, and prints no credentials):
  ```bash
  cd api && RAILS_ENV=development bin/rails runner 'c = ActiveRecord::Base.connection_db_config.configuration_hash; puts [c[:database], c[:host].presence || ENV["PGHOST"].presence || "local socket", c[:port] || ENV["PGPORT"]].compact.join(" ")'
  ```
  Confirm it is this repo's own database (`cornerstone_payroll_development` or its test database, per `api/config/database.yml`) on this machine. If any variable ending in `DATABASE_URL`, `PGSERVICE`, `PGHOSTADDR` or a non-local `PGHOST` is set, stop. Check every database the task touches: in development, `db:create`, `db:drop` and `db:reset` also act on the test database. Never run `db:drop`, `db:reset`, or `db:schema:load` without that check. Set every database variable in the same command: an export from another shell doesn't carry over. The app refuses to empty the two shared databases unless the command names them (`WIPE_DATABASE=<name>`, `api/lib/database_wipe_guard.rb`); use it only when the owner asked for that database to be emptied.
- **Local production mirror (`ops/local-prod`).** Its database URLs are generated into `$LOCAL_PROD_HOME/env/*.env` and point at `127.0.0.1:55432`, the mirror's own cluster, never the shared local Postgres. Before any `db:*`, seed or `rls:*` command against it, run it through `ops/local-prod` scripts, which print the target and run `verify_cluster_identity`. Never source those env files into another shell, and never point them at any other host or port.
