# C5 · HR tasks v1

`HrTaskCatalog::ENTRIES` is the shared task-key registry. Use `fetch(task_key)`
for the label, default owner party, lifecycle kind and controlling switch.
The owner parties are `client`, `cornerstone` and `employee`. Read-only
summaries such as W-4 have no task key.

Call `HrTaskWriter.seed!(employee:, task_key:, source_type:, source_id:,
module_switch_id:, source_version: nil, owner_party: nil, due_on: nil,
due_basis: nil, instructions: nil)` in the caller's tenant context. Pass the activation ID of
the catalog entry's controlling switch. The writer verifies that activation
under lock and returns the existing or created task, or nil if the switch
is off or the activation changed. Instructions are saved with a new task and
kept as originally recorded on repeat delivery. Identity is employee + task key + typed
source ID and version, across all statuses and activations. The supported
source types are `employee_created`, `status_event`, `policy_version` and
`credential`.

Call `HrTaskWriter.complete!(task:, actor:, note: nil, status: "done",
lock_version: nil)` to close an open task and append its audit event.
The caller authorizes the actor and client view. The writer checks the
task's activation and raises `ModuleSwitch::Off` if it is no longer open.
Supply the rendered lock version for a user-initiated update. Staff
actions require a note.

`HrTaskCardSlot` in `web/src/components/employees` receives numeric
`companyId` and `employeeId` plus `audience: "staff" | "client"`. Both employee
screens mount this slot. Family tracks add their cards within it using these
props and their own server-enforced visibility checks.
