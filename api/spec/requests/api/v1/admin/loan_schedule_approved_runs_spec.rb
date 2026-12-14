# frozen_string_literal: true

require "rails_helper"

# PR 1's freeze trigger refuses schedule-line writes on an approved run, and
# PR 2 rewrites a paycheck's lines whenever it is calculated. Every workflow
# that recalculates a paycheck on an approved run invalidates the approval
# first (LoanSchedules.release_frozen_lines!), so the lines are rebuilt and
# the run must be approved again (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §3.5).
RSpec.describe "Recalculating an approved run with scheduled loan lines", type: :request do
  before { ensure_verified_test_tax_years(2026) }

  let(:frequency) { :semimonthly }
  let(:setup) { loan_schedule_company!(frequency: frequency) }
  let(:company) { setup.first }
  let(:actor) { setup.last }
  let(:workweek) do
    CompanyWorkweek.create!(company: company, starts_on_weekday: frequency == :biweekly ? 6 : 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
      source: "operator_confirmed", confirmation_status: "confirmed", effective_on: Date.new(2023, 1, 1),
      confirmed_by: actor, confirmed_at: Time.current, notes: "Confirmed for loan schedule specs")
  end
  let(:employee) { sample_employee!(company, "Avery") }
  let(:loan) { legacy_scheduled_loan!(employee, actor: actor) }
  let(:joiner) { sample_employee!(company, "Blair") }
  let(:joiner_loan) { legacy_scheduled_loan!(joiner, actor: actor, name: "Van loan") }
  # November's second payday, approved, with the employee's scheduled line.
  # Semimonthly: Nov 15 then Nov 30. Biweekly (Saturday–Friday): Nov 13
  # then Nov 27, for payroll intake, which needs whole workweeks.
  let(:run) do
    loan
    first, second = frequency == :biweekly ? [ %w[2026-10-31 2026-11-13], %w[2026-11-14 2026-11-27] ] : [ %w[2026-11-01 2026-11-15], %w[2026-11-16 2026-11-30] ]
    commit_run!(calculate_run!(regular_run!(company, first[0], first[1], first[1], company_workweek: workweek), [ employee ]), actor)
    approve_run!(calculate_run!(regular_run!(company, second[0], second[1], second[1], company_workweek: workweek), [ employee ]), actor)
  end

  before do
    turn_on_loan_schedules!(company, actor)
    [ Api::V1::Admin::PayrollItemsController, Api::V1::Admin::TimecardsController ].each do |controller|
      allow_any_instance_of(controller).to receive(:current_company_id).and_return(company.id)
      allow_any_instance_of(controller).to receive(:current_company).and_return(company)
      allow_any_instance_of(controller).to receive(:current_user).and_return(actor)
    end
    expect(run.reload).to have_attributes(status: "approved")
    expect(schedule_line(run, loan)).to have_attributes(slot_status: "scheduled", target: 100, taken: 100)
  end

  def item_for(person)
    PayrollItem.find_by!(pay_period_id: run.id, employee_id: person.id)
  end

  # The approval is gone and the lines were rebuilt on the draft run.
  def expect_released(loan_line_for: loan)
    run.reload
    expect(run.status).to be_in(%w[draft calculated])
    expect(run.approved_at).to be_nil
    expect(run.unapproved_at).to be_present
    expect(schedule_line(run, loan_line_for)).to have_attributes(slot_status: "scheduled", target: 100)
  end

  describe "PayrollItemsController" do
    it "create with auto_calculate adds a paycheck with its own line" do
      joiner_loan
      post "/api/v1/admin/pay_periods/#{run.id}/payroll_items",
        params: { employee_id: joiner.id, auto_calculate: true, payroll_item: { hours_worked: 80 } }, as: :json

      expect(response).to have_http_status(:created), response.body
      expect_released(loan_line_for: joiner_loan)
      expect(loan_row(run, joiner, joiner_loan)).to eq(100)
    end

    it "update with auto_calculate rebuilds the paycheck's line" do
      patch "/api/v1/admin/pay_periods/#{run.id}/payroll_items/#{item_for(employee).id}",
        params: { auto_calculate: true, payroll_item: { hours_worked: 72 } }, as: :json

      expect(response).to have_http_status(:ok), response.body
      expect_released
      expect(item_for(employee).hours_worked).to eq(72)
    end

    it "recalculate rebuilds the paycheck's line" do
      post "/api/v1/admin/pay_periods/#{run.id}/payroll_items/#{item_for(employee).id}/recalculate", as: :json

      expect(response).to have_http_status(:ok), response.body
      expect_released
    end
  end

  describe "TimecardsController#apply_to_payroll" do
    it "applies reviewed hours as a new paycheck with its line" do
      joiner_loan
      timecard = Timecard.create!(company: company, pay_period: run, employee_name: joiner.full_name, ocr_status: "reviewed",
        reviewed_by_name: "Admin", reviewed_at: Time.current, period_start: run.start_date, period_end: run.end_date)
      PunchEntry.create!(timecard: timecard, card_day: 1, date: run.start_date, clock_in: "08:00", clock_out: "16:00",
        confidence: 0.95, review_state: "approved", reviewed_by_name: "Admin")

      post "/api/v1/admin/timecards/#{timecard.id}/apply_to_payroll", params: { pay_period_id: run.id, employee_id: joiner.id }

      expect(response).to have_http_status(:ok), response.body
      expect_released(loan_line_for: joiner_loan)
      expect(timecard.reload.applied_payroll_item_id).to eq(item_for(joiner).id)
    end
  end

  describe PayrollImport::ImportService do
    it "apply! outside the imports controller adds a paycheck with its line" do
      joiner_loan
      result = described_class.new(run.reload, actor: actor).apply!(
        matched: [ { employee_id: joiner.id, regular_hours: 72, overtime_hours: 0, total_tips: 0 } ]
      )

      expect(result[:errors]).to be_empty
      expect_released(loan_line_for: joiner_loan)
    end

    it "restore_without_hours! adds a worker back with a line" do
      joiner_loan
      described_class.new(run.reload, actor: actor).restore_without_hours!(
        employee: joiner, row: { employee_id: joiner.id, total_tips: 0 }, tips_paid_out_from_tips: false
      )

      run.reload
      expect(run.status).to be_in(%w[draft calculated])
      expect(run.approved_at).to be_nil
      expect(schedule_line(run, joiner_loan)).to be_present
    end
  end

  describe PayrollIntake::ApplyService do
    let(:frequency) { :biweekly }

    def session_for(source_type)
      create(:payroll_intake_session, company: company, pay_period: run, status: "previewed", source_type: source_type,
        evidence_snapshot: {
          "workweek" => PayrollIntake::WorkweekEvidence.new(pay_period: run).capture!,
          "source_period" => { "start_date" => run.start_date.iso8601, "end_date" => run.end_date.iso8601 }
        })
    end

    it "call applies an intake row as a new paycheck with its line" do
      joiner_loan
      session = session_for("spike_email")
      row = create(:payroll_intake_row, payroll_intake_session: session, employee: joiner, regular_hours: 72,
        week1_hours: 36, week2_hours: 36, reported_tips: 0, tips_paid_out: 0, week1_tips: 0, week2_tips: 0)

      result = described_class.new(session: session, actor: actor,
        row_overrides: [ { id: row.id, employee_id: joiner.id, disposition: "included" } ]).call

      expect(result[:errors]).to be_empty
      expect_released(loan_line_for: joiner_loan)
    end

    it "apply_reviewed_import! applies a reviewed package as a new paycheck with its line" do
      joiner_loan
      session = session_for("mosa_revel")
      import_record = PayrollImportRecord.create!(pay_period: run, status: "previewed")
      plan = instance_double(PayrollIntake::DispositionPlan, decisions: [])

      result = described_class.new(session: session, actor: actor)
        .apply_reviewed_import!(import_record: import_record, disposition_plan: plan, tips_paid_out_from_tips: false,
          matched_data: [ { employee_id: joiner.id, regular_hours: 72, overtime_hours: 0, total_tips: 0 } ])

      expect(result).to include(applied: true)
      expect(result.dig(:results, :errors)).to be_empty
      expect_released(loan_line_for: joiner_loan)
    end
  end

  describe "LoanSchedules.release_frozen_lines!" do
    it "leaves an approved run alone for a company with the switch off and no lines (switch-off order unchanged)" do
      other, other_actor = loan_schedule_company!
      worker = sample_employee!(other, "Casey")
      approved = approve_run!(calculate_run!(regular_run!(other, "2026-11-16", "2026-11-30", "2026-11-30"), [ worker ]), other_actor)

      LoanSchedules.release_frozen_lines!(approved, reason: "Synthetic check")
      expect(approved.reload).to have_attributes(status: "approved", unapproved_at: nil)
    end

    it "invalidates an approved run that still has lines after the switch went off" do
      CompanyModuleSwitch.where(company_id: company.id).update_all(turned_off_at: Time.current, turned_off_by_id: actor.id,
        off_reason: "Synthetic switch off")
      expect(LoanSchedules.activation_for(company.reload)).to be_nil

      LoanSchedules.release_frozen_lines!(run, reason: "Synthetic check")
      expect(run.reload).to have_attributes(status: "draft", approved_at: nil)
    end
  end
end
