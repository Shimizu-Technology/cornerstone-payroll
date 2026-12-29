# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollSubmissions::FileStatus do
  let(:company) { create(:company) }
  let(:actor) { create(:user, company:) }
  let(:dates) { { start_date: "2026-12-01", end_date: "2026-12-14", pay_date: "2026-12-18" } }
  let(:run) { create(:pay_period, company:, **dates) }
  let(:period) { PayrollSubmissionPeriod.create!(company:, pay_period: run, source: "pay_period", **dates) }

  def submit
    period.submissions.create!(company:, revision: 1, submitted_at: Time.current,
      content_fingerprint: "synthetic-content", request_fingerprint: "synthetic-request")
  end

  it "only counts an applied import for the displayed live run" do
    revision = submit
    import = PayrollImportRecord.create!(pay_period: run, status: "applied")
    PayrollSubmissionImport.create!(payroll_submission: revision, current_submission: revision, payroll_import: import,
      source_route: "portal", selected_by: actor, applied_at: Time.current)
    another_run = create(:pay_period, company:, **dates)
    statuses = described_class.new([ period ])
    expect(statuses.for(period, pay_period_id: run.id)).to eq("used")
    expect(statuses.for(period, pay_period_id: another_run.id)).to eq("waiting")
    expect(statuses.for(period, pay_period_id: nil)).to eq("used")
  end
end
