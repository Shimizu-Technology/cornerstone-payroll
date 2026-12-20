# Worksheet 1A fixtures

| File | Holds |
| --- | --- |
| `projected_2027.json` | Test-only 2027 manifest built from Rev. Proc. 2026-35 projections. Its source says `"status": "projection"`, so the production importer rejects it. |
| `projected_2027_golden.json` | 30 independent golden cases for the projected manifest. |
| `final_2027.json` | Final 2027 manifest from IRS Pub 15-T (2027), posted Dec 9, 2026 (`irs-prior/p15t--2027.pdf`, SHA-256 `5479773e…d58`). Written by `scripts/tax/diff_final_pub15t.rb` and passed by `scripts/tax/audit_worksheet_1a_manifest.rb`. Independently audited Dec 20, 2026 (48 rows, 240 cells, 0 differences). |
| `final_2027_golden.json` | 30 golden cases for the final manifest. The auditor recomputed every case from the final rows and got the same cents as the projected cases. Independently recomputed with separate code Dec 20, 2026 (30/30 to the cent). |

## Filling the final 2027 slot

Both files were filled on Dec 16, 2026 from the final 2027 Publication 15-T (posted Dec 9, 2026) and independently audited on Dec 20, 2026. The final tables match the Dec 2 early-release draft and the projection in every cell.

If an IRS correction changes a value, replace both files together as below. Never fill them from an early-release draft or from the Rev. Proc. 2026-35 projections.

1. Replace `final_2027.json` with the exact audited `manifest_2027_final.json`. Its `source` must have `"status": "final"`, an IRS `p15t` URL, the printed page numbers, and the SHA-256 of the final PDF.
2. Replace `final_2027_golden.json` with the checked golden cases, in the same row format as `projected_2027_golden.json` (an array of at least 30 cases covering every filing status, all four pay frequencies, and both Step 2(c) states).
3. Remove both placeholders together. `spec/services/worksheet_1a_final_2027_spec.rb` stays pending while both files are placeholders and fails if only one is filled.
4. Run that spec. It checks the final source, imports all 48 rows, proves 2027 payroll stays blocked until verification, and then checks every golden case and every band boundary to the cent.

The PDF itself is not committed. The spec imports against a stand-in PDF, so the real PDF hash is checked by the auditor and by the production dry run (`source_pdf_matched: true`).
