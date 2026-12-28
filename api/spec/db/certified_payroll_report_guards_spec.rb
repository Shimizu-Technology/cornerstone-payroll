# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.5 (SPEC §4.4 item 12, §6 item 5):
# what the database refuses on certified_payroll_reports, whatever the
# application does.
RSpec.describe "Certified payroll report guards (CP-1.5)" do
  let(:company) { create(:company, demo: true) }
  let(:actor) { create(:user, company: company) }
  let(:project) { CertifiedPayrollProject.create!(company: company, code: "PROJ-A", name: "Project A", contractor_role: "prime", created_by: actor) }
  let(:period) { create(:pay_period, company: company, start_date: Date.new(2026, 6, 7), end_date: Date.new(2026, 6, 13), pay_date: Date.new(2026, 6, 19)) }
  let!(:report) { raw_certified_report!(company: company, project: project, actor: actor, pay_period: period) }

  def refused(pattern = /certified_report|violates/)
    expect { ApplicationRecord.transaction(requires_new: true) { yield } }.to raise_error(ActiveRecord::StatementInvalid, pattern)
  end

  def sql(statement)
    ApplicationRecord.connection.execute(statement)
  end

  # CP-1.7: ready_for_signature -> signed needs the report's signature row.
  def sign_with_signature!(subject)
    raw_signature!(report: subject, official: CertifiedPayrollCertifyingOfficial.active.find_by(company_id: company.id, user_id: actor.id) ||
      designate_official!(company, actor))
    subject.update!(status: "signed")
  end

  it "never deletes or truncates a report" do
    # CP-1.8a: the retention lock decides a delete (held while the project has no completion date).
    refused(/certified_retention_locked/) { sql("DELETE FROM certified_payroll_reports WHERE id = #{report.id}") }
    # CP-1.7's signatures reference reports, so PostgreSQL refuses the TRUNCATE before the trigger can.
    refused(/certified_report_kept|referenced in a foreign key/) { sql("TRUNCATE certified_payroll_reports") }
    expect(report.destroy).to be(false)
    expect(CertifiedPayrollReport.exists?(report.id)).to be(true)
  end

  it "starts every report as a draft" do
    refused(/certified_report_insert/) do
      raw_certified_report!(company: company, project: project, actor: actor, week: Date.new(2026, 6, 14), number: 2, status: "signed")
    end
  end

  it "keeps a report's project, number, revision and week" do
    refused(/certified_report_identity/) { sql("UPDATE certified_payroll_reports SET payroll_sequence_number = 9 WHERE id = #{report.id}") }
    refused(/certified_report_identity/) do
      sql("UPDATE certified_payroll_reports SET week_starting_on = '2026-06-14', week_ending_on = '2026-06-20' WHERE id = #{report.id}")
    end
  end

  it "allows only the listed status moves" do
    refused(/certified_report_status/) { report.update!(status: "signed") }
    refused(/certified_report_status/) { report.update!(status: "superseded") }
    report.update!(status: "ready_for_signature", ready_at: Time.current, ready_by: actor)
    report.update!(status: "draft", ready_at: nil, ready_by: nil)
    report.update!(status: "ready_for_signature", ready_at: Time.current, ready_by: actor)
    sign_with_signature!(report)
    refused(/certified_report_status/) { report.reload.update!(status: "draft") }
    report.reload.update!(status: "submitted")
    report.update!(status: "superseded")
    refused(/certified_report_status/) { report.reload.update!(status: "submitted") }
  end

  it "changes figures only on a draft" do
    report.update!(snapshot_sha256: "b" * 64, final_report: true)
    report.update!(status: "ready_for_signature", ready_at: Time.current, ready_by: actor)
    refused(/certified_report_frozen/) { report.reload.update!(snapshot_sha256: "c" * 64) }
    refused(/certified_report_frozen/) { report.reload.update!(final_report: false) }
    refused(/certified_report_frozen/) { report.reload.update!(calculation_snapshot: { "rows" => [ 1 ] }) }
    refused(/certified_report_ready/) { report.reload.update!(ready_at: 1.day.ago) }
  end

  it "keeps one live revision per number, one live report per week and one live Final report per project" do
    refused(/idx_certified_reports_live_week|duplicate/) do
      raw_certified_report!(company: company, project: project, actor: actor, number: 2)
    end
    refused(/idx_certified_reports_number_revision|duplicate/) do
      raw_certified_report!(company: company, project: project, actor: actor, week: Date.new(2026, 6, 14))
    end
    report.update!(final_report: true)
    refused(/idx_certified_reports_live_final|duplicate/) do
      raw_certified_report!(company: company, project: project, actor: actor, week: Date.new(2026, 6, 14), number: 2, final_report: true)
    end
  end

  it "accepts a revision only over the superseded revision just below it" do
    refused(/certified_report_revision/) do
      raw_certified_report!(company: company, project: project, actor: actor, revision_number: 1, supersedes_report: report,
        revision_reason: "Correction")
    end
    report.update!(status: "ready_for_signature", ready_at: Time.current, ready_by: actor)
    sign_with_signature!(report)
    report.update!(status: "superseded")
    refused(/certified_report_revision/) do
      raw_certified_report!(company: company, project: project, actor: actor, revision_number: 2, supersedes_report: report,
        revision_reason: "Skipped a number")
    end
    refused(/certified_report_revision/) do
      raw_certified_report!(company: company, project: project, actor: actor, revision_number: 1, supersedes_report: report,
        revision_reason: "Moved to another week", week: Date.new(2026, 6, 14))
    end
    refused(/certified_reports_revision_check/) do
      raw_certified_report!(company: company, project: project, actor: actor, revision_number: 1, supersedes_report: report)
    end
    revision = raw_certified_report!(company: company, project: project, actor: actor, revision_number: 1, supersedes_report: report,
      revision_reason: "Corrected paycheck")
    expect(revision.reload).to have_attributes(payroll_sequence_number: 1, revision_number: 1, status: "draft")
  end

  it "accepts a late report only after a live report of the same project with a lower number, and keeps it on revisions" do
    later = raw_certified_report!(company: company, project: project, actor: actor, week: Date.new(2026, 6, 14), number: 2)
    other = CertifiedPayrollProject.create!(company: company, code: "PROJ-B", name: "Project B", contractor_role: "prime", created_by: actor)
    elsewhere = raw_certified_report!(company: company, project: other, actor: actor, week: Date.new(2026, 6, 14), number: 1)
    refused(/certified_report_late/) do
      raw_certified_report!(company: company, project: project, actor: actor, week: Date.new(2026, 5, 31), number: 2, late_after_report: later)
    end
    refused(/certified_report_late/) do
      raw_certified_report!(company: company, project: project, actor: actor, week: Date.new(2026, 5, 31), number: 3, late_after_report: elsewhere)
    end
    late = raw_certified_report!(company: company, project: project, actor: actor, week: Date.new(2026, 5, 31), number: 3, late_after_report: later)
    refused(/certified_report_identity/) { late.update!(late_after_report_id: nil) }

    late.reload.update!(status: "ready_for_signature", ready_at: Time.current, ready_by: actor)
    sign_with_signature!(late)
    late.update!(status: "superseded")
    refused(/certified_report_revision/) do
      raw_certified_report!(company: company, project: project, actor: actor, week: Date.new(2026, 5, 31), number: 3, revision_number: 1,
        supersedes_report: late, revision_reason: "Dropped the late flag")
    end
    revision = raw_certified_report!(company: company, project: project, actor: actor, week: Date.new(2026, 5, 31), number: 3, revision_number: 1,
      supersedes_report: late, revision_reason: "Corrected", late_after_report: later)
    expect(revision.reload.late_after_report_id).to eq(later.id)
  end

  it "never makes a late report the Final report" do
    later = raw_certified_report!(company: company, project: project, actor: actor, week: Date.new(2026, 6, 14), number: 2)
    refused(/certified_reports_late_final_check/) do
      raw_certified_report!(company: company, project: project, actor: actor, week: Date.new(2026, 5, 31), number: 3, late_after_report: later,
        final_report: true)
    end
    late = raw_certified_report!(company: company, project: project, actor: actor, week: Date.new(2026, 5, 31), number: 3, late_after_report: later)
    refused(/certified_reports_late_final_check/) { late.update!(final_report: true) }
  end

  it "keeps the ready time and person set exactly when the report is past draft" do
    refused(/certified_reports_ready_pair_check/) do
      raw_certified_report!(company: company, project: project, actor: actor, week: Date.new(2026, 6, 14), number: 2,
        ready_at: Time.current, ready_by: actor)
    end
    refused(/certified_reports_ready_pair_check/) { report.update!(status: "ready_for_signature") }
    refused(/certified_reports_ready_pair_check/) { report.reload.update!(status: "ready_for_signature", ready_at: Time.current) }
    report.reload.update!(status: "ready_for_signature", ready_at: Time.current, ready_by: actor)
    refused(/certified_reports_ready_pair_check|certified_report_ready/) { report.reload.update!(status: "draft") }
    sign_with_signature!(report.reload)
    report.update!(status: "submitted")
    report.update!(status: "superseded")
    expect(report.reload).to have_attributes(status: "superseded", ready_by_user_id: actor.id)
    expect(report.ready_at).to be_present
  end

  it "ties a No Work report to no pay period and a work report to one" do
    refused(/certified_reports_pay_period_check/) do
      raw_certified_report!(company: company, project: project, actor: actor, week: Date.new(2026, 6, 14), number: 2,
        no_work_performed: true, pay_period: period, source_pay_period_ids: [ period.id ])
    end
    refused(/certified_reports_week_check/) do
      raw_certified_report!(company: company, project: project, actor: actor, week: Date.new(2026, 6, 14), number: 2,
        week_ending_on: Date.new(2026, 6, 21))
    end
  end
end
