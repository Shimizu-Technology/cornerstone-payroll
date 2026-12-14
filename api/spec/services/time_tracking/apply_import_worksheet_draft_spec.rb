# frozen_string_literal: true

require "rails_helper"

RSpec.describe TimeTracking::ApplyImportService, "B-06 worksheet drafts" do
  let(:company) { create(:company) }
  let(:user) { create(:user, company: company, organization: company.organization, role: "admin") }
  let(:employee) { create(:employee, company: company, department: create(:department, company: company)) }
  let(:other) { create(:employee, company: company) }
  let(:pay_period) { create(:pay_period, company: company) }
  let(:source) do
    TimeTrackingSource.create!(company: company, name: "Clock", source_type: "custom",
      base_url: "https://clock.example.com", shared_secret: "secret")
  end
  let(:mappings) do
    [ { source_user_id: "source-1", employee_id: employee.id,
        wage_rate_mappings: [ { source_category_id: "regular", employee_wage_rate_id: nil } ] } ]
  end

  def previewed_import
    workweek = CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
      source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: user, confirmed_at: Time.current,
      notes: "Confirmed for worksheet draft tests", effective_on: pay_period.start_date)
    pay_period.update!(company_workweek: workweek)
    TimeTrackingImport.create!(pay_period: pay_period, time_tracking_source: source, start_date: pay_period.start_date,
      end_date: pay_period.end_date, fetch_start_date: pay_period.start_date, fetch_end_date: pay_period.end_date,
      source_payload_hash: Digest::SHA256.hexdigest("payload"),
      processed_payload: {
        "schema_version" => "1.0", "validation_version" => "time_summary_v1",
        "start_date" => pay_period.start_date.iso8601, "end_date" => pay_period.end_date.iso8601,
        "legal_workweek" => { "company_workweek_id" => workweek.id, "starts_on_weekday" => 0, "starts_at_minutes" => 0,
          "timezone" => "Pacific/Guam" },
        "rows" => [ { "source_user_id" => "source-1", "source_email" => "worker@example.com", "source_display_name" => "Worker One",
          "employee_id" => employee.id, "regular_hours" => 72.0, "overtime_hours" => 0.0,
          "categories" => [ { "source_category_id" => "regular", "name" => "Regular", "regular_hours" => 72.0,
            "overtime_hours" => 0.0, "total_hours" => 72.0 } ], "warnings" => [] } ]
      })
  end

  def draft!
    PayPeriodWorksheetDraft.create!(pay_period: pay_period, company: company, lock_version: 4,
      payload: { "employees" => { employee.id.to_s => { "hours" => { "regular" => 10 }, "bonus" => 5 },
        other.id.to_s => { "tips_paid_out" => 3 } }, "additional_employee_ids" => [] })
  end

  def apply(import, **options)
    described_class.new(import: import, mappings: mappings, applied_by: user, **options).call
  end

  def expectation(**values)
    PayPeriodWorksheetDrafts::Expectation.new(lock_version_given: true, lock_version: 4, revision_given: true,
      revision: 0, confirm_overlap: false, **values)
  end

  def draft = PayPeriodWorksheetDraft.find_by(pay_period_id: pay_period.id)

  context "when payroll.firm_ops is on" do
    before { CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: user) }

    it "prompts staff before replacing draft hours, then clears only the overlapping field" do
      draft!
      import = previewed_import
      hours_write = HoursSources::Write.new(actor: user)

      expect { apply(import, hours_write: hours_write, worksheet_expectation: expectation) }
        .to raise_error(PayPeriodWorksheetDrafts::Overlap) { |error| expect(error.details[:overlapping].map { |row| row[:fields] }).to eq([ [ "hours" ] ]) }
      expect(import.reload.status).to eq("previewed")
      expect(pay_period.payroll_items).to be_empty

      results = apply(import, hours_write: hours_write, worksheet_expectation: expectation(confirm_overlap: true))
      expect(results[:applied].map { |row| row[:employee_id] }).to eq([ employee.id ])
      expect(draft.payload["employees"]).to eq(employee.id.to_s => { "bonus" => 5 }, other.id.to_s => { "tips_paid_out" => 3 })
      expect(draft.lock_version).to eq(5)
      expect(pay_period.reload.worksheet_revision).to eq(1)
    end

    it "lets the automated late-hours path confirm against the state it locked" do
      draft!
      apply(previewed_import)

      expect(draft.payload["employees"]).to eq(employee.id.to_s => { "bonus" => 5 }, other.id.to_s => { "tips_paid_out" => 3 })
      expect(pay_period.reload.worksheet_revision).to eq(1)
    end
  end

  it "clears the stale draft and bumps the revision without prompting when payroll.firm_ops is off" do
    draft!
    apply(previewed_import, hours_write: HoursSources::Write.new(actor: user), worksheet_expectation: expectation(revision: 9))

    expect(draft).to be_nil
    expect(pay_period.reload.worksheet_revision).to eq(1)
  end
end
