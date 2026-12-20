# Saved payees & templates follow-ups (#1414): screenshots

Taken at 1280 px and 390 px against a local web build with a mocked API and made-up data ("Example Client Co", "Example Staff"). No real client, employee or pay data appears.

| File | Shows |
| --- | --- |
| `01-retry-refused-after-unconfirmed-*.png` | A 409 retry after an earlier unconfirmed save keeps the "couldn't confirm" wording instead of saying "Nothing was saved", with the Refresh action. |
| `02-unconfirmed-create-refresh-match-*.png` | Refresh on an unconfirmed new template shows the matching saved template right inside the dialog with a "Show in list" action. |
| `03-stale-edit-latest-reloaded-*.png` | Optimistic locking 409 conflict on a stale template edit: shows the plain "Someone else changed this payment template" notice and reloads the latest saved fields and version into the form. |
