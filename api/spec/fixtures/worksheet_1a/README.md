# Worksheet 1A fixtures

| File | Holds |
| --- | --- |
| `projected_2027.json` | Test-only 2027 manifest built from Rev. Proc. 2026-35 projections. Its source says `"status": "projection"`, so the production importer rejects it. |
| `projected_2027_golden.json` | 30 independent golden cases for the projected manifest. |
| `final_2027.json` | **Placeholder.** The reviewed final 2027 manifest goes here. |
| `final_2027_golden.json` | **Placeholder.** The independently checked final 2027 golden cases go here. |

## Filling the final 2027 slot

Fill both final files on the day the IRS publishes the final 2027 Publication 15-T, after Benjo's audit (`docs/tax/2027_FINAL_TABLES_DAY_OF.md`, Steps 1–4). Never fill them from the Nov 12 early-release draft or from the Rev. Proc. 2026-35 projections.

1. Replace `final_2027.json` with the exact `manifest_2027_final.json` that Benjo audited. Its `source` must have `"status": "final"`, an IRS `p15t` URL, the printed page numbers, and the SHA-256 of the final PDF.
2. Replace `final_2027_golden.json` with Benjo's checked golden cases, in the same row format as `projected_2027_golden.json` (an array of at least 30 cases covering every filing status, all four pay frequencies, and both Step 2(c) states).
3. Remove both placeholders together. `spec/services/worksheet_1a_final_2027_spec.rb` stays pending while both files are placeholders and fails if only one is filled.
4. Run that spec. It checks the final source, imports all 48 rows, proves 2027 payroll stays blocked until verification, and then checks every golden case and every band boundary to the cent.

The PDF itself is not committed. The spec imports against a stand-in PDF, so the real PDF hash is checked by the auditor and by the production dry run (`source_pdf_matched: true`).
