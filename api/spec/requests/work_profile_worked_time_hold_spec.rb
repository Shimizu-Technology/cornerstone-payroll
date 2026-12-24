# frozen_string_literal: true

require "rails_helper"

# The open-period holds, read the way payroll reads them:
# - the days the hours worksheet prices (those NativeDayProjection emits)
#   must each pass its hourly_pay_basis? check on that day's compensation
#   and profile, share one pay basis, and match the pay type NativePayApply
#   pays at the period end;
# - the salary rule reads the period-end compensation and the period's
#   pinned workweek, as salary time allocation does.
# Each case goes through the Work profiles page and go-live readiness.
RSpec.describe "Work profile holds inside the open pay period", type: :request do
  include NativeTimePayFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { native_pay_company!(organization: organization) }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin") }
  let(:blocker) { "Confirm every active worker's work profile from the go-live date on the Work profiles page" }

  around { |example| travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 24, 10)) { example.run } }

  before do
    allow_any_instance_of(Api::V1::Admin::EmployeeWorkProfileReviewsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::EmployeeWorkProfileReviewsController).to receive(:current_user).and_return(admin)
  end

  def go_live_review!
    TenantScope.as_system(reason: "Work profile hold spec") do
      PayrollGoLiveReview.create!(
        company: company, source_company: create(:company, organization: organization),
        historical_import_batch: create(:historical_import_batch, company: company, status: "locked"),
        effective_on: Date.new(2026, 10, 1), plan_digest: "d" * 64, status: "setup_applied", setup_applied_at: Time.current,
        attestations: {}, validation_errors: []
      )
    end
  end

  # Dec 16-29, a parallel run, the go-live's open pay period. The YTD bridge
  # isn't what this checks.
  def open_period!(**attributes)
    TenantScope.with_company(company.id) do
      build(:pay_period, company: company, start_date: Date.new(2026, 12, 16), end_date: Date.new(2026, 12, 29),
        pay_date: Date.new(2027, 1, 2), status: "draft", parallel_run: true, **attributes).tap { |period| period.save!(validate: false) }
    end
  end

  def row_for(employee)
    get "/api/v1/admin/employee_work_profile_reviews"
    expect(response).to have_http_status(:ok)
    response.parsed_body.dig("data", "rows").find { |row| row["employee_id"] == employee.id }
  end

  def gaps(review)
    PayrollGoLiveReadiness.new(review.reload).facts.fetch("work_profile_gaps")
  end

  describe "an hourly profile ending Sat Dec 19 and a contractor profile from Sun Dec 20" do
    let(:setup) { native_pay_setup!(company, admin) }
    let!(:review) { go_live_review! }
    let!(:worker) do
      employee = native_pay_employee!(company, admin, setup[:group], first_name: "Cato")
      TenantScope.with_company(company.id) do
        # A contractor paid by the hour, in the record and its compensation
        # history (what NativePayApply reads at the period end).
        employee.update_columns(employment_type: "contractor", contractor_pay_type: "hourly")
        EmployeeCompensationChange.where(employee_id: employee.id).update_all(employment_type: "contractor", contractor_pay_type: "hourly")
        employee.employee_work_profiles.find_by!(ends_on: nil).update_columns(ends_on: Date.new(2026, 12, 19))
        EmployeeWorkProfile.create!(company: company, employee: employee.reload, effective_on: Date.new(2026, 12, 20),
          pay_basis: "contractor", overtime_status: "nonexempt", timekeeping_mode: "manual", source: "operator_confirmed",
          confirmation_status: "confirmed", confirmed_by: admin, confirmed_at: Time.current)
      end
      open_period!
      employee
    end

    def worked!(*dates)
      dates.map { |date| native_pay_shift!(company: company, employee: worker, activation: setup[:activation], work_date: date) }
    end

    def guam(date, hour)
      Time.find_zone!("Pacific/Guam").local(date.year, date.month, date.day, hour)
    end

    # A completed shift from `in_at` to `out_at` (Guam times).
    def clocked!(in_at, out_at)
      TenantScope.with_company(company.id) do
        subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: worker.id)
        in_date = in_at.to_date
        TimekeepingShift.create!(company: company, clock_subject: subject, module_switch: setup[:activation], status: "completed",
          entry_source: "phone", timezone: "Pacific/Guam", clocked_in_at: in_at.utc, clocked_out_at: out_at.utc,
          clock_in_work_date: in_date, clock_out_work_date: out_at.to_date, workweek_started_on: in_date - in_date.wday.days,
          paid_break_seconds: 0, unpaid_break_seconds: 0, worked_seconds: (out_at - in_at).to_i)
      end
    end

    # A denial covering the shift's evidence as it stands now.
    def deny!(shift)
      TenantScope.with_company(company.id) do
        snapshot = Timekeeping::ShiftReview.new.material_snapshot_for_shift(company: company, shift: shift, now: Time.current)
        TimekeepingShiftReviewDecision.create!(company: company, clock_subject: shift.clock_subject, employee_id: worker.id,
          shift: shift, module_switch: setup[:activation], review_group: setup[:group], actor_user: admin, decision_number: 1,
          target_source_revision: 0, review_status: "denied", overtime_authorization_status: "not_applicable",
          compensable_worked_seconds: 0, reason: "Not worked", action_key: "deny-#{shift.id}", request_fingerprint: SecureRandom.hex(32),
          decided_at: Time.current, metadata: { "material_evidence_fingerprint" => snapshot[:material_evidence_fingerprint] })
      end
    end

    def expect_held(bases)
      row = row_for(worker)
      expect(row).to include("status" => "needs_confirmation", "fixable" => false)
      expect(row["status_reason"]).to match(/can't calculate #{bases} time across that change/)
      expect(gaps(review)).to eq(1)
    end

    def expect_payable
      expect(row_for(worker)).to include("status" => "confirmed")
      expect(gaps(review)).to eq(0)
    end

    # NativePayApply pays the period-end pay type (contractor) and refuses
    # hourly time as pay_basis_changed.
    it "holds the worker when every clocked day is hourly time (only Thu Dec 17)" do
      worked!(Date.new(2026, 12, 17))

      expect_held("hourly and contractor")
    end

    it "holds the worker when the clocked day falls under a salary profile" do
      TenantScope.with_company(company.id) do
        worker.employee_work_profiles.find_by!(ends_on: Date.new(2026, 12, 19))
          .update_columns(pay_basis: "salary", overtime_status: "exempt", exemption_category: "administrative")
      end
      worked!(Date.new(2026, 12, 17))

      expect_held("salary and contractor")
    end

    it "reads only workweeks with a clocked day in the period (Mon Dec 14 belongs to the previous period)" do
      worked!(Date.new(2026, 12, 14), Date.new(2026, 12, 21))

      expect_payable
    end

    it "doesn't count a shift whose current decision is a denial" do
      denied, = worked!(Date.new(2026, 12, 17), Date.new(2026, 12, 21))
      deny!(denied)

      expect_payable
    end

    it "still counts a denial the shift's evidence has moved past" do
      denied, = worked!(Date.new(2026, 12, 17), Date.new(2026, 12, 21))
      deny!(denied)
      # The work profile on the clock-in day is part of the denial's evidence.
      TenantScope.with_company(company.id) do
        worker.employee_work_profiles.find_by!(ends_on: Date.new(2026, 12, 19)).update_columns(standard_weekly_hours: 30)
      end

      expect_held("hourly and contractor")
    end

    it "counts a day a current native_clock record covers, even with no shift on it" do
      TenantScope.with_company(company.id) do
        DailyTimeRecord.create!(company: company, employee: worker, work_date: Date.new(2026, 12, 17),
          workweek_started_on: Date.new(2026, 12, 13), scheduled_hours: 0, actual_worked_hours: 8, source: "native_clock",
          ledger_key: "native_clock", revision: 1, projection_fingerprint: "a" * 64, projection_evidence: { "worked_seconds" => 28_800 })
      end
      worked!(Date.new(2026, 12, 21))

      expect_held("hourly and contractor")
    end

    it "checks each day's own compensation: contractor pay from Tue Dec 22, a contractor profile from Sun Dec 20" do
      TenantScope.with_company(company.id) do
        initial = EmployeeCompensationChange.find_by!(employee_id: worker.id)
        initial.update_columns(employment_type: "hourly", contractor_pay_type: nil, ends_on: Date.new(2026, 12, 21))
        EmployeeCompensationChangeService.writing_for(worker.id) do
          initial.dup.tap do |change|
            change.assign_attributes(employment_type: "contractor", contractor_pay_type: "hourly", effective_on: Date.new(2026, 12, 22), ends_on: nil)
          end.save!
        end
      end
      # Mon Dec 21 is a contractor profile day, but paid as hourly.
      worked!(Date.new(2026, 12, 21))

      expect_held("hourly and contractor")
    end

    it "doesn't count the day a shift ends on exactly at midnight" do
      # Tue Dec 15 4 PM to Wed Dec 16 midnight: all of it is Dec 15, before the period.
      clocked!(guam(Date.new(2026, 12, 15), 16), guam(Date.new(2026, 12, 16), 0))
      worked!(Date.new(2026, 12, 21))

      expect_payable
    end

    it "holds a contractor paid a flat fee, whose clocked time payroll can't price" do
      TenantScope.with_company(company.id) do
        worker.update_columns(contractor_pay_type: "flat_fee")
        EmployeeCompensationChange.where(employee_id: worker.id).update_all(contractor_pay_type: "flat_fee")
      end
      worked!(Date.new(2026, 12, 21), Date.new(2026, 12, 22))

      expect_held("contractor")
    end

    # Hired Fri Dec 18, with the hourly profile from that day: readiness asks
    # for coverage from the hire date, but the worksheet still reads Thu
    # Dec 17's time and suppresses pay for a day no profile covers.
    it "holds the worker when a priced day has no profile at all" do
      TenantScope.with_company(company.id) do
        worker.update_columns(hire_date: Date.new(2026, 12, 18))
        worker.employee_work_profiles.find_by!(ends_on: Date.new(2026, 12, 19)).update_columns(effective_on: Date.new(2026, 12, 18))
      end
      worked!(Date.new(2026, 12, 17), Date.new(2026, 12, 21))

      expect(row_for(worker)).to include("status" => "needs_confirmation", "fixable" => false)
      expect(gaps(review)).to eq(1)
    end

    it "doesn't hold the worker when every clocked day is contractor time (shifts only from Dec 21)" do
      worked!(Date.new(2026, 12, 21), Date.new(2026, 12, 22))

      expect(row_for(worker)).to include("status" => "confirmed")
      expect(gaps(review)).to eq(0)
      expect(PayrollGoLiveReadiness.new(review.reload).blockers).not_to include(blocker)
    end

    it "holds the worker when clocked days fall under both the hourly and the contractor profile" do
      worked!(Date.new(2026, 12, 17), Date.new(2026, 12, 21))

      row = row_for(worker)
      expect(row).to include("status" => "needs_confirmation", "fixable" => false)
      expect(row["status_reason"]).to match(/hourly and contractor time/)
      expect(gaps(review)).to eq(1)
    end
  end

  describe "an open shift that has crossed midnight" do
    # Hourly through Dec 19, contractor Dec 20-26, hourly again from Dec 27;
    # the employee record says hourly. A shift clocked in Sat Dec 19 at 10 PM
    # and still open on Thu Dec 24 runs into the contractor week.
    let(:setup) { native_pay_setup!(company, admin) }
    let!(:review) { go_live_review! }
    let!(:worker) do
      employee = native_pay_employee!(company, admin, setup[:group], first_name: "Oren")
      TenantScope.with_company(company.id) do
        employee.employee_work_profiles.find_by!(ends_on: nil).update_columns(ends_on: Date.new(2026, 12, 19))
        build(:employee_work_profile, employee: employee, effective_on: Date.new(2026, 12, 20), ends_on: Date.new(2026, 12, 26),
          pay_basis: "contractor", overtime_status: "nonexempt", confirmed_by: admin)
          .save!(context: EmployeeWorkProfile::CLOSE_FOR_REPLACEMENT)
        create(:employee_work_profile, employee: employee, effective_on: Date.new(2026, 12, 27), confirmed_by: admin)
        in_at = Time.find_zone!("Pacific/Guam").local(2026, 12, 19, 22)
        TimekeepingShift.create!(company: company, clock_subject: TimekeepingClockSubject.find_by!(employee_id: employee.id),
          module_switch: setup[:activation], status: "working", entry_source: "phone", timezone: "Pacific/Guam",
          clocked_in_at: in_at.utc, clock_in_work_date: Date.new(2026, 12, 19), workweek_started_on: Date.new(2026, 12, 13),
          paid_break_seconds: 0, unpaid_break_seconds: 0)
      end
      open_period!
      employee
    end

    it "counts the days through today, not just the clock-in day" do
      row = row_for(worker)
      expect(row).to include("status" => "needs_confirmation", "fixable" => false)
      expect(row["status_reason"]).to match(/can't calculate hourly and contractor time/)
      expect(gaps(review)).to eq(1)
    end
  end

  # The period ends Tue Dec 29, inside the Dec 27-Jan 2 workweek. The
  # profile changes on the Sun Dec 20 boundary (hourly to hourly, new
  # standard hours), so the period's workweeks hold two profiles, and the
  # worker is paid as a contractor from Thu Dec 31. 14-hour days on Dec 27,
  # 28 and 29 are 42 hours, 2 of them overtime, by the period end.
  describe "a pay change after the period end, inside its last workweek" do
    let(:setup) { native_pay_setup!(company, admin) }
    let!(:review) { go_live_review! }
    let!(:worker) do
      employee = native_pay_employee!(company, admin, setup[:group], first_name: "Tavi")
      TenantScope.with_company(company.id) do
        employee.employee_work_profiles.find_by!(ends_on: nil).update_columns(ends_on: Date.new(2026, 12, 19))
        create(:employee_work_profile, employee: employee, effective_on: Date.new(2026, 12, 20), standard_weekly_hours: 32, confirmed_by: admin)
      end
      open_period!
      employee
    end

    def contractor_from_dec31!(pay_rate)
      TenantScope.with_company(company.id) do
        initial = EmployeeCompensationChange.find_by!(employee_id: worker.id)
        initial.update_columns(ends_on: Date.new(2026, 12, 30))
        EmployeeCompensationChangeService.writing_for(worker.id) do
          initial.dup.tap do |change|
            change.assign_attributes(employment_type: "contractor", contractor_pay_type: "hourly", pay_rate: pay_rate,
              effective_on: Date.new(2026, 12, 31), ends_on: nil)
          end.save!
        end
      end
      [ Date.new(2026, 12, 27), Date.new(2026, 12, 28), Date.new(2026, 12, 29) ].each do |date|
        native_pay_shift!(company: company, employee: worker, activation: setup[:activation], work_date: date, hours: 14)
      end
      native_pay_shift!(company: company, employee: worker, activation: setup[:activation], work_date: Date.new(2026, 12, 31))
    end

    # $25 from Dec 31: the week's hours may pay at two rates, so the weighted
    # regular rate needs the whole week (LaterWorkweekDays), and the
    # worksheet reads Dec 31, contractor pay on an hourly profile.
    it "holds the worker when the later days change this period's pay" do
      contractor_from_dec31!(25)

      row = row_for(worker)
      expect(row).to include("status" => "needs_confirmation", "fixable" => false)
      expect(row["status_reason"]).to match(/can't calculate hourly and contractor time/)
      expect(gaps(review)).to eq(1)
    end

    it "doesn't read past the period end when one rate pays the whole week" do
      contractor_from_dec31!(20)

      expect(row_for(worker)).to include("status" => "confirmed")
      expect(gaps(review)).to eq(0)
    end
  end

  describe "a worker paid as salary in the compensation history" do
    let(:setup) { native_pay_setup!(company, admin) }
    let!(:review) { go_live_review! }
    let!(:worker) do
      employee = native_pay_employee!(company, admin, setup[:group], first_name: "Sela")
      TenantScope.with_company(company.id) do
        EmployeeCompensationChange.where(employee_id: employee.id).update_all(employment_type: "salary", salary_type: "annual")
        employee.employee_work_profiles.find_by!(ends_on: nil).update_columns(pay_basis: "salary", overtime_status: "exempt",
          exemption_category: "administrative")
      end
      open_period!
      employee
    end

    def split!(ends_on, later_basis)
      TenantScope.with_company(company.id) do
        worker.employee_work_profiles.find_by!(ends_on: nil).update_columns(ends_on: ends_on)
        # The employee record says hourly, so skip the pay type validation.
        EmployeeWorkProfile.new(company: company, employee: worker.reload, effective_on: ends_on + 1.day, pay_basis: later_basis,
          overtime_status: later_basis == "salary" ? "exempt" : "nonexempt", exemption_category: later_basis == "salary" ? "administrative" : nil,
          standard_weekly_hours: 40, timekeeping_mode: "manual", source: "operator_confirmed", confirmation_status: "confirmed",
          confirmed_by: admin, confirmed_at: Time.current).save!(validate: false)
      end
    end

    # The employee record still says hourly; allocation reads the
    # period-end compensation.
    it "holds a salary change inside the period by the compensation, not the employee record" do
      split!(Date.new(2026, 12, 19), "salary")

      row = row_for(worker)
      expect(row).to include("status" => "needs_confirmation", "fixable" => false)
      expect(row["status_reason"]).to match(/a salaried worker/)
      expect(gaps(review)).to eq(1)
    end

    it "doesn't hold the salary change in a run without base salary, which salary allocation skips" do
      TenantScope.with_company(company.id) do
        PayPeriod.where(company_id: company.id, start_date: Date.new(2026, 12, 16)).update_all(includes_base_salary: false)
        # The record agrees with the compensation here, so only the hold is checked.
        worker.update_columns(employment_type: "salary", salary_type: "annual")
      end
      split!(Date.new(2026, 12, 19), "salary")

      expect(row_for(worker)).to include("status" => "confirmed")
      expect(gaps(review)).to eq(0)
    end

    # Salary to Sat Dec 26, hourly from Sun Dec 27: paid as salary at the
    # period end, time clocked Mon Dec 21 under the salary profile. The
    # worksheet prices hourly time only, so the salary time is held even
    # though the bases match.
    it "holds salary time even when the period-end pay type is salary too" do
      split!(Date.new(2026, 12, 26), "hourly")
      native_pay_shift!(company: company, employee: worker, activation: setup[:activation], work_date: Date.new(2026, 12, 21))

      row = row_for(worker)
      expect(row).to include("status" => "needs_confirmation", "fixable" => false)
      expect(row["status_reason"]).to match(/can't calculate salary time across that change/)
      expect(gaps(review)).to eq(1)
    end
  end

  describe "a salary change on Sun Jan 3, 2027, with the period pinned to a Monday workweek" do
    # The company moved from a Monday to a Sunday workweek on Dec 13, but the
    # Dec 16-29 period stays pinned to the Monday one, so salary allocation
    # reads Mon Dec 14 to Sun Jan 3 and sees both profiles. By the calendar's
    # Sunday weeks the period ends Jan 2 and the change sits on a boundary.
    let!(:review) { go_live_review! }
    let!(:worker) do
      TenantScope.with_company(company.id) do
        monday = CompanyWorkweek.create!(company: company, starts_on_weekday: 1, starts_at_minutes: 0, timezone: NativeTimePayFixture::GUAM,
          effective_on: Date.new(2026, 1, 1), ends_on: Date.new(2026, 12, 12), source: "operator_confirmed",
          confirmation_status: "confirmed", confirmed_by: admin, confirmed_at: Time.current, notes: "Monday workweek")
        CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: NativeTimePayFixture::GUAM,
          effective_on: Date.new(2026, 12, 13), source: "operator_confirmed", confirmation_status: "confirmed",
          confirmed_by: admin, confirmed_at: Time.current, notes: "Sunday workweek from Dec 13")
        open_period!(company_workweek: monday)
      end
      employee = TenantScope.as_system(reason: "Work profile hold spec") do
        create(:employee, :salary, company: company, department: nil, first_name: "Pia", last_name: "Synthetic",
          hire_date: Date.new(2026, 1, 5))
      end
      TenantScope.with_company(company.id) do
        create(:employee_work_profile, employee: employee, effective_on: Date.new(2026, 10, 1), ends_on: Date.new(2027, 1, 2),
          confirmed_by: admin)
        create(:employee_work_profile, employee: employee, effective_on: Date.new(2027, 1, 3), confirmed_by: admin,
          notes: "Raise from Jan 3")
      end
      employee
    end

    it "holds the worker by the pinned workweek, as salary allocation would" do
      row = row_for(worker)
      expect(row).to include("status" => "needs_confirmation", "fixable" => false)
      expect(row["status_reason"]).to match(/a salaried worker/).and match(/next pay period's first workweek \(Jan 4, 2027\)/)
      expect(gaps(review)).to eq(1)
    end
  end

  # Every worker here has a profile change inside the period, so each one
  # reaches the worked-time check. The time history it reads stays a fixed
  # number of queries however many workers and shifts there are.
  describe "the time history the worked-time check reads" do
    let(:setup) { native_pay_setup!(company, admin) }
    let!(:review) { go_live_review! }

    before { open_period! }

    def split_worker!(name, dates)
      employee = native_pay_employee!(company, admin, setup[:group], first_name: name)
      TenantScope.with_company(company.id) do
        employee.update_columns(employment_type: "contractor", contractor_pay_type: "hourly")
        EmployeeCompensationChange.where(employee_id: employee.id).update_all(employment_type: "contractor", contractor_pay_type: "hourly")
        employee.employee_work_profiles.find_by!(ends_on: nil).update_columns(ends_on: Date.new(2026, 12, 19))
        EmployeeWorkProfile.create!(company: company, employee: employee.reload, effective_on: Date.new(2026, 12, 20),
          pay_basis: "contractor", overtime_status: "nonexempt", timekeeping_mode: "manual", source: "operator_confirmed",
          confirmation_status: "confirmed", confirmed_by: admin, confirmed_at: Time.current)
      end
      shifts = approved_native_shifts!(company: company, employee: employee, admin: admin, setup: setup, dates: dates)
      # The last one is denied instead: a later decision supersedes the approval.
      TenantScope.with_company(company.id) do
        shift = shifts.last
        snapshot = Timekeeping::ShiftReview.new.material_snapshot_for_shift(company: company, shift: shift, now: Time.current)
        previous = TimekeepingShiftReviewDecision.where(shift_id: shift.id).order(:decision_number).last
        TimekeepingShiftReviewDecision.create!(company: company, clock_subject: shift.clock_subject, employee_id: employee.id,
          shift: shift, module_switch: setup[:activation], review_group: setup[:group], actor_user: admin,
          decision_number: previous.decision_number + 1, supersedes_decision: previous, target_source_revision: 0,
          review_status: "denied", overtime_authorization_status: "not_applicable", compensable_worked_seconds: 0,
          reason: "Not worked", action_key: "deny-#{shift.id}", request_fingerprint: SecureRandom.hex(32), decided_at: Time.current,
          metadata: { "material_evidence_fingerprint" => snapshot[:material_evidence_fingerprint] })
      end
      employee
    end

    def history_queries
      sql = []
      counter = lambda do |*, payload|
        next if payload[:name] == "SCHEMA"

        sql << payload[:sql] if payload[:sql].match?(/timekeeping_|daily_time_records|employee_compensation_changes|employee_wage_rate/)
      end
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
        get "/api/v1/admin/employee_work_profile_reviews"
      end
      expect(response).to have_http_status(:ok)
      sql.size
    end

    # Nonexempt hourly workers whose profile changes on the Sun Dec 20
    # boundary, with 42 hours (2 overtime) by the period end in the last
    # workweek, Dec 27-29: each reaches LaterWorkweekDays, which reads their
    # wage rates.
    def overtime_worker!(name)
      employee = native_pay_employee!(company, admin, setup[:group], first_name: name)
      TenantScope.with_company(company.id) do
        employee.employee_work_profiles.find_by!(ends_on: nil).update_columns(ends_on: Date.new(2026, 12, 19))
        create(:employee_work_profile, employee: employee, effective_on: Date.new(2026, 12, 20), standard_weekly_hours: 32, confirmed_by: admin)
      end
      [ Date.new(2026, 12, 27), Date.new(2026, 12, 28), Date.new(2026, 12, 29) ].each do |date|
        native_pay_shift!(company: company, employee: employee, activation: setup[:activation], work_date: date, hours: 14)
      end
      employee
    end

    it "doesn't grow with workers whose last workweek holds overtime" do
      few = Array.new(2) { |index| overtime_worker!("Late#{index}") }
      few_count = history_queries
      expect(row_for(few.first)).to include("status" => "confirmed")

      Array.new(6) { |index| overtime_worker!("Later#{index}") }

      expect(history_queries).to eq(few_count)
    end

    it "doesn't grow with workers or shifts" do
      few = Array.new(3) { |index| split_worker!("Few#{index}", [ Date.new(2026, 12, 21), Date.new(2026, 12, 22) ]) }
      few_count = history_queries
      expect(row_for(few.first)).to include("status" => "confirmed")

      Array.new(9) do |index|
        split_worker!("Many#{index}", [ Date.new(2026, 12, 21), Date.new(2026, 12, 22), Date.new(2026, 12, 23), Date.new(2026, 12, 24) ])
      end
      many_count = history_queries

      expect(many_count).to eq(few_count)
    end
  end
end
