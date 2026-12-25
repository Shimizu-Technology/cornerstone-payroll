# frozen_string_literal: true

module CertifiedPayroll
  # Versioned output formats for weekly certified payroll reports
  # (docs/certified-payroll/BUILD_PLAN.md §2 item 3, SPEC.md §6). Each format
  # has a key, the official template it draws on, the template's SHA-256 (a
  # changed file is refused, never drawn on) and a field map. Adding an edition
  # is a reviewed change: download the new agency form, record its source and
  # digest, and map its fields by inspection.
  module ReportFormats
    Format = Data.define(:key, :title, :omb_number, :revision, :expires_on, :source_url, :template_path, :template_sha256,
      :page_size, :field_map)

    # Form WH-347, Rev. January 2025, OMB No. 1235-0008, Expires 01/31/2028.
    # Downloaded from the DOL forms page (https://www.dol.gov/agencies/whd/forms/wh347),
    # which links the PDF below; the Jan 2025 template PDF reports it was made
    # Jan 14, 2025. A federal form, in the public domain.
    #
    # Rectangles are [left, bottom, right, top] in points on the 792 x 612
    # landscape page, read from the template's own ruled cell borders and
    # checkbox glyphs (the PDF has no form fields). SR-15 by inspection:
    # Column 6B prints "TOTAL FRINGE BENEFIT CREDIT", 6C "PAYMENT IN LIEU OF
    # FRINGE BENEFITS", and Statement of Compliance box 5 starts "Fringe
    # benefits have been paid in cash and/or to bona fide fringe benefit
    # plans, funds, or programs."
    WH347_2025_01_FIELDS = {
      payroll: {
        final_box: [ 40.4, 501.6, 49.4, 510.6 ],
        prime_box: [ 432.0, 501.6, 441.0, 510.6 ],
        subcontractor_box: [ 576.0, 501.6, 585.0, 510.6 ],
        project_name: [ 40.3, 459.2, 194.9, 479.2 ],
        project_number: [ 194.9, 459.2, 340.7, 479.2 ],
        payroll_number: [ 340.7, 459.2, 438.8, 479.2 ],
        business_name: [ 438.8, 459.2, 751.3, 479.2 ],
        project_location: [ 40.3, 427.0, 194.9, 447.7 ],
        wd_number: [ 194.9, 427.0, 340.7, 447.7 ],
        week_ending: [ 340.7, 427.0, 438.8, 447.7 ],
        business_address: [ 438.8, 427.0, 751.3, 447.7 ],
        # Column (4): the seven day columns, with the day names (top) and dates (bottom) above them.
        day_edges: [ 341.2, 355.3, 367.6, 379.9, 392.3, 404.6, 417.0, 430.2 ],
        day_name_band: [ 375.7, 389.6 ],
        day_date_band: [ 361.7, 375.7 ],
        # Eight worker rows, each split into an ST (top) and OT (bottom) line.
        row_tops: [ 329.8, 301.3, 273.4, 245.4, 216.5, 187.6, 159.6, 131.8 ],
        row_splits: [ 316.3, 287.8, 260.3, 231.4, 202.4, 173.5, 145.7, 117.7 ],
        row_bottom: 102.8,
        # The area the rows fill, for a No Work report's notice.
        rows_area: [ 40.3, 102.8, 751.3, 329.8 ],
        columns: {
          entry_number: [ 40.3, 65.6 ],           # (1A)
          last_name: [ 65.6, 115.7 ],             # (1B)
          first_name: [ 115.7, 165.4 ],           # (1C)
          middle_initial: [ 165.4, 191.0 ],       # (1D)
          identifying_number: [ 191.0, 221.0 ],   # (1E)
          status: [ 221.0, 256.0 ],               # (2) J or RA
          classification: [ 256.0, 300.4 ],       # (3)
          total_hours: [ 430.2, 457.0 ],          # (5)
          rate: [ 469.3, 497.9 ],                 # (6A) ST and OT
          fringe_credit: [ 497.9, 524.2 ],        # (6B)
          cash_in_lieu: [ 524.2, 550.6 ],         # (6C)
          project_gross: [ 550.6, 577.0 ],        # (7A)
          all_work_gross: [ 577.0, 604.4 ],       # (7B)
          withholding: [ 604.4, 631.3 ],          # (8) tax withholdings
          fica: [ 631.3, 658.2 ],                 # (8) FICA
          other: [ 658.2, 689.2 ],                # (8) other (must specify)
          total_deductions: [ 689.2, 712.6 ],     # (8) total deductions
          net: [ 712.6, 751.3 ]                   # (9)
        }
      },
      statement: {
        project_name: [ 32.2, 547.7, 237.8, 567.5 ],
        project_number: [ 239.3, 547.7, 377.3, 567.5 ],
        payroll_number: [ 378.7, 547.7, 471.8, 567.5 ],
        business_name: [ 473.3, 547.7, 759.8, 567.5 ],
        project_location: [ 32.2, 515.4, 377.3, 536.2 ],
        week_ending: [ 378.7, 515.4, 471.8, 536.2 ],
        certifying_official: [ 473.3, 515.4, 759.8, 536.2 ],
        boxes: [
          [ 38.2, 477.8, 47.2, 486.8 ],  # 1 correct and complete; rates not less than the WD
          [ 38.2, 447.0, 47.2, 456.0 ],  # 2 basic records complete and available
          [ 38.2, 426.8, 47.2, 435.8 ],  # 3 classifications are the work actually performed
          [ 38.2, 403.2, 47.2, 412.2 ],  # 4 apprentices registered
          [ 38.2, 318.4, 47.2, 327.4 ],  # 5 fringe benefits paid in cash and/or to plans
          [ 38.2, 130.7, 47.2, 139.7 ]   # 6 full weekly wages, permissible deductions only
        ],
        # Hourly credit for fringe benefits: eight worker rows.
        fringe_rows: [ 239.64, 228.12, 216.6, 205.2, 193.68, 182.16, 170.76, 159.24, 147.24 ],
        fringe_name: [ 54.2, 143.5 ],
        fringe_total: [ 710.5, 759.8 ],
        remarks: [ 32.2, 84.24, 759.8, 108.24 ],
        signature: [ 32.2, 54.72, 377.3, 71.52 ],
        signed_on: [ 378.7, 54.72, 471.8, 71.52 ]
      }
    }.freeze

    WH347_2025_01 = Format.new(
      key: "wh347_2025_01",
      title: "Form WH-347 (Rev. January 2025)",
      omb_number: "1235-0008",
      revision: "January 2025",
      expires_on: Date.new(2028, 1, 31),
      source_url: "https://www.dol.gov/sites/dolgov/files/WHD/legacy/files/wh347.pdf",
      template_path: Rails.root.join("lib/assets/dol_wh347_2025_01.pdf"),
      template_sha256: "fa28f033a8250dc3c209fe9c8e7f5cfcde70f8f0cb11a6ab2486eaebdd5db557",
      page_size: [ 792.0, 612.0 ],
      field_map: WH347_2025_01_FIELDS
    )

    FORMATS = { WH347_2025_01.key => WH347_2025_01 }.freeze
    # What a WH-347 download is drawn on until the report stores its own format (CP-1.7 records it at signing).
    CURRENT_WH347 = WH347_2025_01.key

    module_function

    def fetch(key)
      FORMATS.fetch(key.to_s) { raise KeyError, "Unknown certified payroll report format: #{key}" }
    end

    def keys
      FORMATS.keys
    end
  end
end
