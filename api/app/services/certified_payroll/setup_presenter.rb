# frozen_string_literal: true

module CertifiedPayroll
  # JSON for the certified payroll setup screens (CP-0.3). Reads are by the
  # caller's company only; nothing here is a payroll figure.
  module SetupPresenter
    REGIME_LABELS = {
      "federal_dbra" => "Federal Davis-Bacon (DBRA)",
      "govguam_5gca_5801" => "GovGuam 5 GCA §§ 5801–5805 (DOA Form 295)",
      "govguam_ch55" => "GovGuam 5 GCA Chapter 55 public works",
      "guam_h2b_ccpwr" => "Guam H-2B prevailing wage (CCPWR)"
    }.freeze

    module_function

    def project(record, regimes: record.regimes.ordered, determination_counts: nil)
      counts = determination_counts || determination_counts_for(regimes)
      {
        id: record.id,
        code: record.code,
        name: record.name,
        status: record.status,
        timekeeping_site_id: record.timekeeping_site_id,
        timekeeping_site_name: record.timekeeping_site&.name,
        contractor_role: record.contractor_role,
        contract_number: record.contract_number,
        subcontract_number: record.subcontract_number,
        prime_contractor_name: record.prime_contractor_name,
        contracting_agency_name: record.contracting_agency_name,
        project_location: record.project_location,
        cwhssa_applicable: record.cwhssa_applicable,
        weighted_ot_floor_mode: record.weighted_ot_floor_mode,
        excess_cash_fringe_ot_treatment: record.excess_cash_fringe_ot_treatment,
        ccpwr_offsets_fringe: record.ccpwr_offsets_fringe,
        submission_channel: record.submission_channel,
        requires_no_work_reports: record.requires_no_work_reports,
        starts_on: record.starts_on&.iso8601,
        subcontract_completed_on: record.subcontract_completed_on&.iso8601,
        prime_contract_completed_on: record.prime_contract_completed_on&.iso8601,
        next_payroll_sequence_number: record.next_payroll_sequence_number,
        archived_at: record.archived_at&.iso8601,
        regimes: regimes.map { |regime| self.regime(regime, wage_determination_count: counts.fetch(regime.id, 0)) }
      }
    end

    # Wage determinations per regime layer, in one query.
    def determination_counts_for(regimes)
      ids = regimes.map(&:id)
      return {} if ids.empty?

      CertifiedPayrollWageDetermination.where(project_regime_id: ids).group(:project_regime_id).count
    end

    def regime(record, wage_determination_count: nil)
      {
        id: record.id,
        project_id: record.project_id,
        regime_key: record.regime_key,
        regime_label: REGIME_LABELS.fetch(record.regime_key),
        paid_holidays_per_year_required: record.paid_holidays_per_year_required,
        effective_on: record.effective_on.iso8601,
        ends_on: record.ends_on&.iso8601,
        takes_wage_determination: CertifiedPayrollWageDetermination::SOURCE_BY_REGIME.key?(record.regime_key),
        wage_determination_count: wage_determination_count || CertifiedPayrollWageDetermination.where(project_regime_id: record.id).count
      }
    end

    # A wage determination revision with its trade rates (CP-0.4).
    def wage_determination(record, rates:)
      {
        id: record.id,
        project_id: record.project_id,
        project_regime_id: record.project_regime_id,
        label: record.label,
        wd_number: record.wd_number,
        modification_number: record.modification_number,
        wd_source_type: record.wd_source_type,
        construction_type: record.construction_type,
        effective_on: record.effective_on.iso8601,
        ends_on: record.ends_on&.iso8601,
        change_reason: record.change_reason,
        source_url: record.source_url,
        document: record.document? ? document(record) : nil,
        rates: rates.map { |rate| wd_rate(rate) }
      }
    end

    def document(record)
      { filename: record.source_document_filename, byte_size: record.source_document_byte_size,
        sha256: record.source_document_sha256, uploaded_at: record.source_document_uploaded_at&.iso8601 }
    end

    def wd_rate(record)
      {
        id: record.id,
        wage_determination_id: record.wage_determination_id,
        classification_id: record.classification_id,
        classification_code: record.classification.code,
        classification_name: record.classification.name,
        classification_archived: record.classification.archived?,
        basic_hourly_rate: money(record.basic_hourly_rate),
        fringe_hourly_rate: money(record.fringe_hourly_rate),
        is_conformance: record.is_conformance,
        conformance_sf1444_status: record.conformance_sf1444_status,
        conformance_retroactive_from: record.conformance_retroactive_from&.iso8601
      }
    end

    # What a rate import found, row by row, for the preview.
    def rate_import(import)
      {
        can_import: import.valid?,
        counts: import.counts,
        errors: import.errors,
        rows: import.rows.map do |row|
          {
            line: row.line, classification_id: row.classification_id, classification_code: row.classification_code,
            classification_name: row.classification_name, action: row.action, error: row.error,
            basic_hourly_rate: row.basic_hourly_rate && money(row.basic_hourly_rate),
            fringe_hourly_rate: row.fringe_hourly_rate && money(row.fringe_hourly_rate),
            previous_basic_hourly_rate: row.previous_basic_hourly_rate && money(row.previous_basic_hourly_rate),
            previous_fringe_hourly_rate: row.previous_fringe_hourly_rate && money(row.previous_fringe_hourly_rate)
          }
        end
      }
    end

    # Dollars as a plain string with at least cents, up to the four places stored ("11.45", "0.00", "17.4825").
    def money(value)
      text = value.to_d.to_s("F")
      text += "0" if text.match?(/\.\d\z/)
      text
    end

    def classification(record)
      {
        id: record.id,
        code: record.code,
        name: record.name,
        status: record.status,
        timekeeping_work_category_id: record.timekeeping_work_category_id,
        timekeeping_work_category_name: record.timekeeping_work_category&.name,
        guam_ccpwr_occupation_key: record.guam_ccpwr_occupation_key,
        archived_at: record.archived_at&.iso8601
      }
    end

    # The choices behind the forms: what each regime requires today (from the
    # rule library), the company's job sites and clock-in work categories, and
    # the setting values with the conservative defaults named.
    def options(company, today: Date.current)
      {
        regimes: CertifiedPayrollRuleSet::REGIME_KEYS.map { |key| regime_option(key, today) },
        sites: TimekeepingSite.where(company_id: company.id, status: "active").order(Arel.sql("lower(name)"), :id)
          .map { |site| { id: site.id, name: site.name, code: site.code } },
        work_categories: TimekeepingWorkCategory.where(company_id: company.id, status: "active").order(Arel.sql("lower(name)"), :id)
          .map { |category| { id: category.id, name: category.name, code: category.code } },
        defaults: {
          weighted_ot_floor_mode: CertifiedPayrollProject::DEFAULT_WEIGHTED_OT_FLOOR_MODE,
          excess_cash_fringe_ot_treatment: CertifiedPayrollProject::DEFAULT_EXCESS_CASH_FRINGE_OT_TREATMENT,
          ccpwr_offsets_fringe: false
        }
      }
    end

    def regime_option(key, today)
      option = { key: key, label: REGIME_LABELS.fetch(key), requires_weekly_pay: nil, excess_cash_offsets_fringe_allowed: nil, paid_holidays_per_year: nil }
      rules = CertifiedPayroll::Rules.for(key, on: today)
      option.merge(requires_weekly_pay: rules["requires_weekly_pay"], excess_cash_offsets_fringe_allowed: rules["excess_cash_offsets_fringe_allowed"],
        paid_holidays_per_year: rules["paid_holidays_per_year"])
    rescue CertifiedPayroll::Rules::NotFound
      option
    end
  end
end
