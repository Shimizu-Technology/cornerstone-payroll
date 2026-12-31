# frozen_string_literal: true

require "rails_helper"

# LoanSchedules.release_frozen_lines! invalidates an approved run so a
# workflow can rebuild its scheduled loan lines (design doc §3.5). It
# must act only when a paycheck is really about to be rebuilt, never on a run
# that was committed meanwhile, and never through a stale copy of the run.
# Each example below failed before the fix (PR #1128 review, round 2).
RSpec.describe "Releasing an approved run's frozen loan lines", type: :request do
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
  let(:dates) do
    frequency == :biweekly ? [ %w[2026-10-31 2026-11-13], %w[2026-11-14 2026-11-27] ] : [ %w[2026-11-01 2026-11-15], %w[2026-11-16 2026-11-30] ]
  end
  # November's first payday, committed, so the second carries the scheduled line.
  let(:first_run) do
    loan
    first = dates.first
    commit_run!(calculate_run!(regular_run!(company, first[0], first[1], first[1], company_workweek: workweek), [ employee ]), actor)
  end
  let(:second_run) do
    first_run
    second = dates.last
    regular_run!(company, second[0], second[1], second[1], company_workweek: workweek)
  end
  # November's second payday, approved, with the employee's scheduled line.
  let(:run) { approve_run!(calculate_run!(second_run, [ employee ]), actor) }

  before do
    turn_on_loan_schedules!(company, actor)
    [ Api::V1::Admin::PayrollItemsController, Api::V1::Admin::TimecardsController ].each do |controller|
      allow_any_instance_of(controller).to receive(:current_company_id).and_return(company.id)
      allow_any_instance_of(controller).to receive(:current_company).and_return(company)
      allow_any_instance_of(controller).to receive(:current_user).and_return(actor)
    end
  end

  def item_for(person)
    PayrollItem.find_by!(pay_period_id: run.id, employee_id: person.id)
  end

  def expect_still_approved
    run.reload
    expect(run).to have_attributes(status: "approved", unapproved_at: nil)
    expect(run.approved_at).to be_present
    expect(schedule_line(run, loan)).to have_attributes(slot_status: "scheduled", target: 100, taken: 100)
  end

  def reviewed_timecard(person)
    timecard = Timecard.create!(company: company, pay_period: run, employee_name: person.full_name, ocr_status: "reviewed",
      reviewed_by_name: "Admin", reviewed_at: Time.current, period_start: run.start_date, period_end: run.end_date)
    PunchEntry.create!(timecard: timecard, card_day: 1, date: run.start_date, clock_in: "08:00", clock_out: "16:00",
      confidence: 0.95, review_state: "approved", reviewed_by_name: "Admin")
    timecard
  end

  describe "LoanSchedules.release_frozen_lines! (blocker)" do
    it "leaves a run committed while it waited alone instead of turning it back into a draft" do
      stale = PayPeriod.find(run.id)
      committed_meanwhile = false
      # The window between the status check and the invalidation: another
      # request commits the run.
      allow(LoanSchedules).to receive(:activation_for).and_wrap_original do |original, *args|
        unless committed_meanwhile
          committed_meanwhile = true
          commit_run!(PayPeriod.find(run.id), actor)
        end
        original.call(*args)
      end

      expect(LoanSchedules.release_frozen_lines!(stale, reason: "Synthetic race")).to be(false)
      expect(committed_meanwhile).to be(true)
      expect(run.reload).to have_attributes(status: "committed")
      expect(run.committed_at).to be_present
      expect(stale).to have_attributes(status: "committed")
    end

    it "releases a run approved after the caller loaded it as a draft" do
      stale_draft = PayPeriod.find(second_run.id)
      approve_run!(calculate_run!(PayPeriod.find(second_run.id), [ employee ]), actor)

      expect(LoanSchedules.release_frozen_lines!(stale_draft, reason: "Synthetic stale draft")).to be(true)
      second_run.reload
      expect(second_run).to have_attributes(status: "draft", approved_at: nil)
      expect(second_run.unapproved_at).to be_present
      expect(stale_draft).to have_attributes(status: "draft", unapproved_at: second_run.unapproved_at)
    end

    it "keeps the approval history of a run approved after the caller loaded it as calculated" do
      calculated = calculate_run!(second_run, [ employee ])
      stale_calculated = PayPeriod.find(calculated.id)
      expect(stale_calculated).to have_attributes(status: "calculated", approved_at: nil)
      approve_run!(PayPeriod.find(calculated.id), actor)

      LoanSchedules.release_frozen_lines!(stale_calculated, reason: "Synthetic stale calculated")
      calculated.reload
      expect(calculated).to have_attributes(status: "draft", approved_at: nil)
      expect(calculated.unapproved_at).to be_present
      expect(calculated.deletable_unapproved_run?).to be(false)
    end

    it "leaves a training baseline alone" do
      # A copied baseline run can't be edited (PayPeriod#can_edit?); its
      # lineage columns are out of scope here, so only the role is stubbed.
      allow(run).to receive(:training_baseline?).and_return(true)

      expect(LoanSchedules.release_frozen_lines!(run, reason: "Synthetic baseline")).to be(false)
      expect(PayPeriod.find(run.id)).to have_attributes(status: "approved", unapproved_at: nil)
    end

    it "restores the approval and reloads the caller's record when the caller rolls back" do
      run
      PayPeriod.transaction(requires_new: true) do
        expect(LoanSchedules.release_frozen_lines!(run, reason: "Synthetic rollback")).to be(true)
        expect(run.status).to eq("draft")
        raise ActiveRecord::Rollback
      end

      expect(run).to have_attributes(status: "approved", unapproved_at: nil)
      expect(run.changed?).to be(false)
      expect_still_approved
    end
  end

  describe "PayPeriod#invalidate_calculation! (blocker)" do
    it "refuses a committed run" do
      expect { first_run.invalidate_calculation!(reason: "Synthetic") }.to raise_error(PayPeriod::FinalizedRunError)
      expect(first_run.reload).to have_attributes(status: "committed")
    end

    it "refuses a stale copy of a run committed since it was loaded" do
      stale = PayPeriod.find(run.id)
      commit_run!(PayPeriod.find(run.id), actor)

      expect { stale.invalidate_calculation!(reason: "Synthetic") }.to raise_error(PayPeriod::FinalizedRunError)
      expect(run.reload).to have_attributes(status: "committed")
      expect(run.committed_at).to be_present
    end
  end

  describe PayrollIntake::ApplyService do
    let(:frequency) { :biweekly }

    def session_for(source_type = "spike_email")
      create(:payroll_intake_session, company: company, pay_period: run, status: "previewed", source_type: source_type,
        evidence_snapshot: {
          "workweek" => PayrollIntake::WorkweekEvidence.new(pay_period: run).capture!,
          "source_period" => { "start_date" => run.start_date.iso8601, "end_date" => run.end_date.iso8601 }
        })
    end

    def intake_row(session, person)
      create(:payroll_intake_row, payroll_intake_session: session, employee: person, regular_hours: 72,
        week1_hours: 36, week2_hours: 36, reported_tips: 0, tips_paid_out: 0, week1_tips: 0, week2_tips: 0)
    end

    it "keeps the approval when a row error rolls the apply back" do
      session = session_for
      PayPeriodExcludedEmployee.create!(pay_period: run, employee: joiner, excluded_by: actor, reason: "On leave")
      row = intake_row(session, joiner)

      result = described_class.new(session: session, actor: actor,
        row_overrides: [ { id: row.id, employee_id: joiner.id, disposition: "included" } ]).call

      expect(result[:errors]).not_to be_empty
      expect(session.reload.status).to eq("previewed")
      expect_still_approved
    end

    it "keeps the approval, in the row and the service's record, when a later row's error rolls back a built one" do
      joiner_loan
      third = sample_employee!(company, "Casey")
      session = session_for
      built = intake_row(session, joiner)
      PayPeriodExcludedEmployee.create!(pay_period: run, employee: third, excluded_by: actor, reason: "On leave")
      refused = intake_row(session, third)

      service = described_class.new(session: session, actor: actor, row_overrides: [
        { id: built.id, employee_id: joiner.id, disposition: "included" },
        { id: refused.id, employee_id: third.id, disposition: "included" }
      ])
      result = service.call

      expect(result[:errors].map { |error| error[:row_id] }).to eq([ refused.id ])
      expect(PayrollItem.where(pay_period_id: run.id, employee_id: joiner.id)).to be_empty
      expect(service.send(:pay_period)).to have_attributes(status: "approved", unapproved_at: nil)
      expect_still_approved
    end

    it "keeps the approval when every row is skipped" do
      session = session_for
      row = intake_row(session, joiner)

      result = described_class.new(session: session, actor: actor,
        row_overrides: [ { id: row.id, employee_id: joiner.id, disposition: "excluded", disposition_reason: "Not working this period" } ]).call

      expect(result[:applied]).to be_empty
      expect(result[:errors]).to be_empty
      expect_still_approved
    end

    it "keeps the approval when a reviewed import skips every row" do
      session = session_for("mosa_revel")
      PayPeriodExcludedEmployee.create!(pay_period: run, employee: joiner, excluded_by: actor, reason: "On leave")
      import_record = PayrollImportRecord.create!(pay_period: run, status: "previewed")
      plan = instance_double(PayrollIntake::DispositionPlan, decisions: [])

      result = described_class.new(session: session, actor: actor)
        .apply_reviewed_import!(import_record: import_record, disposition_plan: plan, tips_paid_out_from_tips: false,
          matched_data: [ { employee_id: joiner.id, regular_hours: 72, overtime_hours: 0, total_tips: 0 } ])

      expect(result.dig(:results, :success)).to be_empty
      expect(result.dig(:results, :errors)).to be_empty
      expect_still_approved
    end

    # Review round 3: the service's copy of the run passed the first check,
    # then the run was committed before the apply took its lock.
    it "refuses a reviewed import onto a run committed after the service loaded it" do
      session = session_for("mosa_revel")
      import_record = PayrollImportRecord.create!(pay_period: run, status: "previewed")
      plan = instance_double(PayrollIntake::DispositionPlan, decisions: [])
      service = described_class.new(session: session, actor: actor)
      commit_run!(PayPeriod.find(run.id), actor)

      expect {
        service.apply_reviewed_import!(import_record: import_record, disposition_plan: plan,
          tips_paid_out_from_tips: false, matched_data: [])
      }.to raise_error(ArgumentError, /non-editable pay period/)
      expect(run.reload).to have_attributes(status: "committed")
      expect(run.committed_at).to be_present
      expect(import_record.reload.status).to eq("previewed")
      expect(session.reload.status).to eq("previewed")
    end
  end

  describe "TimecardsController#apply_to_payroll" do
    it "keeps the approval when the employee is excluded (422)" do
      PayPeriodExcludedEmployee.create!(pay_period: run, employee: joiner, excluded_by: actor, reason: "On leave")
      timecard = reviewed_timecard(joiner)

      post "/api/v1/admin/timecards/#{timecard.id}/apply_to_payroll", params: { pay_period_id: run.id, employee_id: joiner.id }

      expect(response).to have_http_status(:unprocessable_entity)
      expect_still_approved
    end

    it "keeps the approval when staff keep the saved hours, and records that choice" do
      item_for(employee).update_columns(hours_source_key: "manual")
      timecard = reviewed_timecard(employee)

      post "/api/v1/admin/timecards/#{timecard.id}/apply_to_payroll", params: { pay_period_id: run.id, employee_id: employee.id }
      expect(response).to have_http_status(:conflict)
      token = response.parsed_body.dig("hours_source_conflict", "token")
      expect_still_approved

      post "/api/v1/admin/timecards/#{timecard.id}/apply_to_payroll",
        params: { pay_period_id: run.id, employee_id: employee.id,
                  hours_source_choices: { employee.id.to_s => { choice: "keep", token: token } } }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq("kept_saved_hours" => true)
      expect_still_approved
      expect(AuditLog.where(action: "payroll_hours.choose_source", record_id: item_for(employee).id).pluck(:metadata))
        .to contain_exactly(include("choice" => "keep"))
    end
  end

  describe PayrollImport::ImportService do
    it "apply! keeps the approval when every row is excluded" do
      PayPeriodExcludedEmployee.create!(pay_period: run, employee: joiner, excluded_by: actor, reason: "On leave")

      result = described_class.new(run.reload, actor: actor).apply!(
        matched: [ { employee_id: joiner.id, regular_hours: 72, overtime_hours: 0, total_tips: 0 } ]
      )

      expect(result[:success]).to be_empty
      expect(result[:errors]).to be_empty
      expect_still_approved
    end

    it "restore_without_hours! keeps the approval when the worker already has a row" do
      expect {
        described_class.new(run.reload, actor: actor).restore_without_hours!(
          employee: employee, row: { employee_id: employee.id, total_tips: 0 }, tips_paid_out_from_tips: false
        )
      }.to raise_error(ArgumentError, /already has a payroll row/)

      expect_still_approved
    end

    # change_client_hours_only!: a client's vacation goes on or comes off a
    # paycheck without its worked hours being imported (CALCULATION_DESIGN.md §2.1).
    describe "a change to a client's paid time off alone" do
      let(:leave_row) do
        { employee_id: employee.id, client_paid_leave_submission: { submission_id: 1, revision: 1 },
          client_paid_leave: [ { change_index: 0, hours: "8.0", employee_wage_rate_id: nil, label: "Regular pay rate", rate: "25.0" } ] }
      end

      # The company lock, the release and the paycheck write, in the order they ran.
      def order_of_writes
        steps = []
        watch = lambda do |*, payload|
          sql = payload[:sql].to_s
          steps << :company_locked if sql.match?(/FROM "companies".*FOR UPDATE/m)
          steps << :paycheck_written if sql.match?(/\AUPDATE "payroll_items"/)
        end
        allow(PayrollFrozenLines).to receive(:release!).and_wrap_original { |original, *args, **options| original.call(*args, **options).tap { |released| steps << :released if released } }
        ActiveSupport::Notifications.subscribed(watch, "sql.active_record") { yield }
        steps.uniq
      end

      def apply!(row, **options)
        result = described_class.new(run.reload, actor: actor, **options).apply!(matched: [ row ], force_overwrite: true)
        expect(result[:errors]).to eq([])
      end

      it "locks the company, releases the approval, then rebuilds the paycheck and its loan line" do
        run
        steps = order_of_writes { apply!(leave_row.merge(client_paid_leave_only: true)) }

        expect(steps).to eq(%i[company_locked released paycheck_written])
        expect(run.reload).to have_attributes(status: "calculated", approved_at: nil)
        expect(run.unapproved_at).to be_present
        # 80 hours and 8 of vacation at $25; the $100 loan payment once.
        expect(item_for(employee)).to have_attributes(pto_hours: 8, gross_pay: 2200)
        expect(schedule_line(run, loan)).to have_attributes(slot_status: "scheduled", target: 100, taken: 100)
        expect(approve_run!(run, actor)).to have_attributes(status: "approved")
      end

      it "does the same when staff keep the saved worked hours" do
        item_for(employee).update_columns(hours_source_key: "timecard_ocr")
        write = HoursSources::Write.new(actor: actor)
        allow(write).to receive(:accept?).and_return(false)
        steps = order_of_writes { apply!(leave_row.merge(regular_hours: 40, overtime_hours: 0), source: "mosa_revel", hours_write: write) }

        expect(steps).to eq(%i[company_locked released paycheck_written])
        expect(item_for(employee)).to have_attributes(hours_worked: 80, pto_hours: 8, gross_pay: 2200)
        expect(schedule_line(run, loan)).to have_attributes(taken: 100)
      end

      it "keeps the approval when the hours are refused" do
        item_for(employee).update_columns(pto_hours: 4)
        expect { apply!(leave_row.merge(client_paid_leave_only: true)) }.to raise_error(ArgumentError, /already has 4 hours of paid time off/)
        expect_still_approved
      end
    end
  end

  # Gemini's positive checks (R7, R8): these held before the fix and must keep holding.
  describe "PayrollItemsController" do
    it "rolls back the release when recalculation is refused (422)" do
      item_for(employee).update_columns(named_loan_payments: { loan.id.to_s => "500.00" })

      post "/api/v1/admin/pay_periods/#{run.id}/payroll_items/#{item_for(employee).id}/recalculate", as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect_still_approved
    end

    it "freezes the rebuilt lines again once the run is re-approved" do
      joiner_loan
      post "/api/v1/admin/pay_periods/#{run.id}/payroll_items",
        params: { employee_id: joiner.id, auto_calculate: true, payroll_item: { hours_worked: 80 } }, as: :json
      expect(response).to have_http_status(:created), response.body
      expect(run.reload.status).to eq("draft")

      approve_run!(calculate_run!(run, [ employee, joiner ]), actor)
      expect(schedule_line(run, joiner_loan)).to have_attributes(slot_status: "scheduled", target: 100, taken: 100)
      expect { item_for(joiner).calculate! }.to raise_error(/Unapprove this payroll before recalculating it/)
    end
  end
end
