# frozen_string_literal: true

require_relative "../rls_task"

namespace :tax do
  desc "Review or import final IRS Worksheet 1A rules (dry run by default)"
  task import_worksheet_1a: :environment do
    manifest = File.binread(ENV.fetch("MANIFEST"))
    pdf = File.binread(ENV["SOURCE_PDF"]) if ENV["SOURCE_PDF"].present?
    importer = Worksheet1aImport.new(manifest, source_pdf: pdf,
      allow_unchanged_standard_schedules: ENV["ALLOW_UNCHANGED_STANDARD_SCHEDULES"] == "1")
    if ENV["APPLY"] == "1"
      config = importer.apply!(approved_manifest_sha256: ENV.fetch("MANIFEST_SHA256"),
        imported_by: ENV.fetch("IMPORTED_BY"), replace_review_digest: ENV["REPLACE_REVIEW_DIGEST"],
        replacement_approval: ENV["REPLACEMENT_APPROVAL"], replacement_approved_by: ENV["REPLACEMENT_APPROVED_BY"])
      puts JSON.pretty_generate(tax_year: config.tax_year, status: config.verification_status, review_digest: config.review_digest)
    else
      puts JSON.pretty_generate(importer.dry_run)
    end
  end

  desc "Read-only readiness report for a payroll tax year (default: 2027)"
  RlsTask.system readiness_report: :environment do
    year = Integer(ENV.fetch("TAX_YEAR", "2027"), 10)
    as_of = ENV["AS_OF"].present? ? Date.iso8601(ENV["AS_OF"]) : Date.current
    supported = AnnualTaxConfig.supported_withholding_year?(year)
    config = AnnualTaxConfig.includes(filing_status_configs: [ :tax_brackets, :step2_tax_brackets ]).find_by(tax_year: year)
    readiness = TaxYearReadiness.new(today: as_of).as_json
    retirement = AnnualRetirementLimit.find_by(tax_year: year)
    threshold_1099 = InformationReturnThreshold.find_by(form_type: "1099_nec", tax_year: year)
    w4_edition = W4FormEdition.for(year)
    open_periods = PayPeriod.where.not(status: "committed")
                            .where(pay_date: Date.new(year, 1, 1)..Date.new(year, 12, 31))

    blockers = []
    blockers << "AnnualTaxConfig.supported_withholding_year?(#{year}) is false" unless supported
    if config.nil?
      blockers << "AnnualTaxConfig row for #{year} is missing"
    else
      blockers << "#{year} Worksheet 1A manifest is not imported/final" if config.worksheet_1a_year? && !config.final_worksheet_1a?
      blockers << "#{year} AnnualTaxConfig is #{config.verification_status} (not verified)" unless config.verified?
    end
    if readiness.fetch(:warnings).any? { |warning| warning.fetch(:tax_year) == year }
      blockers << "TaxYearReadiness still warns for #{year}"
    end
    blockers << "AnnualRetirementLimit for #{year} is missing or incomplete" unless retirement&.complete?

    advisories = []
    advisories << "W4FormEdition for #{year} is not registered (electronic W-4 signing blocks Jan 1 #{year} Guam time)" unless w4_edition
    advisories << "InformationReturnThreshold (1099_nec) for #{year} is not seeded" unless threshold_1099

    report = {
      tax_year: year,
      as_of: as_of.iso8601,
      ready_for_live_payroll: blockers.empty?,
      blockers: blockers,
      advisories: advisories,
      supported_withholding_year: supported,
      annual_tax_config: config && {
        id: config.id,
        tax_year: config.tax_year,
        verification_status: config.verification_status,
        verified_by: config.verified_by,
        verified_at: config.verified_at&.utc&.iso8601,
        is_active: config.is_active,
        final_worksheet_1a: config.worksheet_1a_year? ? config.final_worksheet_1a? : nil,
        usable_withholding: config.usable_withholding?,
        review_digest: config.review_digest,
        withholding_source: config.withholding_source,
        fica: Worksheet1a::FICA_FIELDS.index_with { |field| config.public_send(field).to_d.to_s("F") },
        bracket_counts: config.filing_status_configs.order(:filing_status).each_with_object({}) do |fsc, counts|
          counts[fsc.filing_status] = {
            standard: fsc.tax_brackets.size,
            step2: fsc.step2_tax_brackets.size
          }
        end
      },
      tax_year_readiness: readiness,
      retirement_limits: retirement && {
        id: retirement.id,
        tax_year: retirement.tax_year,
        complete: retirement.complete?,
        elective_deferral_limit: retirement.elective_deferral_limit.to_d.to_s("F"),
        catch_up_limit: retirement.catch_up_limit.to_d.to_s("F"),
        enhanced_catch_up_limit: retirement.enhanced_catch_up_limit.to_d.to_s("F"),
        roth_catch_up_wage_threshold: retirement.roth_catch_up_wage_threshold.to_d.to_s("F"),
        annual_additions_limit: retirement.annual_additions_limit&.to_d&.to_s("F"),
        compensation_limit: retirement.compensation_limit&.to_d&.to_s("F"),
        source_name: retirement.source_name,
        source_url: retirement.source_url
      },
      information_return_threshold_1099_nec: threshold_1099 && {
        id: threshold_1099.id,
        tax_year: threshold_1099.tax_year,
        threshold_amount: threshold_1099.threshold_amount.to_d.to_s("F"),
        effective_on: threshold_1099.effective_on.iso8601,
        source_url: threshold_1099.source_url
      },
      w4_form_edition: w4_edition ? {
        registered: true,
        year: w4_edition.year,
        available_on: w4_edition.available_on.iso8601,
        paper_available_on: w4_edition.paper_available_on.iso8601,
        exempt_renewal_deadline: w4_edition.exempt_renewal_deadline.iso8601,
        step3_child_amount: w4_edition.step3_child_amount.to_d.to_s("F"),
        source_url: w4_edition.source_url,
        template_sha256: w4_edition.template_sha256
      } : { registered: false },
      uncommitted_pay_periods: {
        count: open_periods.count,
        earliest_pay_date: open_periods.minimum(:pay_date)&.iso8601,
        company_ids: open_periods.distinct.order(:company_id).pluck(:company_id)
      }
    }

    puts JSON.pretty_generate(report)
  end
end
