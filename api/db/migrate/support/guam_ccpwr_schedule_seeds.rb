# frozen_string_literal: true

# Official Guam Department of Labor (GDOL) Common Construction Prevailing Wage
# Rates (CCPWR) effective August 24, 2026 (docs/certified-payroll/BUILD_PLAN.md
# CP-4.1, SPEC.md §4.3 item 11, RESEARCH.md §2.3).
#
# Primary source: Office of the Governor of Guam / GDOL ALPCD Public Notice
#   URL:           https://dol.guam.gov/wp-content/uploads/CCPWR-Public-Notice-2026.pdf
#   Document date: 2026-08-20 (Governor's signature stamp; USCIS approval received 2026-08-11)
#   Effective:     2026-08-24 (no fixed expiration; remains in effect until superseded)
#   SHA-256:       c76e0d0c5e967f5a8da4003d534c1ddbd10db6981a32318ddc5cb11713fcb744
#
# Cross-checked against GDOL H-2B Program Booklet 2026 (rev. 8-22-26), p. 20:
#   URL:           https://dol.guam.gov/wp-content/uploads/H-2B-Program-Booklet-2026-rev-8-22-26.pdf
#   SHA-256:       fc93efa3c5c84b29e3fd265f03233345d11ff258d61e566e0997163a9ca5f17b
#
# This file is frozen once merged; future biennial GDOL updates arrive as new
# effective-dated versions in a new migration.
module GuamCcpwrScheduleSeeds
  VERSION = 1
  EFFECTIVE_FROM = "2026-08-24"
  SOURCE_URL = "https://dol.guam.gov/wp-content/uploads/CCPWR-Public-Notice-2026.pdf"
  SOURCE_DOCUMENT_DATE = "2026-08-20"
  SOURCE_SHA256 = "c76e0d0c5e967f5a8da4003d534c1ddbd10db6981a32318ddc5cb11713fcb744"
  SOURCE_REFERENCE = "Office of the Governor of Guam / GDOL ALPCD Common Construction Prevailing Wage Rates " \
    "Public Notice (signed 2026-08-20; USCIS approval received 2026-08-11; effective 2026-08-24; " \
    "8 CFR 214.2(h)(6)(v)(F)(2)); cross-checked against GDOL H-2B Program Booklet 2026 rev. 8-22-26 p. 20"

  ROWS = [
    { occupation_key: "camp_cook", occupation_name: "Camp Cook", hourly_rate: "15.41" }.freeze,
    { occupation_key: "carpenters", occupation_name: "Carpenters", hourly_rate: "19.10" }.freeze,
    { occupation_key: "cement_masons", occupation_name: "Cement Masons", hourly_rate: "17.38" }.freeze,
    { occupation_key: "construction_equipment_mechanics", occupation_name: "Construction Equipment Mechanics", hourly_rate: "23.44" }.freeze,
    { occupation_key: "electricians", occupation_name: "Electricians", hourly_rate: "21.36" }.freeze,
    { occupation_key: "hvac_and_refrigeration_mechanics", occupation_name: "Heating, Air Conditioning, and Refrigeration Mechanics",
      hourly_rate: "21.75" }.freeze,
    { occupation_key: "heavy_equipment_operators", occupation_name: "Operating Engineer (Heavy Equipment Operators)",
      hourly_rate: "20.62" }.freeze,
    { occupation_key: "painters", occupation_name: "Painters", hourly_rate: "16.70" }.freeze,
    { occupation_key: "pipefitters", occupation_name: "Pipefitters", hourly_rate: "19.04" }.freeze,
    { occupation_key: "plumbers", occupation_name: "Plumbers", hourly_rate: "19.04" }.freeze,
    { occupation_key: "reinforcing_metal_workers", occupation_name: "Reinforcing Metal Workers", hourly_rate: "17.87" }.freeze,
    { occupation_key: "sheet_metal_workers", occupation_name: "Sheet Metal Workers", hourly_rate: "18.77" }.freeze,
    { occupation_key: "structural_steel_workers", occupation_name: "Structural Steel Workers", hourly_rate: "17.51" }.freeze,
    { occupation_key: "welders", occupation_name: "Welders", hourly_rate: "21.16" }.freeze
  ].freeze
end
