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

    def project(record, regimes: record.regimes.ordered)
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
        regimes: regimes.map { |regime| self.regime(regime) }
      }
    end

    def regime(record)
      {
        id: record.id,
        project_id: record.project_id,
        regime_key: record.regime_key,
        regime_label: REGIME_LABELS.fetch(record.regime_key),
        paid_holidays_per_year_required: record.paid_holidays_per_year_required,
        effective_on: record.effective_on.iso8601,
        ends_on: record.ends_on&.iso8601
      }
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
