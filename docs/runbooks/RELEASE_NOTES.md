# Release Notes ("What's new") Runbook

This runbook explains how the release lead turns merged PRs into plain-language entries on **What's new** (`/app/whats-new`), how approval and publishing work, and how to run the one-time **Earlier changes** backfill.

## Standing Rules

- **Staff-facing notes (`firm_staff`)** may be published immediately at deploy time (`PUBLISH_STAFF=true`) or drafted first and published from **Administration → Release Notes** (`/settings/release-notes`).
- **Client-facing notes (`client_portal`)** are **always** created as drafts and require explicit **super admin approval** before they can be published. Editing a draft that was already approved resets it to draft for re-approval.
- **Screenshots** must come from the **demo company only** — never upload screenshots with real client names, employee names, pay figures, or other private data. Every screenshot requires descriptive alt text (`caption`) and is stored in private R2 storage served only through authenticated endpoints enforcing the note's visibility rules.
- **Plain language only:** avoid code names, ticket numbers, or internal switch keys in the body. Use optional gate selectors (`module_switch_key`, `platform_module_key`, `required_capability`) to target notes to workspaces that actually have the feature enabled.

---

## 1. Collecting Notes from Merged PRs

Every user-facing PR fills in the **Release note** section of `.github/pull_request_template.md` (what changed, why, where, who). Internal-only PRs write `No user-facing change` and are skipped.

Build a JSON array of notes using each PR number as the idempotent `external_key` (for example `"pr-1121"`):

```json
[
  {
    "external_key": "pr-1121",
    "title": "What's new page for recent updates",
    "what": "Added a What's new page under your account menu so you can see recent updates in plain language.",
    "why": "Helps everyone see new tools and fixes without digging through emails.",
    "where_label": "Open What's new",
    "where_path": "/app/whats-new",
    "audience": "firm_staff",
    "category": "new",
    "released_on": "2026-12-08",
    "major": false,
    "gates": {
      "module_switch_key": null,
      "platform_module_key": null,
      "required_capability": null
    }
  },
  {
    "external_key": "pr-1125-client",
    "title": "Faster pay period file uploads",
    "what": "You can now drag multiple payroll files into a pay period at once.",
    "why": "Saves time when submitting hours and bonus sheets together.",
    "where_label": "Open Pay period files",
    "where_path": "/payroll-files",
    "audience": "client_portal",
    "category": "changed",
    "released_on": "2026-12-08",
    "major": false,
    "gates": {
      "module_switch_key": "client_portal_enabled"
    }
  }
]
```

Supported JSON fields:
- `external_key` (optional, recommended): unique per organization (for example `"pr-1121"`). Re-running with the same `external_key` skips the existing note without duplicating or overwriting manual edits.
- `title` (required, max 200 chars)
- `what` or `what_changed` (required)
- `why` (required)
- `where_label` and `where_path` (optional pair; `where_path` must be an in-app relative path starting with `/`, optionally using `:companyId`)
- `who_it_affects` (optional override; if omitted, derived automatically from `audience` and gates)
- `audience`: `"firm_staff"` or `"client_portal"`
- `category`: `"new"`, `"changed"`, `"fixed"`, `"moved"`, or `"summary"`
- `released_on`: `YYYY-MM-DD` (defaults to today's Guam date)
- `major`: `true` / `false` (shows a one-time top banner until read or dismissed; cannot be `true` for `"summary"`)
- `gates` (optional object): `module_switch_key`, `platform_module_key`, `required_capability`

---

## 2. Drafting & Auto-Publishing at Deploy Time

### Option A: Rake task (recommended for deploy scripts)

Create drafts only (safest default — review in the UI before publishing):

```bash
cd api
bin/rails release_notes:draft FILE=/path/to/release-notes.json
```

Create and immediately publish **staff** notes while keeping **client portal** notes in draft for super admin approval:

```bash
cd api
PUBLISH_STAFF=true bin/rails release_notes:draft FILE=/path/to/release-notes.json
```

You can also pass inline JSON or pipe via `STDIN`, and optionally restrict to a single organization with `ORG_ID`:

```bash
ORG_ID=1 PUBLISH_STAFF=true bin/rails release_notes:draft < release-notes.json
```

### Option B: Admin API

Organization admins and super admins can import the exact same JSON via:

```http
POST /api/v1/admin/release_notes/import_drafts
Content-Type: application/json

{
  "publish_staff": true,
  "notes": [ ... ]
}
```

Again, `client_portal` notes are always created as drafts regardless of `publish_staff`.

---

## 3. Approving, Attaching Demo Screenshots, and Publishing

1. Open **Administration → Release Notes** (`/settings/release-notes`).
2. Filter by **Draft** to review newly imported notes.
3. Click **Edit** to refine plain-language wording, pick optional visibility gates from the dropdowns, and check the **Live preview** (rendered with the exact same card as `/app/whats-new`).
4. Optional: attach one or more PNG/JPEG/WebP screenshots captured from the **demo company** (max 5 MB each) with required alt text (`caption`).
5. For **Firm staff** notes: click **Publish** (org admin or super admin).
6. For **Client portal** notes:
   - A **super admin** clicks **Approve** (moves the note from `Draft` to `Approved` and records an audit entry).
   - Once approved, an org admin or super admin clicks **Publish** to make it live for eligible client portal users.
7. To pull a published note down, click **Unpublish**. This returns it to `Draft` and clears any prior approval so client-facing notes must be re-approved before going live again.

---

## 4. One-Time "Earlier changes" Backfill

To populate the Sep 2026 – Dec 2026 **Earlier changes** summary cards for firm staff (idempotent by `external_key` `earlier-changes-2026-09` through `earlier-changes-2026-12`):

```bash
cd api
bin/rails release_notes:backfill_earlier_changes
```

Target a single organization if needed:

```bash
cd api
ORG_ID=1 bin/rails release_notes:backfill_earlier_changes
```

Re-running the task is safe: existing summary entries are skipped.
