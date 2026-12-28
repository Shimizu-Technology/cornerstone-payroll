# frozen_string_literal: true

require "rails_helper"

# W-F PR 1: the payment hold rule behind PAYROLL_SOURCE_HOLD_RULE
# (docs/design/TIMEKEEPING_WF_HOLD_RULE_AND_SEALS_2026-12-21.md, sections 2 and 5.2).
# `off` (and `shadow`) must keep today's decisions for every run; the existing
# freshness, lock and close-verifier suites cover that unchanged. This spec
# compares both modes on the 2.4 cases and covers what `on` changes.
RSpec.describe PayrollSourceFreshness do
  include PayrollSourceFreshnessFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { native_company!(organization: organization) }
  let(:admin) { create(:user, company: company, organization: organization, role: "admin", name: "Avery Admin") }
  let(:employee) { native_employee!(company) }
  let(:activation) { native_activation!(company, admin) }

  before do
    ensure_verified_test_tax_years(2026)
    travel_to Time.find_zone!("Pacific/Guam").local(2026, 11, 18, 9)
  end

  around do |example|
    previous = ENV.fetch(described_class::HOLD_RULE_ENV, nil)
    example.run
  ensure
    previous.nil? ? ENV.delete(described_class::HOLD_RULE_ENV) : ENV[described_class::HOLD_RULE_ENV] = previous
  end

  def with_rule(mode)
    previous = ENV.fetch(described_class::HOLD_RULE_ENV, nil)
    ENV[described_class::HOLD_RULE_ENV] = mode
    yield
  ensure
    previous.nil? ? ENV.delete(described_class::HOLD_RULE_ENV) : ENV[described_class::HOLD_RULE_ENV] = previous
  end

  def in_company(&) = TenantScope.with_company(company.id, &)

  def approve!(period) = in_company { lifecycle(period.reload, admin).approve! }
  def commit!(period) = in_company { lifecycle(period.reload, admin).commit! }

  # A regular run committed before anyone in the company had a clock subject.
  def unsealed_committed_run!(employee: self.employee)
    period = calculated_native_period!(company: company, employee: employee, actor: admin)
    approve!(period)
    commit!(period)
    expect(PayrollSourceSeal.where(pay_period_id: period.id)).to be_empty
    period.reload
  end

  def shift!(subject, date, status: "completed")
    native_shift!(company: company, subject: subject, activation: activation, work_date: date, status: status)
  end

  # The code that holds release under the given mode, or nil, from every
  # read the app makes: the paycheck check, the list, check_release! and the
  # fence. They must agree.
  def release_decisions(period, mode)
    with_rule(mode) do
      in_company do
        fresh = PayPeriod.find(period.id)
        item = fresh.payroll_items.first
        paycheck = begin
          item.ensure_financial_source_payment_ready!
          nil
        rescue ArgumentError => e
          e.cause.is_a?(PayrollSourceFreshness::StaleError) ? e.cause.code : raise
        end
        listed = described_class.release_blocker(fresh)
        checked = begin
          described_class.check_release!(fresh)
          nil
        rescue PayrollSourceFreshness::StaleError => e
          e.code
        end
        fenced = begin
          ApplicationRecord.transaction { described_class.fence_release!(fresh) }
          nil
        rescue PayrollSourceFreshness::StaleError => e
          e.code
        end
        status = described_class.new(fresh).status_payload
        { paycheck: paycheck, listed: listed.present?, checked: checked, fenced: fenced,
          state: status["state"], code: status["code"], release_allowed: status["release_allowed"] }
      end
    end
  end

  def held(code)
    { paycheck: code, listed: true, checked: code, fenced: code }
  end

  def clear
    { paycheck: nil, listed: false, checked: nil, fenced: nil }
  end

  describe "the setting" do
    it "defaults to off and reads unknown values as off" do
      ENV.delete(described_class::HOLD_RULE_ENV)
      expect(described_class.hold_rule).to eq("off")
      %w[ON On yes true 1].each do |value|
        with_rule(value) { expect(described_class.hold_rule).to eq(value.downcase == "on" ? "on" : "off") }
      end
      with_rule("shadow") { expect(described_class.hold_rule).to eq("shadow") }
      with_rule(" on ") { expect(described_class.rule_on?).to be(true) }
      with_rule("shadow") { expect(described_class.rule_on?).to be(false) }
    end
  end

  describe "2.4: regular run committed before time tracking" do
    it "is held today (off and shadow) and prints under the new rule when nobody has time on its dates" do
      period = unsealed_committed_run!
      clock_subject!(company, employee)

      %w[off shadow].each do |mode|
        expect(release_decisions(period, mode)).to include(held("payroll_source_unsealed"))
          .and include(state: "unsealed", code: "payroll_source_unsealed", release_allowed: false)
      end
      expect(release_decisions(period, "on")).to include(clear).and include(state: "not_applicable")
    end

    it "prints when the company later hires its first clocking worker who clocks after the period" do
      period = unsealed_committed_run!
      hire = native_employee!(company, first_name: "New", last_name: "Hire")
      shift!(clock_subject!(company, hire), Date.new(2026, 11, 25))

      expect(release_decisions(period, "off")).to include(held("payroll_source_unsealed"))
      expect(release_decisions(period, "on")).to include(clear)
    end

    it "is held, confirmably, when the clock starts on dates the run covers" do
      period = unsealed_committed_run!
      shift!(clock_subject!(company, employee), Date.new(2026, 11, 16))

      expect(release_decisions(period, "off")).to include(held("payroll_source_unsealed"))
      expect(release_decisions(period, "on")).to include(held("payroll_source_unconfirmed"))
        .and include(state: "unsealed", code: "payroll_source_unconfirmed", release_allowed: false)
      status = with_rule("on") { in_company { described_class.new(period.reload).status_payload } }
      expect(status).to include("confirm_allowed" => true, "disposition_allowed" => false, "applies" => true)
      expect(status["message"]).to eq(described_class::UNCONFIRMED_RELEASE_MESSAGE)
    end

    it "is held by a shift on a leading workweek day before the period starts" do
      period = unsealed_committed_run!
      shift!(clock_subject!(company, employee), Date.new(2026, 11, 2))

      expect(release_decisions(period, "on")).to include(held("payroll_source_unconfirmed"))
    end

    it "is not held by a shift after the period end alone (2.8)" do
      period = unsealed_committed_run!
      shift!(clock_subject!(company, employee), Date.new(2026, 11, 19))

      expect(release_decisions(period, "on")).to include(clear)
    end

    it "counts open and denied-style shifts but not undone or withdrawn ones" do
      period = unsealed_committed_run!
      subject = clock_subject!(company, employee)
      undone = shift!(subject, Date.new(2026, 11, 10), status: "working")
      in_company do
        undone.update_columns(status: "undone", undone_at: undone.clocked_in_at + 10.seconds, undone_action_key: "spec-undo",
          clocked_out_at: undone.clocked_in_at, clock_out_work_date: undone.clock_in_work_date, worked_seconds: 0)
      end
      in_company do
        in_at = Time.find_zone!("Pacific/Guam").local(2026, 11, 11, 8).utc
        withdrawn = TimekeepingShift.create!(company: company, clock_subject: subject, module_switch: activation,
          status: "completed", entry_source: "manual_recovery", clocked_in_at: in_at, clocked_out_at: in_at + 8.hours,
          clock_in_work_date: Date.new(2026, 11, 11), clock_out_work_date: Date.new(2026, 11, 11),
          workweek_started_on: Date.new(2026, 11, 8), timezone: "Pacific/Guam", worked_seconds: 8 * 3600,
          paid_break_seconds: 0, unpaid_break_seconds: 0)
        withdrawn.update_columns(status: "withdrawn", withdrawn_at: withdrawn.clocked_out_at + 1.hour)
      end

      expect(release_decisions(period, "on")).to include(clear)

      shift!(subject, Date.new(2026, 11, 12), status: "working")
      expect(release_decisions(period, "on")).to include(held("payroll_source_unconfirmed"))
    end
  end

  describe "2.4: a worker left off the run" do
    let(:former) { native_employee!(company, first_name: "Former", last_name: "Worker") }

    it "holds an unsealed run for a terminated worker's time on its dates, though today's rule misses it" do
      period = unsealed_committed_run!
      shift!(clock_subject!(company, former), Date.new(2026, 11, 10))
      TenantScope.as_system(reason: "spec") { former.update_columns(status: "terminated") }

      expect(release_decisions(period, "off")).to include(clear).and include(state: "not_applicable")
      expect(release_decisions(period, "shadow")).to include(clear)
      expect(release_decisions(period, "on")).to include(held("payroll_source_unconfirmed"))
      # Their name is available to the status page and plans.
      with_rule("on") do
        in_company do
          names = described_class.new(period.reload).send(:employee_names)
          expect(names).to include(former.id => former.full_name)
        end
      end
    end

    it "does not hold for a worker explicitly excluded from the run with no paycheck on it" do
      period = unsealed_committed_run!
      former
      in_company { PayPeriodExcludedEmployee.create!(pay_period: period, employee: former, excluded_by_id: admin.id) }
      shift!(clock_subject!(company, former), Date.new(2026, 11, 10))

      expect(release_decisions(period, "on")).to include(clear)
    end

    it "keeps an approved run's staff seal fresh, on and off, when a former worker has time on its dates" do
      employee_subject = clock_subject!(company, employee)
      shift!(employee_subject, Date.new(2026, 11, 5))
      period = calculated_native_period!(company: company, employee: employee, actor: admin)
      approve!(period)
      shift!(clock_subject!(company, former), Date.new(2026, 11, 10))
      TenantScope.as_system(reason: "spec") { former.update_columns(status: "terminated") }

      %w[off on].each do |mode|
        status = with_rule(mode) { in_company { described_class.new(period.reload).status_payload } }
        expect(status).to include("state" => "fresh", "commit_allowed" => true)
      end
      with_rule("on") { commit!(period) }
      expect(period.reload).to be_committed
      # Commit-sealed: the former worker's time is outside its scope (2.2 boundary).
      expect(release_decisions(period, "on")).to include(clear)
    end
  end

  describe "2.4: commit-sealed runs" do
    it "holds a sealed run whose time changed after commit, the same in every mode" do
      subject = clock_subject!(company, employee)
      shift!(subject, Date.new(2026, 11, 5))
      period = calculated_native_period!(company: company, employee: employee, actor: admin)
      approve!(period)
      commit!(period)
      expect(release_decisions(period, "on")).to include(clear).and include(state: "fresh")

      shift!(subject, Date.new(2026, 11, 10))
      %w[off shadow on].each do |mode|
        expect(release_decisions(period, mode)).to include(held("payroll_source_changed"))
      end
    end
  end

  describe "2.4: approved runs with no approval seal" do
    it "lets commit through under the new rule when nobody has time on its dates, and seals at commit" do
      period = calculated_native_period!(company: company, employee: employee, actor: admin)
      approve!(period)
      clock_subject!(company, employee)

      with_rule("off") do
        expect { commit!(period) }.to raise_error(PayPeriodLifecycleService::CommitConflict) { |e|
          expect(e.code).to eq("payroll_source_unsealed")
        }
      end
      status = with_rule("on") { in_company { described_class.new(period.reload).status_payload } }
      expect(status).to include("state" => "fresh", "message" => described_class::NO_TIME_MESSAGE, "commit_allowed" => true)
      with_rule("on") { commit!(period) }
      expect(period.reload).to be_committed
      expect(PayrollSourceSeal.where(pay_period_id: period.id).pluck(:stage)).to eq([ "commit" ])
    end

    it "refuses commit in both modes when time is on its dates, with its own code under the new rule only" do
      period = calculated_native_period!(company: company, employee: employee, actor: admin)
      approve!(period)
      shift!(clock_subject!(company, employee), Date.new(2026, 11, 10))

      { "off" => "payroll_source_unsealed", "shadow" => "payroll_source_unsealed",
        "on" => described_class::APPROVAL_TIME_CODE }.each do |mode, code|
        with_rule(mode) do
          expect { commit!(period) }.to raise_error(PayPeriodLifecycleService::CommitConflict) { |e|
            expect(e.code).to eq(code)
            expect(e.message).to eq(mode == "on" ? described_class::APPROVAL_TIME_MESSAGE : described_class::UNSEALED_MESSAGE)
          }
        end
      end
      status = with_rule("on") { in_company { described_class.new(period.reload).status_payload } }
      expect(status).to include("state" => "unsealed", "code" => described_class::APPROVAL_TIME_CODE,
        "message" => described_class::APPROVAL_TIME_MESSAGE, "commit_allowed" => false, "hold_rule" => "on")
      # With the setting off the status is today's, word for word.
      status = with_rule("off") { in_company { described_class.new(period.reload).status_payload } }
      expect(status).to include("state" => "unsealed", "code" => "payroll_source_unsealed",
        "message" => described_class::UNSEALED_MESSAGE, "commit_allowed" => false, "hold_rule" => "off")
    end

    it "names the setting in every status payload, applicable or not" do
      period = calculated_native_period!(company: company, employee: employee, actor: admin)
      approve!(period)
      %w[off shadow on].each do |mode|
        status = with_rule(mode) { in_company { described_class.new(period.reload).status_payload } }
        expect(status).to include("hold_rule" => mode)
      end
      clock_subject!(company, employee)
      %w[off shadow on].each do |mode|
        status = with_rule(mode) { in_company { described_class.new(period.reload).status_payload } }
        expect(status).to include("applies" => true, "hold_rule" => mode)
      end
    end
  end

  describe "rule 2: paid from native time with no commit seal" do
    it "holds with the missing-seal code, never confirmable" do
      period = unsealed_committed_run!
      in_company { period.payroll_items.first.update_columns(timekeeping_source: Timekeeping::NativePayApply::TIMEKEEPING_SOURCE) }
      clock_subject!(company, employee)

      expect(release_decisions(period, "off")).to include(held("payroll_source_unsealed"))
      expect(release_decisions(period, "on")).to include(held("payroll_source_missing_seal"))
      status = with_rule("on") { in_company { described_class.new(period.reload).status_payload } }
      expect(status).to include("code" => "payroll_source_missing_seal", "confirm_allowed" => false)
    end
  end

  describe "2.3: runs that pay no hours" do
    def bonus_run!(hours: 0, wage_rate_hours: nil)
      employee
      in_company do
        period = create(:pay_period, company: company, start_date: PayrollSourceFreshnessFixture::PERIOD_START,
          end_date: PayrollSourceFreshnessFixture::PERIOD_END, pay_date: PayrollSourceFreshnessFixture::PAY_DATE,
          status: "draft", run_purpose: "bonus")
        item = period.payroll_items.create!(company: company, employee: employee, employment_type: employee.employment_type,
          pay_rate: employee.pay_rate, hours_worked: hours, bonus: 500, payment_delivery_method: "paper_check")
        item.calculate!
        item.update_columns(custom_columns_data: { "wage_rate_hours" => wage_rate_hours }) if wage_rate_hours
        period.update!(status: "calculated", calculated_at: Time.current, calculated_by_id: admin.id)
        period
      end
    end

    def pays_no_hours?(period)
      in_company { described_class.new(period.reload, hold_rule: "on").pays_no_hours? }
    end

    it "keeps a sealed bonus run printable through a later shift under the new rule only" do
      subject = clock_subject!(company, employee)
      shift!(subject, Date.new(2026, 11, 5))
      period = bonus_run!
      approve!(period)
      commit!(period)
      expect(PayrollSourceSeal.where(pay_period_id: period.id, stage: "commit")).to exist
      expect(pays_no_hours?(period)).to be(true)

      shift!(subject, Date.new(2026, 11, 10))
      expect(release_decisions(period, "off")).to include(held("payroll_source_changed"))
      expect(release_decisions(period, "on")).to include(clear)
        .and include(state: "fresh", release_allowed: true)
      status = with_rule("on") { in_company { described_class.new(period.reload).status_payload } }
      expect(status["message"]).to eq(described_class::NO_HOURS_MESSAGE)
    end

    it "counts hours in the totals, a wage-rate bucket, a certified entry or malformed buckets" do
      expect(pays_no_hours?(bonus_run!(hours: 1))).to be(false)
      expect(pays_no_hours?(bonus_run!(wage_rate_hours: [ { "label" => "Base", "regular_hours" => "1.5" } ]))).to be(false)
      expect(pays_no_hours?(bonus_run!(wage_rate_hours: [ { "label" => "Base", "pto_hours" => "abc" } ]))).to be(false)
      expect(pays_no_hours?(bonus_run!(wage_rate_hours: [ "garbage" ]))).to be(false)
      expect(pays_no_hours?(bonus_run!(wage_rate_hours: [ { "label" => "Base", "regular_hours" => "0.00" } ]))).to be(true)

      period = bonus_run!
      expect(pays_no_hours?(period)).to be(true)
      allow(CertifiedPayrollTimeEntry).to receive(:where).and_call_original
      allow(CertifiedPayrollTimeEntry).to receive(:where).with(pay_period_id: period.id)
        .and_return(instance_double(ActiveRecord::Relation, exists?: true))
      expect(pays_no_hours?(period)).to be(false)
    end

    it "never treats a regular run as paying no hours" do
      period = calculated_native_period!(company: company, employee: employee, actor: admin, hours: 0)
      expect(pays_no_hours?(period)).to be(false)
    end
  end

  describe "the release fence" do
    it "takes no locks for a company that never had Phone clock or a subject, under the new rule" do
      period = unsealed_committed_run!
      expect(CheckWriteLock).not_to receive(:lock!)
      expect(OrganizationLock).not_to receive(:acquire!)
      with_rule("on") do
        in_company { ApplicationRecord.transaction { described_class.fence_release!(period) } }
      end
    end

    it "locks first, before deciding, once the company has a clock subject, even for a run it then clears" do
      period = unsealed_committed_run!
      clock_subject!(company, employee)
      calls = []
      allow(CheckWriteLock).to receive(:lock!).and_wrap_original do |original, **args|
        calls << [ :lock, args ]
        original.call(**args)
      end
      allow_any_instance_of(described_class).to receive(:release_gate?).and_wrap_original do |original|
        calls << [ :decide ]
        original.call
      end
      with_rule("on") do
        in_company { ApplicationRecord.transaction { described_class.fence_release!(period) } }
      end
      expect(calls).to eq([ [ :lock, { company_id: company.id, pay_period_ids: [ period.id ] } ], [ :decide ] ])
    end

    it "locks for a company whose Phone clock was turned on, even with no subject yet" do
      period = unsealed_committed_run!
      expect(described_class.release_fence_locks?(company.id)).to be(false)
      in_company do
        CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::PHONE_CLOCK_KEY, turned_on_by: admin,
          turned_on_at: 1.day.ago, turned_off_at: 1.hour.ago, turned_off_by: admin, off_reason: "Spec")
      end
      expect(described_class.release_fence_locks?(company.id)).to be(true)
    end

    it "keeps today's behavior with the setting off: no locks unless applies?" do
      period = unsealed_committed_run!
      clock_subject!(company, native_employee!(company, first_name: "Other", last_name: "Subject"))
      TenantScope.as_system(reason: "spec") do
        Employee.where(company_id: company.id).where.not(id: employee.id).update_all(status: "terminated")
      end
      expect(CheckWriteLock).not_to receive(:lock!)
      expect(OrganizationLock).not_to receive(:acquire!)
      with_rule("off") do
        in_company do
          expect(described_class.applies?(period)).to be(false)
          ApplicationRecord.transaction { described_class.fence_release!(period) }
        end
      end
    end
  end

  describe "late-correction plan deadline (3.2)" do
    def deadline(period, confirmed: false, rule_on: true, as_of: Time.current)
      PayrollLatePlanDeadline.new(period, confirmed: confirmed, rule_on: rule_on, as_of: as_of)
    end

    def regular_run!(start_date, end_date, pay_date, status: "draft")
      in_company do
        create(:pay_period, company: company, start_date: start_date, end_date: end_date, pay_date: pay_date, status: "draft")
          .tap { |run| run.update_columns(status: status, committed_at: (Time.current if status == "committed")) }
      end
    end

    it "keeps the original payday with the setting off, even when it has passed" do
      period = in_company { create(:pay_period, company: company, start_date: Date.new(2026, 10, 1), end_date: Date.new(2026, 10, 14), pay_date: Date.new(2026, 10, 17)) }
      regular_run!(Date.new(2026, 10, 15), Date.new(2026, 10, 28), Date.new(2026, 10, 31))

      expect(deadline(period, rule_on: false).latest).to eq(Date.new(2026, 10, 31))
      expect(deadline(period, rule_on: false).original_payday_passed?).to be(true)
    end

    it "uses the original payday under the new rule while it is today or later" do
      period = in_company { create(:pay_period, company: company, start_date: Date.new(2026, 11, 4), end_date: Date.new(2026, 11, 17), pay_date: Date.new(2026, 11, 20)) }
      regular_run!(Date.new(2026, 11, 18), Date.new(2026, 12, 1), Date.new(2026, 12, 4))

      expect(deadline(period).latest).to eq(Date.new(2026, 12, 4))
      expect(deadline(period).original_payday_passed?).to be(false)
    end

    it "moves to the earliest later uncommitted regular payroll paying after today once the original passed" do
      period = in_company { create(:pay_period, company: company, start_date: Date.new(2026, 10, 1), end_date: Date.new(2026, 10, 14), pay_date: Date.new(2026, 10, 17)) }
      regular_run!(Date.new(2026, 10, 15), Date.new(2026, 10, 28), Date.new(2026, 10, 31), status: "committed")
      regular_run!(Date.new(2026, 10, 29), Date.new(2026, 11, 11), Date.new(2026, 11, 14))
      regular_run!(Date.new(2026, 11, 12), Date.new(2026, 11, 25), Date.new(2026, 11, 28))

      expect(deadline(period).latest).to eq(Date.new(2026, 11, 28))
    end

    it "steps the original payday forward to at least seven days out when no later payroll exists" do
      period = in_company { create(:pay_period, company: company, start_date: Date.new(2026, 10, 1), end_date: Date.new(2026, 10, 14), pay_date: Date.new(2026, 10, 17)) }
      # Original: Oct 31 (one period on). Today is Nov 18; the floor is Nov 25.
      expect(deadline(period).latest).to eq(Date.new(2026, 11, 28))

      # The shortest period the model allows (two days): never fewer than seven days to act.
      short = in_company { create(:pay_period, company: company, start_date: Date.new(2026, 11, 2), end_date: Date.new(2026, 11, 3), pay_date: Date.new(2026, 11, 4)) }
      expect(deadline(short).latest).to eq(Date.new(2026, 11, 26))
      expect(deadline(short).latest).to be >= PayrollBusinessClock.today + PayrollLatePlanDeadline::MINIMUM_LEAD_DAYS
    end

    it "uses the late deadline for a confirmed run whose next payroll is committed but not yet paid (row 2, not 3)" do
      period = in_company { create(:pay_period, company: company, start_date: Date.new(2026, 11, 4), end_date: Date.new(2026, 11, 17), pay_date: Date.new(2026, 11, 20)) }
      regular_run!(Date.new(2026, 11, 18), Date.new(2026, 12, 1), Date.new(2026, 12, 4), status: "committed")
      regular_run!(Date.new(2026, 12, 2), Date.new(2026, 12, 15), Date.new(2026, 12, 18))

      expect(deadline(period).latest).to eq(Date.new(2026, 12, 4))
      expect(deadline(period, confirmed: true).latest).to eq(Date.new(2026, 12, 18))
    end

    it "steps a confirmed run at least one period past a committed next payroll when no later payroll exists (row 2)" do
      period = in_company { create(:pay_period, company: company, start_date: Date.new(2026, 11, 4), end_date: Date.new(2026, 11, 17), pay_date: Date.new(2026, 11, 20)) }
      regular_run!(Date.new(2026, 11, 18), Date.new(2026, 12, 1), Date.new(2026, 12, 4), status: "committed")

      # Dec 4 is far enough out, but its payroll is committed and can't pay the time.
      expect(deadline(period).latest).to eq(Date.new(2026, 12, 4))
      expect(deadline(period, confirmed: true).latest).to eq(Date.new(2026, 12, 18))
    end

    it "judges later payrolls as of the given time, in Guam" do
      period = in_company { create(:pay_period, company: company, start_date: Date.new(2026, 10, 1), end_date: Date.new(2026, 10, 14), pay_date: Date.new(2026, 10, 17)) }
      regular_run!(Date.new(2026, 10, 15), Date.new(2026, 10, 28), Date.new(2026, 10, 31), status: "committed")
      later = regular_run!(Date.new(2026, 10, 29), Date.new(2026, 11, 11), Date.new(2026, 11, 20))
      approved_at = Time.find_zone!("Pacific/Guam").local(2026, 11, 18, 0, 30)
      later.update_columns(status: "committed", committed_at: approved_at + 1.hour, created_at: approved_at - 10.days)

      # Just after midnight in Guam the date is Nov 18, though UTC is still Nov 17.
      as_of = deadline(period, as_of: approved_at)
      expect(approved_at.utc.to_date).to eq(Date.new(2026, 11, 17))
      expect(as_of.today).to eq(Date.new(2026, 11, 18))
      expect(as_of.original_payday_passed?).to be(true)
      expect(as_of.late_deadline).to eq(Date.new(2026, 11, 20))
      # Once that payroll committed it no longer counts: Oct 31 stepped to at least Nov 25.
      expect(deadline(period, as_of: approved_at + 2.hours).late_deadline).to eq(Date.new(2026, 11, 28))
      # A payroll created after the moment doesn't count either.
      later.update_columns(created_at: approved_at + 1.minute)
      expect(deadline(period, as_of: approved_at).late_deadline).to eq(Date.new(2026, 11, 28))
    end

    it "reports original_payday_passed on the status page" do
      shift!(clock_subject!(company, employee), Date.new(2026, 11, 5))
      period = calculated_native_period!(company: company, employee: employee, actor: admin)
      approve!(period)
      status = in_company { described_class.new(period.reload).status_payload }
      expect(status).to include("original_payday_passed" => false, "confirm_allowed" => false)
    end
  end

  describe "verifiers" do
    it "LastLegacyCloseVerifier requires seals under the new rule only when the rule would hold the run" do
      period = unsealed_committed_run!
      subject = clock_subject!(company, employee)
      verifier = Timekeeping::Cutover::LastLegacyCloseVerifier.allocate
      verifier.instance_variable_set(:@period, period)

      in_company do
        with_rule("off") { expect(verifier.send(:seals_required?)).to be(true) }
        with_rule("on") { expect(verifier.send(:seals_required?)).to be(false) }
        shift!(subject, Date.new(2026, 11, 10))
        with_rule("on") { expect(verifier.send(:seals_required?)).to be(true) }
      end
    end

    it "FirstNativeCloseVerifier accepts a plan found after the payday and refuses one made in time but dated late" do
      period = in_company { create(:pay_period, company: company, start_date: Date.new(2026, 10, 1), end_date: Date.new(2026, 10, 14), pay_date: Date.new(2026, 10, 17)) }
      verifier = Timekeeping::Cutover::FirstNativeCloseVerifier.allocate
      verifier.instance_variable_set(:@pay_period, period)
      plan = Struct.new(:id, :deliver_by, :approved_at)

      in_company do
        # Original payday Oct 31 had passed on Nov 18; the late deadline then was Nov 28.
        expect(verifier.send(:found_after_payday?, plan.new(1, Date.new(2026, 11, 28), Time.current))).to be(true)
        expect(verifier.send(:found_after_payday?, plan.new(2, Date.new(2026, 11, 29), Time.current))).to be(false)
        # Approved Oct 20, before the original payday: no late deadline.
        expect(verifier.send(:found_after_payday?, plan.new(3, Date.new(2026, 11, 7), Time.zone.local(2026, 10, 20)))).to be(false)
        expect(verifier.send(:compute_next_regular_payday)).to eq(Date.new(2026, 10, 31))
      end
    end
  end

  describe "shadow report" do
    it "lists each run's decision under both rules with IDs and codes only, and writes nothing" do
      cleared = unsealed_committed_run!
      held_employee = native_employee!(company, first_name: "Second", last_name: "Worker")
      held_run = in_company do
        create(:pay_period, company: company, start_date: Date.new(2026, 10, 21), end_date: Date.new(2026, 11, 3),
          pay_date: Date.new(2026, 11, 6), status: "draft")
      end
      in_company do
        held_run.payroll_items.create!(company: company, employee: held_employee, employment_type: "hourly", pay_rate: 20,
          hours_worked: 10, payment_delivery_method: "paper_check").calculate!
        held_run.update!(status: "calculated", calculated_at: Time.current, calculated_by_id: admin.id)
      end
      approve!(held_run)
      commit!(held_run)
      # Both runs were committed before anyone had a clock subject.
      clock_subject!(company, employee)
      shift!(clock_subject!(company, held_employee), Date.new(2026, 10, 28))

      counts_before = [ PayrollSourceSeal.count, AuditLog.count, PayPeriod.where(company_id: company.id).maximum(:updated_at) ]
      report = PayrollSourceHoldRuleShadowReport.new(company_ids: [ company.id ]).call

      expect(report).to include("setting" => "off", "companies_checked" => 1, "runs_checked" => 2)
      expect(report["runs"]).to contain_exactly(
        { "company_id" => company.id, "pay_period_id" => cleared.id, "status" => "committed", "run_purpose" => "regular",
          "off_code" => "payroll_source_unsealed", "on_code" => nil, "change" => "hold_removed" },
        { "company_id" => company.id, "pay_period_id" => held_run.id, "status" => "committed", "run_purpose" => "regular",
          "off_code" => "payroll_source_unsealed", "on_code" => "payroll_source_unconfirmed", "change" => "code_changed" }
      )
      expect(report["counts"]).to include("hold_removed" => 1, "code_changed" => 1, "on_payroll_source_unconfirmed" => 1)
      expect(JSON.generate(report)).not_to include(employee.last_name)
      expect([ PayrollSourceSeal.count, AuditLog.count, PayPeriod.where(company_id: company.id).maximum(:updated_at) ])
        .to eq(counts_before)
    end
  end

  describe "review follow-ups" do
    it "counts a current native_clock daily record with worked hours as time in the window, with no shift" do
      period = unsealed_committed_run!
      clock_subject!(company, employee)
      expect(release_decisions(period, "on")).to include(clear)

      TenantScope.as_system(reason: "spec") do
        create(:daily_time_record, employee: employee, company: company, work_date: Date.new(2026, 11, 10),
          source: DailyTimeRecord::NATIVE_CLOCK_SOURCE, ledger_key: DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY,
          actual_worked_hours: 4, scheduled_hours: 0, projection_fingerprint: "c" * 64)
      end
      expect(TimekeepingShift.where(company_id: company.id)).to be_empty
      expect(release_decisions(period, "on")).to include(held("payroll_source_unconfirmed"))
    end

    it "narrows a final paycheck run to the workers on it" do
      former = native_employee!(company, first_name: "Former", last_name: "Worker")
      period = unsealed_committed_run!
      period.update_columns(run_purpose: "final")
      shift!(clock_subject!(company, former), Date.new(2026, 11, 10))

      in_company do
        freshness = described_class.new(period.reload, hold_rule: "on")
        expect(freshness.release_scope.pluck(:id)).to match_array(freshness.send(:subjects_scope).pluck(:id))
      end
      expect(release_decisions(period, "on")).to include(clear)

      shift!(clock_subject!(company, employee), Date.new(2026, 11, 10))
      expect(release_decisions(period, "on")).to include(held("payroll_source_unconfirmed"))
    end

    it "applies the same rule to a voided run" do
      period = unsealed_committed_run!
      period.update_columns(correction_status: "voided")
      shift!(clock_subject!(company, employee), Date.new(2026, 11, 10))

      expect(release_decisions(period, "off")).to include(held("payroll_source_unsealed"))
      expect(release_decisions(period, "on")).to include(held("payroll_source_unconfirmed"))
    end

    it "does not hold one company's run for the same worker's time in another company" do
      period = unsealed_committed_run!
      other = native_company!(organization: organization, test_workspace_manifest: {
        "version" => 1, "purpose" => "demo", "demo_fixture_key" => "native-freshness-second"
      })
      other_admin = create(:user, company: other, organization: organization, role: "admin", name: "Avery Admin")
      twin = native_employee!(other)
      native_shift!(company: other, subject: clock_subject!(other, twin), activation: native_activation!(other, other_admin),
        work_date: Date.new(2026, 11, 10))

      expect(release_decisions(period, "on")).to include(clear)
      clock_subject!(company, employee)
      expect(release_decisions(period, "on")).to include(clear)
    end

    it "still refuses commit of a sealed run that pays no hours when its payable revision changed" do
      clock_subject!(company, employee)
      period = in_company do
        run = create(:pay_period, company: company, start_date: PayrollSourceFreshnessFixture::PERIOD_START,
          end_date: PayrollSourceFreshnessFixture::PERIOD_END, pay_date: PayrollSourceFreshnessFixture::PAY_DATE,
          status: "draft", run_purpose: "bonus")
        item = run.payroll_items.create!(company: company, employee: employee, employment_type: employee.employment_type,
          pay_rate: employee.pay_rate, hours_worked: 0, bonus: 500, payment_delivery_method: "paper_check")
        item.calculate!
        run.update!(status: "calculated", calculated_at: Time.current, calculated_by_id: admin.id)
        run
      end
      approve!(period)
      expect(PayrollSourceSeal.where(pay_period_id: period.id, stage: "staff_approval")).to exist
      # A recalculation after approval, without going through approval again.
      period.update_columns(calculated_at: period.reload.calculated_at + 1.minute)

      with_rule("on") do
        expect { commit!(period) }.to raise_error(PayPeriodLifecycleService::CommitConflict) { |e|
          expect(e.code).to eq("payroll_revision_changed")
        }
        status = in_company { described_class.new(period.reload).status_payload }
        expect(status).to include("state" => "stale", "code" => "payroll_revision_changed", "commit_allowed" => false)
      end
    end

    describe "client approval under the new rule" do
      around do |example|
        saved = ENV[DemoOutbound::ENV_KEY]
        ENV[DemoOutbound::ENV_KEY] = "casey.client@hold-rule.example"
        example.run
      ensure
        ENV[DemoOutbound::ENV_KEY] = saved
      end

      before { company.update!(client_payroll_approval_required: true) }

      let(:client_user) do
        create(:user, company: company, organization: organization, role: "client", name: "Casey Client",
          email: "casey.client@hold-rule.example").tap do |user|
          CompanyAssignment.create!(user: user, company: company, granted_by: admin)
        end
      end

      def client_approve!(period)
        in_company do
          package = period.reload.payroll_review_packages.current.first
          PayrollReview::RevisionService.new(pay_period: period, actor: client_user).approve!(
            approver: client_user, recorded_by: client_user, method: "client_portal",
            acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT, revision_id: package.id
          )
        end
      end

      # Approved before anyone had a clock subject: no staff seal.
      def approved_without_staff_seal!
        period = calculated_native_period!(company: company, employee: employee, actor: admin)
        approve!(period)
        expect(PayrollSourceSeal.where(pay_period_id: period.id)).to be_empty
        clock_subject!(company, employee)
        period.reload
      end

      def verify_client_approval(period, mode)
        with_rule(mode) { in_company { described_class.new(period.reload).verify_for_client_approval! } }
        nil
      rescue PayrollSourceFreshness::StaleError => e
        e.code
      end

      it "waits for the client, not commit, while approval is pending and there is no staff seal" do
        period = approved_without_staff_seal!

        status = with_rule("on") { in_company { described_class.new(period.reload).status_payload } }
        expect(status).to include("state" => "awaiting_client_approval", "code" => nil, "commit_allowed" => false,
          "message" => "Waiting for client approval of this payroll.")
      end

      it "allows client approval and then commit when nobody has time on the dates" do
        period = approved_without_staff_seal!
        expect(verify_client_approval(period, "off")).to eq("payroll_source_unsealed")
        expect(verify_client_approval(period, "on")).to be_nil

        with_rule("on") { client_approve! period }
        status = with_rule("on") { in_company { described_class.new(period.reload).status_payload } }
        expect(status).to include("state" => "fresh", "commit_allowed" => true)
        with_rule("on") { commit!(period) }
        expect(period.reload).to be_committed
      end

      it "refuses client approval when time is on the dates" do
        period = approved_without_staff_seal!
        shift!(clock_subject!(company, employee), Date.new(2026, 11, 10))

        expect(verify_client_approval(period, "on")).to eq(described_class::APPROVAL_TIME_CODE)
        expect(verify_client_approval(period, "off")).to eq("payroll_source_unsealed")
      end
    end
  end
end
