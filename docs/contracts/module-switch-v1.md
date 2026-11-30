# C1 · ModuleSwitch v1

`ModuleSwitch::KEYS` is the list of supported per-company keys. An absent
activation means off. Each turn-on creates a new activation ID.

- `ModuleSwitch.on?(company, key)` is a display check.
- `ModuleSwitch.with_open!(company, key) { |switch| ... }` locks the open
  activation for the write transaction and returns the block's result.
  It raises `ModuleSwitch::Off` if there is no open activation.
- `ModuleSwitch.with_open_or_skip(company, key) { |switch| ... }` uses the
  same lock. It returns nil and skips the block when off. Keep existing
  writes outside this block and place additive writes inside it.

Store `switch.id` as `module_switch_id` on work created in the block.
Pass it to jobs as a required argument. Before a job writes, call
`with_open!` and proceed only when the yielded ID matches the job's ID.
Treat `Off` and an ID mismatch as terminal for that activation.

Create switch-controlled notification events in the block and pass
`module_switch_id: switch.id`. Dispatch rechecks that activation before
authorizing a send. Legacy events can omit the ID.

Use the caller's tenant context. A writer that locks the company row must do
so before taking `FOR SHARE` on the activation. A toggle takes the family
advisory lock, then `FOR KEY SHARE` on the company row for the audit foreign
key, then `FOR UPDATE` on the activation rows it may close. The company lock
is compatible across families. Dispatch takes `FOR SHARE` on the activation
in its pre-send transaction and releases it before calling the provider.
