# frozen_string_literal: true

module CertifiedPayroll
  # Versioned contractor-portal upload formats for weekly certified payroll
  # reports (docs/certified-payroll/BUILD_PLAN.md CP-2.2, SPEC.md §6 item 3).
  # Each format is an exact, ordered header list with a version in its key.
  # A format never changes once released: a different column list is a new
  # key (custom_csv_v2), and HEADERS_SHA256 pins each released list so a
  # silent edit fails its spec.
  #
  # Each entry names the code maps it needs (every classification and
  # "Other" deduction on the report must be mapped, or the export is
  # refused), whether personal details may be opted in, and the personal
  # detail columns added after the standard ones when they are.
  #
  # Only custom_csv ships now. LCPtracker and eMars keep their slots with no
  # format until real sample upload files confirm their exact columns
  # (CP-2.3, SPECIALIST_REVIEW_LIST.md SR-13); nothing is guessed.
  module PortalFormats
    Format = Data.define(:key, :portal_type, :version, :title, :headers, :pii_headers, :pii_opt_in, :code_maps, :file_extension)

    DAY_HEADERS = (1..7).flat_map { |day| [ "Day #{day} Date", "Day #{day} ST Hours", "Day #{day} OT Hours" ] }.freeze

    CUSTOM_CSV_V1_HEADERS = ([
      "Format",
      "Portal Project Code",
      "Portal Contractor ID",
      "Project Code",
      "Payroll Number",
      "Revision",
      "Report Status",
      "Final Report",
      "Week Starting",
      "Week Ending",
      "Row Number",
      "Worker ID",
      "Last Name",
      "First Name",
      "Middle Initial",
      "Worker Status",
      "Apprentice Level",
      "Portal Craft",
      "Portal Classification",
      "Classification Code"
    ] + DAY_HEADERS + [
      "Total ST Hours",
      "Total OT Hours",
      "ST Rate",
      "OT Rate",
      "Fringe Credit",
      "Cash In Lieu",
      "Project Gross",
      "All Work Gross",
      "Withholding Tax",
      "Social Security Tax",
      "Medicare Tax",
      "Other Deductions",
      "Other Deductions Detail",
      "Total Deductions",
      "Net Pay"
    ]).freeze

    # Added after the standard columns only when the mapping opts in (SR-14).
    CUSTOM_CSV_V1_PII_HEADERS = [
      "SSN", "Address Line 1", "Address Line 2", "City", "State", "ZIP", "Phone", "Email"
    ].freeze

    CUSTOM_CSV_V1 = Format.new(
      key: "custom_csv_v1", portal_type: "custom_csv", version: 1, title: "Custom CSV (version 1)",
      headers: CUSTOM_CSV_V1_HEADERS, pii_headers: CUSTOM_CSV_V1_PII_HEADERS, pii_opt_in: true,
      code_maps: %i[classification deduction].freeze, file_extension: "csv"
    )

    FORMATS = { CUSTOM_CSV_V1.key => CUSTOM_CSV_V1 }.freeze

    # The format each portal exports today. nil: no format until its sample files are confirmed (CP-2.3).
    CURRENT = { "custom_csv" => CUSTOM_CSV_V1.key, "lcptracker" => nil, "emars" => nil }.freeze

    PORTAL_LABELS = { "custom_csv" => "Custom CSV", "lcptracker" => "LCPtracker", "emars" => "eMars" }.freeze

    UNAVAILABLE_MESSAGE = "%<portal>s export isn't available yet. It arrives once a sample upload file from the prime " \
      "contractor confirms its exact columns. Use Custom CSV for now."

    # SHA-256 of each released header list joined with "\n" (standard columns, then the personal detail columns).
    HEADERS_SHA256 = { "custom_csv_v1" => "735b6289a8603c61dffcdf04106a762436cd8e21535a8f9360dff69d7249b21a" }.freeze

    class Unavailable < StandardError; end

    module_function

    def fetch(key)
      FORMATS.fetch(key.to_s) { raise KeyError, "Unknown certified payroll portal format: #{key}" }
    end

    def portal_types
      CURRENT.keys
    end

    def available?(portal_type)
      CURRENT[portal_type.to_s].present?
    end

    # The format a portal exports today, or Unavailable with a plain message.
    def current!(portal_type)
      key = CURRENT.fetch(portal_type.to_s) { raise Unavailable, "Unknown portal type." }
      raise Unavailable, format(UNAVAILABLE_MESSAGE, portal: PORTAL_LABELS.fetch(portal_type.to_s)) unless key

      fetch(key)
    end

    def headers_digest(format)
      Digest::SHA256.hexdigest((format.headers + format.pii_headers).join("\n"))
    end
  end
end
