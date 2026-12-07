# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::NativePayApply do
  include NativeTimePayFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { native_pay_company!(organization: organization) }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin") }
  let(:setup) { native_pay_setup!(company, admin) }
  let(:ana) { native_pay_employee!(company, admin, setup[:group], first_name: "Ana", pay_rate: 20) }
  let(:ben) { native_pay_employee!(company, admin, setup[:group], first_name: "Ben", pay_rate: 22) }

  before do
    ensure_verified_test_tax_years(2026)
    travel_to Time.find_zone!("Pacific/Guam").local(2026, 12, 20, 9)
  end

  def shifts_for!(employee, dates, hours: 8)
    approved_native_shifts!(company: company, employee: employee, admin: admin, setup: setup, dates: dates, hours: hours)
  end

  def week_days(start)
    (0..4).map { |offset| start + 1 + offset } # Monday to Friday
  end

  it "applies reviewed Payroll time to a regular run with exact revisions and commits once" do
    shifts_for!(ana, week_days(NativeTimePayFixture::PERIOD_START) + [ Date.new(2026, 12, 12) ], hours: 8) # 48h in week one
    shifts_for!(ben, week_days(Date.new(2026, 12, 13)), hours: 8)
    authorize_native_pay!(company, admin)
    period = native_pay_period!(company)

    result = apply_native_time!(period, admin)

    expect(result.replayed).to be(false)
    TenantScope.with_company(company.id) do
      ana_item = period.payroll_items.find_by!(employee_id: ana.id)
      expect(ana_item).to have_attributes(hours_source_key: "payroll_time", timekeeping_source: "native_time")
      expect(ana_item.hours_worked.to_d).to eq(40)
      expect(ana_item.overtime_hours.to_d).to eq(8)
      expect(ana_item.payroll_time_allocations.native_clock.count).to eq(6)
      ben_item = period.payroll_items.find_by!(employee_id: ben.id)
      expect(ben_item.hours_worked.to_d).to eq(40)
      expect(ben_item.pay_rate.to_d).to eq(22)

      allocation = ana_item.payroll_time_allocations.native_clock.order(:work_date).first
      record = DailyTimeRecord.find(allocation.daily_time_record_id)
      expect(record).to have_attributes(ledger_key: "native_clock", superseded_at: nil)
      line = result.application.lines.find { |row| row["employee_id"] == ana.id }
      expect(line["days"].first).to include("daily_time_record_id" => record.id, "revision" => record.revision)
    end

    calculate_native_period!(period, admin)
    TenantScope.with_company(company.id) do
      native_lifecycle(period.reload, admin).approve!
      native_lifecycle(period.reload, admin).commit!
      expect(period.reload).to be_committed
      expect(PayrollSourceSeal.where(pay_period_id: period.id).pluck(:stage)).to contain_exactly("staff_approval", "commit")
      expect { native_lifecycle(period.reload, admin).commit! }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError)
      expect(period.payroll_items.find_by!(employee_id: ana.id).gross_pay.to_d).to eq(40 * 20 + 8 * 30)
    end
  end

  def apply_error(period, **options)
    apply_native_time!(period, admin, **options)
    raise "expected Payroll time to be refused"
  rescue described_class::Error => e
    e
  end

  def items(period)
    TenantScope.with_company(company.id) { period.payroll_items.reload.order(:employee_id).to_a }
  end

  def applications(period)
    TenantScope.with_company(company.id) { NativeTimePayApplication.where(pay_period_id: period.id).order(:id).to_a }
  end

  describe "final runs" do
    it "applies only to the workers on an explicitly selected final run and pays each native day once" do
      shifts_for!(ana, week_days(NativeTimePayFixture::PERIOD_START))
      shifts_for!(ben, week_days(NativeTimePayFixture::PERIOD_START))
      cara = native_pay_employee!(company, admin, setup[:group], first_name: "Cara")
      # Cara's unapproved shift is not on this final run, so it does not block it.
      native_pay_shift!(company: company, employee: cara, activation: setup[:activation], work_date: Date.new(2026, 12, 9))
      authorize_native_pay!(company, admin)
      final = native_pay_period!(company, run_purpose: "final")
      TenantScope.with_company(company.id) do
        final.payroll_items.create!(company: company, employee: ana, employment_type: "hourly", pay_rate: 20,
          payment_delivery_method: "paper_check")
      end

      result = apply_native_time!(final, admin)

      outcomes = result.application.lines.to_h { |line| [ line["employee_id"], line["outcome"] ] }
      expect(outcomes).to eq(ana.id => "applied", ben.id => "skipped_not_on_final_run", cara.id => "skipped_not_on_final_run")
      expect(items(final).map(&:employee_id)).to eq([ ana.id ])
      expect(items(final).first.hours_worked.to_d).to eq(40)

      calculate_native_period!(final, admin)
      TenantScope.with_company(company.id) do
        native_lifecycle(final.reload, admin).approve!
        native_lifecycle(final.reload, admin).commit!
      end
      expect(final.reload).to be_committed

      regular = native_pay_period!(company)
      TenantScope.with_company(company.id) do
        PayPeriodExcludedEmployee.create!(pay_period: regular, employee: cara, reason: "Paid separately", excluded_by: admin)
      end
      error = apply_error(regular)
      expect(error.code).to eq("already_on_another_run")
      expect(error.status).to eq(:conflict)
      expect(error.details["blockers"].map { |row| row["employee_id"] }).to eq([ ana.id ])
      expect(items(regular)).to be_empty
    end
  end

  describe "repeats and conflicting writes" do
    let(:period) { native_pay_period!(company) }

    before do
      shifts_for!(ana, week_days(NativeTimePayFixture::PERIOD_START))
      authorize_native_pay!(company, admin)
    end

    it "replays the same request and refuses a reused key for different time" do
      digest = project_native_time!(company, admin, period).dig("manifest", "manifest_digest")
      first = apply_native_time!(period, admin, digest: digest, key: "apply-once-1234")
      again = apply_native_time!(period, admin, digest: digest, key: "apply-once-1234")
      other_key = apply_native_time!(period, admin, digest: digest, key: "apply-twice-5678")

      expect(first.replayed).to be(false)
      expect(again).to have_attributes(replayed: true, application: first.application)
      expect(other_key).to have_attributes(replayed: true, application: first.application)
      expect(applications(period).size).to eq(1)
      expect(items(period).size).to eq(1)
      TenantScope.with_company(company.id) do
        expect(PayrollTimeAllocation.native_clock.where(payroll_item_id: items(period).first.id).count).to eq(5)
      end

      error = apply_error(period, digest: "f" * 64, key: "apply-once-1234")
      expect([ error.code, error.status ]).to eq([ "idempotency_key_reused", :conflict ])
    end

    it "refuses a stale manifest and keeps the hours already applied" do
      first = apply_native_time!(period, admin)
      reviewed = first.application.manifest_digest
      shifts_for!(ben, [ Date.new(2026, 12, 14) ])

      error = apply_error(period, digest: reviewed)

      expect([ error.code, error.status ]).to eq([ "stale_manifest", :conflict ])
      expect(items(period).map(&:employee_id)).to eq([ ana.id ])
      expect(applications(period).size).to eq(1)
    end

    it "keeps one owner when a run already has hours from another source" do
      item = TenantScope.with_company(company.id) do
        period.payroll_items.create!(company: company, employee: ana, employment_type: "hourly", pay_rate: 20,
          hours_worked: 32, hours_source_key: "manual", payment_delivery_method: "paper_check")
      end
      digest = project_native_time!(company, admin, period).dig("manifest", "manifest_digest")

      conflict = begin
        apply_native_time!(period, admin, digest: digest)
      rescue HoursSources::Write::Conflict => e
        e
      end
      expect(conflict.details).to include(saved_source: "Manual entry", incoming_source: "Payroll time", can_replace: true)
      expect(item.reload.hours_worked.to_d).to eq(32)
      expect(applications(period)).to be_empty

      choices = { ana.id.to_s => { "choice" => "replace", "token" => conflict.details[:token] } }
      result = apply_native_time!(period, admin, digest: digest, choices: choices)
      expect(result.application.lines.first).to include("outcome" => "applied", "previous_source" => "manual",
        "previous_regular_hours" => "32.0")
      expect(item.reload).to have_attributes(hours_source_key: "payroll_time")
      expect(item.hours_worked.to_d).to eq(40)
    end

    it "refuses a manual overwrite of Payroll time hours and keeps the applied evidence" do
      apply_native_time!(period, admin)
      item = items(period).first

      TenantScope.with_company(company.id) do
        expect {
          HoursSources::Write.new(actor: admin, choices: {}, operation: "manual").accept?(item.reload, source: "manual")
        }.to raise_error(HoursSources::Write::Conflict) { |error|
          expect(error.details).to include(can_replace: false, replacement_hold: described_class::REPLACEMENT_HOLD)
        }
      end
      expect(item.reload.hours_worked.to_d).to eq(40)
      TenantScope.with_company(company.id) do
        expect(item.payroll_time_allocations.native_clock.count).to eq(5)
      end
    end

    it "blocks time that is not approved yet" do
      native_pay_shift!(company: company, employee: ben, activation: setup[:activation], work_date: Date.new(2026, 12, 15))

      error = apply_error(period)

      expect(error.code).to eq("apply_blocked")
      expect(error.details["blockers"]).to contain_exactly(include("employee_id" => ben.id, "code" => "unreviewed_time"))
      expect(items(period)).to be_empty
    end

    it "refuses time outside the actor's review groups so nobody is left out" do
      other_group = TenantScope.with_company(company.id) do
        TimekeepingReviewGroup.create!(company: company, name: "Prep", code: "PREP", status: "active", created_by_user: admin)
      end
      manager = create(:user, role: :manager, organization: organization, company: company, explicit_company_assignments: true)
      CompanyAssignment.create!(user: manager, company: company, granted_by: admin)
      TenantScope.with_company(company.id) do
        TimekeepingReviewGroupReviewer.create!(company: company, review_group: setup[:group], user: manager,
          assigned_by_user: admin, assigned_at: Time.current, status: "active")
        TimekeepingReviewGroupReviewer.create!(company: company, review_group: other_group, user: admin,
          assigned_by_user: admin, assigned_at: Time.current, status: "active")
      end
      cara = native_pay_employee!(company, admin, other_group, first_name: "Cara")
      approved_native_shifts!(company: company, employee: cara, admin: admin, setup: setup.merge(group: other_group),
        dates: [ Date.new(2026, 12, 8) ])
      project_native_time!(company, admin, period)

      error = begin
        apply_native_time!(period, manager)
      rescue described_class::Error => e
        e
      end

      expect([ error.code, error.status ]).to eq([ "outside_review_scope", :forbidden ])
      expect(items(period)).to be_empty
    end
  end

  describe "dark-merge fences" do
    before { shifts_for!(ana, week_days(NativeTimePayFixture::PERIOD_START)) }

    it "keeps a preview-only company preview-only" do
      period = native_pay_period!(company)
      error = apply_error(period)
      expect([ error.code, error.status ]).to eq([ "not_authorized_for_period", :forbidden ])
      expect(described_class.availability(period)).to eq("enabled" => false, "reason" => "not_authorized_for_period")
      expect(items(period)).to be_empty
    end

    it "refuses a period that starts before the dated ownership, ends after it, or was revoked" do
      period = native_pay_period!(company)
      authorization = authorize_native_pay!(company, admin, starts_on: Date.new(2026, 12, 10))
      expect(apply_error(period).code).to eq("not_authorized_for_period")

      TenantScope.with_company(company.id) do
        Timekeeping::NativePayOwnership.new(actor: admin).revoke!(authorization_id: authorization.id,
          reason: "Wrong start date for the rehearsal")
      end
      authorize_native_pay!(company, admin, starts_on: Date.new(2026, 11, 1), ends_on: Date.new(2026, 12, 18))
      expect(apply_error(period).code).to eq("not_authorized_for_period")
      expect(items(period)).to be_empty
    end

    it "refuses a switched-off or non-demo company with the preview's 404" do
      authorize_native_pay!(company, admin)
      period = native_pay_period!(company)
      TenantScope.with_company(company.id) do
        ModuleSwitch.turn_off!(company, Timekeeping::ShiftReview::SWITCH_KEY, actor: admin,
          expected_id: CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::ShiftReview::SWITCH_KEY).id,
          reason: "Switch off the rehearsal")
      end
      expect([ apply_error(period, digest: "a" * 64).code, apply_error(period, digest: "a" * 64).status ])
        .to eq([ "module_switched_off", :not_found ])

      real = create(:company, organization: organization, name: "Real Client", payroll_environment: "live")
      real_period = TenantScope.with_company(real.id) do
        create(:pay_period, company: real, start_date: NativeTimePayFixture::PERIOD_START,
          end_date: NativeTimePayFixture::PERIOD_END, pay_date: NativeTimePayFixture::PAY_DATE, status: "draft")
      end
      error = begin
        apply_native_time!(real_period, admin, digest: "a" * 64)
      rescue described_class::Error => e
        e
      end
      expect(error.code).to eq("module_switched_off")
      expect(described_class.availability(real_period)).to eq("enabled" => false, "reason" => "phone_clock_off")
    end

    it "refuses approved, committed and other off-cycle runs" do
      authorize_native_pay!(company, admin)
      bonus = native_pay_period!(company, run_purpose: "bonus")
      expect(apply_error(bonus).code).to eq("run_not_eligible")

      period = native_pay_period!(company)
      apply_native_time!(period, admin)
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) { native_lifecycle(period.reload, admin).approve! }
      error = apply_error(period)
      expect([ error.code, error.status ]).to eq([ "payroll_approved", :conflict ])

      TenantScope.with_company(company.id) { native_lifecycle(period.reload, admin).commit! }
      expect(apply_error(period).code).to eq("payroll_committed")
    end

    it "refuses to authorize a real client" do
      real = create(:company, organization: organization, name: "Real Client", payroll_environment: "live")
      expect {
        TenantScope.with_company(real.id) do
          Timekeeping::NativePayOwnership.new(actor: admin).authorize!(company: real, expected_company_name: "Real Client",
            starts_on: "2026-12-06", reason: "Should never be allowed for a real client")
        end
      }.to raise_error(Timekeeping::NativePayOwnership::Error, /demo company/)
      expect(NativeTimePayAuthorization.where(company_id: real.id)).to be_empty
    end
  end

  describe "approval freshness (p2.10)" do
    it "blocks commit after approved time changes, then re-applies the new revisions and keeps prior evidence" do
      shifts_for!(ana, week_days(NativeTimePayFixture::PERIOD_START))
      authorize_native_pay!(company, admin)
      period = native_pay_period!(company)
      first = apply_native_time!(period, admin)
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) { native_lifecycle(period.reload, admin).approve! }

      shifts_for!(ana, [ Date.new(2026, 12, 15) ])
      project_native_time!(company, admin, period)
      expect {
        TenantScope.with_company(company.id) { native_lifecycle(period.reload, admin).commit! }
      }.to raise_error(PayPeriodLifecycleService::CommitConflict) { |error| expect(error.code).to eq("payroll_source_changed") }

      TenantScope.with_company(company.id) { native_lifecycle(period.reload, admin).unapprove!(reason: "Recalculate with the late shift") }
      second = apply_native_time!(period, admin)
      expect(second.application.id).not_to eq(first.application.id)
      expect(items(period).first.hours_worked.to_d).to eq(48)
      expect(applications(period).map(&:id)).to eq([ first.application.id, second.application.id ])

      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) do
        native_lifecycle(period.reload, admin).approve!
        native_lifecycle(period.reload, admin).commit!
      end
      expect(period.reload).to be_committed
      expect(PayrollSourceSeal.where(pay_period_id: period.id).pluck(:stage))
        .to eq(%w[staff_approval staff_approval commit])
    end
  end
end
