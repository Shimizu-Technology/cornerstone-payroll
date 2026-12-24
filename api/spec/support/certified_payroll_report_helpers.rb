# frozen_string_literal: true

# CP-1.5 fixtures: a report row written straight to the table (no builder), for
# database guard and RLS specs. Synthetic data only.
module CertifiedPayrollReportHelpers
  def raw_certified_report!(company:, project:, actor:, week: Date.new(2026, 6, 7), number: 1, pay_period: nil, **attributes)
    CertifiedPayrollReport.create!({
      company: company, project: project, payroll_sequence_number: number, week_starting_on: week, week_ending_on: week + 6,
      no_work_performed: pay_period.nil?, pay_period: pay_period, source_pay_period_ids: pay_period ? [ pay_period.id ] : [],
      calculation_snapshot: { "rows" => [] }, wd_references_snapshot: [], snapshot_sha256: "a" * 64, status: "draft",
      built_at: Time.current, built_by: actor, created_by: actor
    }.merge(attributes))
  end
end

RSpec.configure { |config| config.include CertifiedPayrollReportHelpers }
