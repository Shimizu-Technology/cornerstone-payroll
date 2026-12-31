# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::NativePayApply do
  include NativeTimePayFixture
  include OwnershipFenceStub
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

    it "waits for a raise on the client's files" do
      sender = create(:user, organization: organization, company: company, role: :org_admin)
      files = TenantScope.with_company(company.id) { client_asks_for_raise!(period, ana, sender: sender) }
      error = apply_error(period)
      expect([ error.code, error.status ]).to eq([ "raises_waiting", :conflict ])
      expect(error.message).to include(PayrollSubmissionHelpers::RAISE_STILL_WAITING)
      expect(items(period)).to be_empty

      TenantScope.with_company(company.id) { decline_client_raise!(files, actor: admin) }
      apply_native_time!(period, admin)
      expect(items(period).map(&:employee_id)).to eq([ ana.id ])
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

  describe "period ownership fence (p3.16)" do
    before { shifts_for!(ana, week_days(NativeTimePayFixture::PERIOD_START)) }

    let!(:authorization) { authorize_native_pay!(company, admin) }
    let(:period) { native_pay_period!(company) }

    %w[legacy_only activating_native rolling_back_to_legacy].each do |state|
      it "refuses Payroll time while the fence says #{state}" do
        period
        digest = TenantScope.with_company(company.id) { project_native_time!(company, admin, period).dig("manifest", "manifest_digest") }
        reads = stub_ownership_fence!(state)
        expect(described_class.availability(period)).to include("enabled" => false, "reason" => "ownership_fence_not_native")
        # The p3.16 fence also closes the hours projection itself, except
        # while a rollback lets native periods drain.
        if state == "rolling_back_to_legacy"
          expect { project_native_time!(company, admin, period) }.not_to raise_error
        else
          expect { project_native_time!(company, admin, period) }
            .to raise_error(Timekeeping::ShiftReview::ConflictError) { |e| expect(e.code).to eq(Timekeeping::PeriodOwnershipFence::BLOCKED_CODE) }
        end

        error = apply_error(period, digest: digest)
        expect([ error.code, error.status ]).to eq([ "ownership_fence_not_native", :conflict ])
        expect(items(period)).to be_empty
        expect(applications(period)).to be_empty
        expect(reads).to include([ company.id, "FOR SHARE" ])
      end
    end

    it "applies while the fence says native_active, reading it FOR SHARE under the apply's locks" do
      period
      reads = stub_ownership_fence!("native_active")
      expect(described_class.availability(period)).to include("enabled" => true)

      result = apply_native_time!(period, admin)
      expect(result.replayed).to be(false)
      expect(items(period).map(&:hours_source_key)).to eq([ "payroll_time" ])
      expect(reads.last).to eq([ company.id, "FOR SHARE" ])
    end

    describe "dated ownership under a native_active fence" do
      def read_only_preview(period)
        TenantScope.with_company(company.id) do
          Timekeeping::NativeHoursWorksheetPreview.new.preview(company: company, actor: admin, pay_period_id: period.id,
            persist: false, request_method: "GET", action_name: "show")
        end
      end

      {
        "a legacy period (it ends before the date)" => NativeTimePayFixture::PERIOD_END + 1,
        "a period spanning the date" => NativeTimePayFixture::PERIOD_START + 3
      }.each do |label, effective_on|
        it "refuses #{label}, in apply and in the read-only preview apply uses" do
          period
          digest = TenantScope.with_company(company.id) { project_native_time!(company, admin, period).dig("manifest", "manifest_digest") }
          stub_ownership_fence!("native_active", effective_on: effective_on)

          expect(described_class.availability(period)).to include("enabled" => false, "reason" => "period_not_native_owned")
          expect { read_only_preview(period) }
            .to raise_error(Timekeeping::ShiftReview::ConflictError) { |e| expect(e.code).to eq(Timekeeping::PeriodOwnershipFence::BLOCKED_CODE) }
          error = apply_error(period, digest: digest)
          expect([ error.code, error.status ]).to eq([ "period_not_native_owned", :conflict ])
          expect(items(period)).to be_empty
          expect(applications(period)).to be_empty
        end
      end

      it "applies a native period that starts on the date" do
        period
        stub_ownership_fence!("native_active", effective_on: NativeTimePayFixture::PERIOD_START)

        expect(described_class.availability(period)).to include("enabled" => true)
        expect(read_only_preview(period).dig("manifest", "manifest_digest")).to be_present
        expect(apply_native_time!(period, admin).replayed).to be(false)
        expect(items(period).map(&:hours_source_key)).to eq([ "payroll_time" ])
      end
    end

    it "re-reads the fence under the apply's locks and refuses an ownership change since the availability check" do
      period
      digest = TenantScope.with_company(company.id) { project_native_time!(company, admin, period).dig("manifest", "manifest_digest") }
      reads = stub_ownership_fence!("native_active", "rolling_back_to_legacy")
      expect(described_class.availability(period)).to include("enabled" => true)

      error = apply_error(period, digest: digest)
      expect([ error.code, error.status ]).to eq([ "ownership_fence_not_native", :conflict ])
      expect(reads).to eq([ [ company.id, nil ], [ company.id, "FOR SHARE" ] ])
      expect(items(period)).to be_empty
    end

    it "refuses a company with no fence row yet while it still has an active external time source" do
      period
      digest = TenantScope.with_company(company.id) { project_native_time!(company, admin, period).dig("manifest", "manifest_digest") }
      reads = stub_ownership_fence!(nil)
      # A demo company can't hold a source row (the database refuses it), and
      # only a demo can pay with Payroll time yet, so the source read is stubbed.
      source_reads = []
      allow(described_class).to receive(:external_source_active?) do |target, lock: nil|
        source_reads << [ target.id, lock ]
        true
      end
      expect(described_class.availability(period)).to include("enabled" => false, "reason" => "ownership_fence_not_native")

      error = apply_error(period, digest: digest)
      expect([ error.code, error.status ]).to eq([ "ownership_fence_not_native", :conflict ])
      expect(reads.last).to eq([ company.id, "FOR SHARE" ])
      expect(source_reads).to eq([ [ company.id, nil ], [ company.id, "FOR SHARE" ] ])
      expect(items(period)).to be_empty
      expect(applications(period)).to be_empty
    end

    it "lets a company with no fence row and no active external time source apply" do
      period
      stub_ownership_fence!(nil)
      expect(TimeTrackingSource.active.where(company_id: company.id)).not_to exist
      expect(described_class.availability(period)).to include("enabled" => true)

      expect(apply_native_time!(period, admin).replayed).to be(false)
      expect(items(period).map(&:hours_source_key)).to eq([ "payroll_time" ])
    end

    it "fails closed when the fence lookup errors instead of treating the fence as absent" do
      period
      digest = TenantScope.with_company(company.id) { project_native_time!(company, admin, period).dig("manifest", "manifest_digest") }
      stub_ownership_fence!("native_active", error: ActiveRecord::StatementInvalid.new("fence read failed"))

      expect { described_class.availability(period) }.to raise_error(ActiveRecord::StatementInvalid)
      expect { apply_native_time!(period, admin, digest: digest) }.to raise_error(ActiveRecord::StatementInvalid)
      expect(items(period)).to be_empty
      expect(applications(period)).to be_empty
    end
  end

  describe "projection persistence under a native_active fence (p3.16)" do
    include PeriodOwnershipFenceHelpers

    # Wednesday December 16 is the date; its Sunday workweek starts December 13.
    let(:effective_on) { Date.new(2026, 12, 16) }
    let(:period) { native_pay_period!(company, start_date: effective_on, end_date: Date.new(2026, 12, 19), pay_date: Date.new(2026, 12, 24)) }

    def native_record_dates
      TenantScope.with_company(company.id) do
        DailyTimeRecord.current.where(company_id: company.id, ledger_key: DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY).order(:work_date).pluck(:work_date)
      end
    end

    before { shifts_for!(ana, [ Date.new(2026, 12, 14), Date.new(2026, 12, 15), effective_on, Date.new(2026, 12, 17) ]) }

    it "without a fence, persists every approved day of the expanded workweek" do
      project_native_time!(company, admin, period)
      expect(native_record_dates).to eq([ Date.new(2026, 12, 14), Date.new(2026, 12, 15), effective_on, Date.new(2026, 12, 17) ])
    end

    it "reads the whole workweek but persists native records only for native-owned dates" do
      force_fence!(company, admin, state: "native_active", effective_on: effective_on)
      project_native_time!(company, admin, period)
      expect(native_record_dates).to eq([ effective_on, Date.new(2026, 12, 17) ])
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

    it "refuses to authorize a real client that hasn't opted in with cutoff notices" do
      real = create(:company, organization: organization, name: "Real Client", payroll_environment: "live")
      expect {
        TenantScope.with_company(real.id) do
          Timekeeping::NativePayOwnership.new(actor: admin).authorize!(company: real, expected_company_name: "Real Client",
            starts_on: "2026-12-06", reason: "Should never be allowed for a real client")
        end
      }.to raise_error(Timekeeping::NativePayOwnership::Error, /Turn on cutoff notices/)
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
      expect(PayrollSourceSeal.where(pay_period_id: period.id).order(:id).pluck(:stage))
        .to eq(%w[staff_approval staff_approval commit])
    end
  end

  describe "applied Payroll time stays tied to the time it was applied from" do
    let(:period) { native_pay_period!(company) }
    let!(:authorization) do
      setup
      authorize_native_pay!(company, admin)
    end

    before { shifts_for!(ana, week_days(NativeTimePayFixture::PERIOD_START)) }

    def approve_error(period)
      TenantScope.with_company(company.id) { native_lifecycle(period.reload, admin).approve! }
      raise "expected approval to be refused"
    rescue PayPeriodLifecycleService::InvalidTransitionError => e
      e
    end

    def revoke!(authorization, reason: "Revoked after the rehearsal period closed")
      TenantScope.with_company(company.id) do
        Timekeeping::NativePayOwnership.new(actor: admin).revoke!(authorization_id: authorization.id, reason: reason)
      end
    end

    it "refuses approval after approved time changed since the apply, until Payroll time is applied again" do
      first = apply_native_time!(period, admin)
      shifts_for!(ana, [ Date.new(2026, 12, 15) ])
      project_native_time!(company, admin, period)
      calculate_native_period!(period, admin)

      error = approve_error(period)

      expect(error.message).to include("Apply Payroll time again")
      expect(period.reload).to be_calculated
      expect(items(period).first.hours_worked.to_d).to eq(40)

      second = apply_native_time!(period, admin)
      expect(second.application.id).not_to eq(first.application.id)
      expect(items(period).first.hours_worked.to_d).to eq(48)
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) { native_lifecycle(period.reload, admin).approve! }
      expect(period.reload).to be_approved
    end

    it "stops approving an applied run once its authorization is revoked, and needs a new apply after it is restored" do
      first = apply_native_time!(period, admin)
      calculate_native_period!(period, admin)
      revoke!(authorization)

      error = approve_error(period)
      expect(error.message).to include("no longer authorized")
      expect(error.message).not_to include("Remove")

      second_authorization = authorize_native_pay!(company, admin)
      # The old application recorded a revoked authorization, so restoring one is not enough.
      expect(approve_error(period).message).to include("authorized again").and include("Apply Payroll time again")

      second = apply_native_time!(period, admin)
      expect(second.replayed).to be(false)
      expect(second.application.id).not_to eq(first.application.id)
      expect(second.application.native_time_pay_authorization_id).to eq(second_authorization.id)
      expect(applications(period).map(&:id)).to eq([ first.application.id, second.application.id ])
      expect(apply_native_time!(period, admin).replayed).to be(true)
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) { native_lifecycle(period.reload, admin).approve! }

      revoke!(second_authorization, reason: "Revoked again before commit")
      expect {
        TenantScope.with_company(company.id) { native_lifecycle(period.reload, admin).commit! }
      }.to raise_error(PayPeriodLifecycleService::CommitConflict) { |error| expect(error.code).to eq("payroll_time_not_authorized") }
      expect(period.reload).to be_approved
    end

    it "reports an approved run that lost its authorization as not ready to commit" do
      apply_native_time!(period, admin)
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) { native_lifecycle(period.reload, admin).approve! }
      status = TenantScope.with_company(company.id) { PayrollSourceFreshness.new(period.reload).status_payload }
      expect(status).to include("state" => "fresh", "commit_allowed" => true)

      revoke!(authorization)

      status = TenantScope.with_company(company.id) { PayrollSourceFreshness.new(period.reload).status_payload }
      expect(status).to include("state" => "stale", "code" => "payroll_time_not_authorized", "commit_allowed" => false)
      expect(status["message"]).to include("Restore the authorization").and include("apply Payroll time again")
      expect(status["message"]).not_to include("Remove")
    end

    it "refuses approval when the pay rate no longer matches the rate Payroll time was reviewed at" do
      apply_native_time!(period, admin)
      calculate_native_period!(period, admin)
      item = items(period).first
      TenantScope.with_company(company.id) { item.update_columns(pay_rate: 25) }

      expect(approve_error(period).message).to include("Pay setup changed").and include("apply Payroll time again")
      status = TenantScope.with_company(company.id) { PayrollSourceFreshness.new(period.reload).status_payload }
      expect(status).to include("commit_allowed" => false)

      # Applying again rewrites the reviewed rate, and approval goes ahead.
      apply_native_time!(period, admin)
      expect(items(period).first.pay_rate.to_d).to eq(20)
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) { native_lifecycle(period.reload, admin).approve! }
      expect(period.reload).to be_approved
    end
  end

  describe "one owner per native day across voids, reversals and corrections" do
    let(:regular) { native_pay_period!(company) }
    let(:final) { native_pay_period!(company, run_purpose: "final") }
    let(:rollback) { AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION) }

    before do
      shifts_for!(ana, week_days(NativeTimePayFixture::PERIOD_START))
      authorize_native_pay!(company, admin)
      TenantScope.with_company(company.id) do
        final.payroll_items.create!(company: company, employee: ana, employment_type: "hourly", pay_rate: 20,
          payment_delivery_method: "paper_check")
      end
      apply_native_time!(final, admin)
      calculate_native_period!(final, admin)
      TenantScope.with_company(company.id) do
        native_lifecycle(final.reload, admin).approve!
        native_lifecycle(final.reload, admin).commit!
      end
    end

    def final_item
      TenantScope.with_company(company.id) { final.payroll_items.find_by!(employee_id: ana.id) }
    end

    def void_final!
      TenantScope.with_company(company.id) do
        PayPeriodCorrectionService.void!(authorization: rollback, pay_period: final.reload, actor: admin,
          reason: "Void the rehearsal run", acknowledge_later_runs: true)
      end
    end

    it "keeps a paper-check void on the day, because the wages are still owed" do
      TenantScope.with_company(company.id) do
        final_item.void!(user: admin, reason: "Check lost in the mail", payroll_obligation_retained: true)
      end
      expect(final_item.reload).to have_attributes(voided: true, payroll_reversed_at: nil)

      expect(apply_error(regular).code).to eq("already_on_another_run")
      expect(items(regular)).to be_empty
    end

    it "frees the day once the paycheck is financially reversed" do
      TenantScope.with_company(company.id) do
        ReversePaycheckService.call(payroll_item: final_item, actor: admin, reason: "Paid the wrong worker")
      end
      expect(final_item.reload.payroll_reversed_at).to be_present

      expect(apply_native_time!(regular, admin).replayed).to be(false)
      expect(items(regular).map(&:employee_id)).to eq([ ana.id ])
    end

    it "frees the day when the payroll is voided without a correction run" do
      void_final!
      expect(final.reload).to be_voided

      expect(apply_native_time!(regular, admin).replayed).to be(false)
      expect(items(regular).first.hours_worked.to_d).to eq(40)
    end

    it "refuses a correction run that would pay days a later run has since taken from the voided payroll" do
      void_final!
      expect(apply_native_time!(regular, admin).replayed).to be(false)

      expect {
        TenantScope.with_company(company.id) do
          PayPeriodCorrectionService.create_correction_run!(source_pay_period: final.reload, actor: admin,
            reason: "Redo the rehearsal run")
        end
      }.to raise_error(PayPeriodCorrectionService::NativeTimeClaimedError, /already paid on payroll ##{regular.id}/)
      expect(final.reload.superseded_by_id).to be_nil

      # Once the later run drops the worker, the redo can go ahead.
      TenantScope.with_company(company.id) { regular.payroll_items.where(employee_id: ana.id).destroy_all }
      correction = TenantScope.with_company(company.id) do
        PayPeriodCorrectionService.create_correction_run!(source_pay_period: final.reload, actor: admin,
          reason: "Redo the rehearsal run")
      end
      expect(final.reload.superseded_by_id).to eq(correction.id)
    end

    it "refuses a second correction run that would copy hours whose native days a later run has taken" do
      void_final!
      first_redo = TenantScope.with_company(company.id) do
        PayPeriodCorrectionService.create_correction_run!(source_pay_period: final.reload, actor: admin,
          reason: "Redo the rehearsal run")
      end
      calculate_native_period!(first_redo, admin)
      TenantScope.with_company(company.id) do
        native_lifecycle(first_redo.reload, admin).approve!
        native_lifecycle(first_redo.reload, admin).commit!
        PayPeriodCorrectionService.void!(authorization: rollback, pay_period: first_redo.reload, actor: admin,
          reason: "Void the redo too", acknowledge_later_runs: true)
      end
      expect(first_redo.reload).to be_voided
      # The redo copied hours without native claims, so only the first payroll holds them.
      TenantScope.with_company(company.id) do
        expect(PayrollTimeAllocation.native_clock.where(payroll_item_id: first_redo.payroll_items.select(:id))).to be_empty
      end
      expect(apply_native_time!(regular, admin).replayed).to be(false)

      expect {
        TenantScope.with_company(company.id) do
          PayPeriodCorrectionService.create_correction_run!(source_pay_period: first_redo.reload, actor: admin,
            reason: "Redo the redo")
        end
      }.to raise_error(PayPeriodCorrectionService::NativeTimeClaimedError, /already paid on payroll ##{regular.id}/)
      expect(first_redo.reload.superseded_by_id).to be_nil
    end

    it "refuses a correction run when the correction chain is longer than the lineage check can walk" do
      void_final!
      first_redo = TenantScope.with_company(company.id) do
        PayPeriodCorrectionService.create_correction_run!(source_pay_period: final.reload, actor: admin,
          reason: "Redo the rehearsal run")
      end
      calculate_native_period!(first_redo, admin)
      TenantScope.with_company(company.id) do
        native_lifecycle(first_redo.reload, admin).approve!
        native_lifecycle(first_redo.reload, admin).commit!
        PayPeriodCorrectionService.void!(authorization: rollback, pay_period: first_redo.reload, actor: admin,
          reason: "Void the redo too", acknowledge_later_runs: true)
      end
      stub_const("PayPeriodCorrectionService::MAX_CORRECTION_LINEAGE_DEPTH", 1)

      expect {
        TenantScope.with_company(company.id) do
          PayPeriodCorrectionService.create_correction_run!(source_pay_period: first_redo.reload, actor: admin,
            reason: "Redo the redo")
        end
      }.to raise_error(PayPeriodCorrectionService::NativeTimeClaimedError, /corrected too many times/)
      expect(first_redo.reload.superseded_by_id).to be_nil

      # Two levels cover the whole chain (the redo and the payroll it corrects).
      stub_const("PayPeriodCorrectionService::MAX_CORRECTION_LINEAGE_DEPTH", 2)
      redo_of_redo = TenantScope.with_company(company.id) do
        PayPeriodCorrectionService.create_correction_run!(source_pay_period: first_redo.reload, actor: admin,
          reason: "Redo the redo")
      end
      expect(first_redo.reload.superseded_by_id).to eq(redo_of_redo.id)
    end

    it "keeps the day with the correction run that replaces a voided payroll (void and redo)" do
      void_final!
      correction = TenantScope.with_company(company.id) do
        PayPeriodCorrectionService.create_correction_run!(source_pay_period: final.reload, actor: admin,
          reason: "Redo the rehearsal run")
      end
      expect(final.reload.superseded_by_id).to eq(correction.id)

      error = apply_error(regular)
      expect(error.code).to eq("already_on_another_run")
      expect(error.details["blockers"].first["message"]).to include("##{correction.id}")
      expect(items(regular)).to be_empty

      # Dropping the worker from the correction run releases the day.
      TenantScope.with_company(company.id) { correction.payroll_items.where(employee_id: ana.id).destroy_all }
      expect(apply_native_time!(regular, admin).replayed).to be(false)
    end
  end

  describe "workers outside the actor's review scope" do
    let(:period) { native_pay_period!(company) }
    let(:other_group) do
      TenantScope.with_company(company.id) do
        TimekeepingReviewGroup.create!(company: company, name: "Prep", code: "PREP", status: "active", created_by_user: admin)
      end
    end
    let(:manager) do
      user = create(:user, role: :manager, organization: organization, company: company, explicit_company_assignments: true)
      CompanyAssignment.create!(user: user, company: company, granted_by: admin)
      TenantScope.with_company(company.id) do
        TimekeepingReviewGroupReviewer.create!(company: company, review_group: setup[:group], user: user,
          assigned_by_user: admin, assigned_at: Time.current, status: "active")
        TimekeepingReviewGroupReviewer.create!(company: company, review_group: other_group, user: admin,
          assigned_by_user: admin, assigned_at: Time.current, status: "active")
      end
      user
    end
    let(:cara) { native_pay_employee!(company, admin, other_group, first_name: "Cara") }

    before do
      shifts_for!(ana, week_days(NativeTimePayFixture::PERIOD_START))
      authorize_native_pay!(company, admin)
      manager
      cara
      project_native_time!(company, admin, period)
    end

    def guam(date, hour)
      Time.find_zone!(NativeTimePayFixture::GUAM).local(date.year, date.month, date.day, hour).utc
    end

    def raw_shift!(employee, in_at:, out_at:, in_date:, out_date:)
      TenantScope.with_company(company.id) do
        subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee.id)
        TimekeepingShift.create!(company: company, clock_subject: subject, module_switch: setup[:activation],
          status: "completed", entry_source: "phone", timezone: NativeTimePayFixture::GUAM, clocked_in_at: in_at,
          clocked_out_at: out_at, clock_in_work_date: in_date, clock_out_work_date: out_date,
          workweek_started_on: in_date - in_date.wday.days, paid_break_seconds: 0, unpaid_break_seconds: 0,
          worked_seconds: (out_at - in_at).to_i)
      end
    end

    def manager_apply_error
      apply_native_time!(period, manager)
      raise "expected Payroll time to be refused"
    rescue described_class::Error => e
      e
    end

    it "blocks when an out-of-scope worker's overnight shift began the day before the period" do
      raw_shift!(cara, in_at: guam(Date.new(2026, 12, 5), 22), out_at: guam(Date.new(2026, 12, 6), 6),
        in_date: Date.new(2026, 12, 5), out_date: Date.new(2026, 12, 6))

      error = manager_apply_error

      expect([ error.code, error.status ]).to eq([ "outside_review_scope", :forbidden ])
      expect(error.details).to include("missing_employee_count" => 1)
      expect(items(period)).to be_empty
    end

    it "does not block on an out-of-scope worker whose shift ended at the opening midnight and paid nothing in the period" do
      raw_shift!(cara, in_at: guam(Date.new(2026, 12, 5), 16), out_at: guam(Date.new(2026, 12, 6), 0),
        in_date: Date.new(2026, 12, 5), out_date: Date.new(2026, 12, 6))

      result = apply_native_time!(period, manager)

      expect(result.replayed).to be(false)
      expect(items(period).map(&:employee_id)).to eq([ ana.id ])
    end

    it "does not block on an out-of-scope worker whose corrected shift ends at the opening midnight" do
      shift = raw_shift!(cara, in_at: guam(Date.new(2026, 12, 5), 16), out_at: guam(Date.new(2026, 12, 5), 23),
        in_date: Date.new(2026, 12, 5), out_date: Date.new(2026, 12, 5))
      TenantScope.with_company(company.id) do
        TimekeepingShiftCorrection.create!(company: company, clock_subject: shift.clock_subject, shift: shift,
          module_switch: setup[:activation], review_group: other_group, actor_user: admin, revision_number: 1,
          corrected_clocked_in_at: guam(Date.new(2026, 12, 5), 16), corrected_clocked_out_at: guam(Date.new(2026, 12, 6), 0),
          corrected_clock_in_work_date: Date.new(2026, 12, 5), corrected_clock_out_work_date: Date.new(2026, 12, 6),
          corrected_workweek_started_on: Date.new(2026, 11, 29), corrected_worked_seconds: 8 * 3600,
          reason: "Forgot to clock out at midnight", action_key: "native-pay-midnight-#{SecureRandom.hex(4)}",
          request_fingerprint: Digest::SHA256.hexdigest("native-pay-midnight"), recorded_at: Time.current)
      end

      result = apply_native_time!(period, manager)

      expect(result.replayed).to be(false)
      expect(items(period).map(&:employee_id)).to eq([ ana.id ])
    end

    it "refuses a worker whose other workweek of the period sits with a review group the actor cannot see" do
      TenantScope.with_company(company.id) do
        subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: ana.id)
        moved_at = guam(Date.new(2026, 12, 13), 0)
        TimekeepingWorkerAssignment.where(clock_subject_id: subject.id).update_all(
          status: "superseded", superseded_at: moved_at, superseded_by_user_id: admin.id
        )
        TimekeepingWorkerAssignment.create!(company: company, clock_subject: subject, employee: ana,
          review_group: other_group, version: 2, assigned_at: moved_at, assigned_by_user: admin, status: "active")
      end
      shift = native_pay_shift!(company: company, employee: ana, activation: setup[:activation], work_date: Date.new(2026, 12, 15))
      approve_native_shift!(company: company, shift: shift, admin: admin, group: other_group, activation: setup[:activation])

      error = manager_apply_error

      expect(error.code).to eq("apply_blocked")
      expect(error.details["blockers"]).to contain_exactly(include("employee_id" => ana.id, "code" => "incomplete_workweek"))
      expect(items(period)).to be_empty
    end

    it "blocks when a correction moved an out-of-scope worker's shift into the period" do
      shift = raw_shift!(cara, in_at: guam(Date.new(2026, 12, 3), 8), out_at: guam(Date.new(2026, 12, 3), 16),
        in_date: Date.new(2026, 12, 3), out_date: Date.new(2026, 12, 3))
      TenantScope.with_company(company.id) do
        TimekeepingShiftCorrection.create!(company: company, clock_subject: shift.clock_subject, shift: shift,
          module_switch: setup[:activation], review_group: other_group, actor_user: admin, revision_number: 1,
          corrected_clocked_in_at: guam(Date.new(2026, 12, 8), 8), corrected_clocked_out_at: guam(Date.new(2026, 12, 8), 16),
          corrected_clock_in_work_date: Date.new(2026, 12, 8), corrected_clock_out_work_date: Date.new(2026, 12, 8),
          corrected_workweek_started_on: Date.new(2026, 12, 6), corrected_worked_seconds: 8 * 3600,
          reason: "Clocked on the wrong day", action_key: "native-pay-move-#{SecureRandom.hex(4)}",
          request_fingerprint: Digest::SHA256.hexdigest("native-pay-move"), recorded_at: Time.current)
      end

      error = manager_apply_error

      expect([ error.code, error.status ]).to eq([ "outside_review_scope", :forbidden ])
      expect(items(period)).to be_empty
    end
  end

  describe "workers dropped from the run after Payroll time was applied" do
    let(:period) { native_pay_period!(company) }

    before do
      shifts_for!(ana, week_days(NativeTimePayFixture::PERIOD_START))
      shifts_for!(ben, week_days(NativeTimePayFixture::PERIOD_START))
      authorize_native_pay!(company, admin)
    end

    it "clears the Payroll time source, replays a repeat cleanly and frees manual entry" do
      apply_native_time!(period, admin)
      TenantScope.with_company(company.id) do
        PayPeriodExcludedEmployee.create!(pay_period: period, employee: ben, reason: "Paid separately", excluded_by: admin)
      end

      removal = apply_native_time!(period, admin)

      expect(removal.application.lines.select { |line| line["employee_id"] == ben.id }.map { |line| line["outcome"] })
        .to include("removed")
      ben_item = items(period).find { |item| item.employee_id == ben.id }
      expect(ben_item).to have_attributes(hours_source_key: nil, timekeeping_source: nil, timekeeping_context_snapshot: {})
      expect(ben_item.hours_worked.to_d).to eq(0)
      TenantScope.with_company(company.id) do
        expect(ben_item.payroll_time_allocations.native_clock.count).to eq(0)
      end

      before_count = applications(period).size
      repeat = apply_native_time!(period, admin)
      expect(repeat.replayed).to be(true)
      expect(applications(period).size).to eq(before_count)

      TenantScope.with_company(company.id) do
        expect(HoursSources::Write.source_for(ben_item.reload)).to be_nil
        expect(HoursSources::Write.new(actor: admin, choices: {}, operation: "manual").accept?(ben_item, source: "manual")).to be(true)
      end
    end
  end

  describe "saved paycheck shape" do
    let(:period) { native_pay_period!(company) }

    before do
      shifts_for!(ana, week_days(NativeTimePayFixture::PERIOD_START))
      authorize_native_pay!(company, admin)
    end

    it "refuses a saved paycheck that is not an hourly row, even when the employee is paid hourly" do
      TenantScope.with_company(company.id) do
        item = period.payroll_items.create!(company: company, employee: ana, employment_type: "hourly", pay_rate: 20,
          hours_worked: 0, payment_delivery_method: "paper_check")
        item.update_columns(employment_type: "salary")
      end

      error = apply_error(period)

      expect(error.code).to eq("apply_blocked")
      expect(error.details["blockers"]).to contain_exactly(include("employee_id" => ana.id, "code" => "unsupported_pay_basis"))
    end

    it "refuses to reprice holiday and PTO hours saved in a job at a different rate" do
      TenantScope.with_company(company.id) do
        row = period.payroll_items.create!(company: company, employee: ana, employment_type: "hourly", pay_rate: 20,
          hours_worked: 30, hours_source_key: "manual", payment_delivery_method: "paper_check")
        row.update_columns(custom_columns_data: { "wage_rate_hours" => [
          { "label" => "Bar lead", "rate" => 30, "regular_hours" => 30, "overtime_hours" => 0, "holiday_hours" => 8,
            "pto_hours" => 0, "is_primary" => true, "active" => true }
        ] }, holiday_hours: 0, pto_hours: 0)
      end

      error = apply_error(period)

      expect(error.code).to eq("apply_blocked")
      expect(error.details["blockers"]).to contain_exactly(
        include("employee_id" => ana.id, "code" => "unsupported_mixed_rate",
          "message" => a_string_including("$30.00/hr").and(including("$20.00/hr")))
      )
      item = items(period).first
      expect(item).to have_attributes(hours_source_key: "manual", hours_worked: 30.to_d)
      expect(item.wage_rate_hours.first).to include("rate" => 30, "holiday_hours" => 8)
    end

    it "keeps holiday and PTO hours that sat only in a job's saved hours" do
      item = TenantScope.with_company(company.id) do
        row = period.payroll_items.create!(company: company, employee: ana, employment_type: "hourly", pay_rate: 20,
          hours_worked: 30, hours_source_key: "manual", payment_delivery_method: "paper_check")
        row.update_columns(custom_columns_data: { "wage_rate_hours" => [
          { "label" => "Line cook", "rate" => 20, "regular_hours" => 30, "overtime_hours" => 0, "holiday_hours" => 8,
            "pto_hours" => 4, "is_primary" => true, "active" => true }
        ] }, holiday_hours: 0, pto_hours: 0)
        row
      end
      digest = project_native_time!(company, admin, period).dig("manifest", "manifest_digest")
      conflict = begin
        apply_native_time!(period, admin, digest: digest)
      rescue HoursSources::Write::Conflict => e
        e
      end
      choices = { ana.id.to_s => { "choice" => "replace", "token" => conflict.details[:token] } }

      apply_native_time!(period, admin, digest: digest, choices: choices)

      item.reload
      expect(item.hours_source_key).to eq("payroll_time")
      expect(item.hours_worked.to_d).to eq(40)
      expect(item.holiday_hours.to_d).to eq(8)
      expect(item.pto_hours.to_d).to eq(4)
      expect(item.wage_rate_hours).to be_empty
    end
  end

  describe "real-company GA end-to-end (#1321)" do
    let(:real_company) do
      create(:company, organization: organization, name: "AIRE Real Services", payroll_environment: "live", demo: false,
        auto_create_fit_check: false)
    end
    let(:real_admin) do
      create(:user, role: :org_admin, organization: organization, company: real_company, clerk_id: "user_real_ga_admin")
    end

    def setup_real_company!(target, enable_cutoff:)
      claims = { "sub" => real_admin.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true }
      readiness = ModuleSwitch::CHECKS.fetch(ModuleSwitch::PHONE_CLOCK_KEY).transform_values { "Verified fixture" }
      TenantScope.with_company(target.id) do
        Timekeeping::PolicySettings.record_wording_approval!(company: target, actor: real_admin, note: "Client approved wording",
          expected_version: Timekeeping::PolicySettings.for(target).version,
          expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
        CompanyWorkweek.create!(company: target, starts_on_weekday: 0, starts_at_minutes: 0, timezone: NativeTimePayFixture::GUAM,
          effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
          confirmed_by: real_admin, confirmed_at: Time.current, notes: "Confirmed Sunday Guam workweek")
        activation = ModuleSwitch.turn_on!(target, ModuleSwitch::PHONE_CLOCK_KEY, actor: real_admin, expected_id: nil,
          checks: readiness, session_claims: claims)
        if enable_cutoff
          ModuleSwitch.turn_on!(target, ModuleSwitch::CUTOFF_CONTROLS_KEY, actor: real_admin, expected_id: nil)
        end
        group = TimekeepingReviewGroup.create!(company: target, name: "Operations", code: "OPS",
          status: "active", created_by_user: real_admin)
        TimekeepingReviewGroupReviewer.create!(company: target, review_group: group, user: real_admin,
          assigned_by_user: real_admin, assigned_at: Time.current, status: "active")
        { activation: activation, group: group }
      end
    end

    it "authorizes, applies native hours, calculates pay, approves and commits for an opted-in real company" do
      real_setup = setup_real_company!(real_company, enable_cutoff: true)
      worker = native_pay_employee!(real_company, real_admin, real_setup[:group], first_name: "Elena", pay_rate: 25)
      approved_native_shifts!(company: real_company, employee: worker, admin: real_admin, setup: real_setup,
        dates: week_days(NativeTimePayFixture::PERIOD_START))
      period = native_pay_period!(real_company)

      authorization = TenantScope.with_company(real_company.id) do
        Timekeeping::NativePayOwnership.new(actor: real_admin).authorize!(
          company: real_company,
          expected_company_name: real_company.name,
          starts_on: NativeTimePayFixture::PERIOD_START.iso8601,
          reason: "AIRE real-company native payroll go-live"
        )
      end
      expect(authorization).to be_persisted
      expect(described_class.availability(period)).to include("enabled" => true)

      result = apply_native_time!(period, real_admin)
      expect(result.replayed).to be(false)
      expect(result.application.native_time_pay_authorization_id).to eq(authorization.id)

      calculate_native_period!(period, real_admin)
      item = items(period).sole
      expect(item.hours_source_key).to eq("payroll_time")
      expect(item.timekeeping_source).to eq("native_time")
      expect(item.hours_worked.to_d).to eq(40)
      expect(item.gross_pay.to_d).to eq(1000.to_d)

      TenantScope.with_company(real_company.id) do
        native_lifecycle(period.reload, real_admin).approve!
        native_lifecycle(period.reload, real_admin).commit!
      end
      expect(period.reload).to be_committed
    end

    it "refuses a real company with only phone_clock on (no cutoff_controls)" do
      setup_real_company!(real_company, enable_cutoff: false)
      period = native_pay_period!(real_company)

      expect(described_class.availability(period)).to eq("enabled" => false, "reason" => "phone_clock_off")
      expect {
        TenantScope.with_company(real_company.id) do
          Timekeeping::NativePayOwnership.new(actor: real_admin).authorize!(
            company: real_company,
            expected_company_name: real_company.name,
            starts_on: NativeTimePayFixture::PERIOD_START.iso8601,
            reason: "Phone clock only should not authorize native pay"
          )
        end
      }.to raise_error(Timekeeping::NativePayOwnership::Error, /Turn on cutoff notices/)
      expect(NativeTimePayAuthorization.where(company_id: real_company.id)).to be_empty
    end

    it "enforces dated ownership under a native_active fence across legacy, boundary-spanning, and post-boundary periods" do
      real_setup = setup_real_company!(real_company, enable_cutoff: true)
      worker = native_pay_employee!(real_company, real_admin, real_setup[:group], first_name: "Elena", pay_rate: 25)

      # Authorize from 2026-12-06 before the dated fence is installed, then set a
      # native_active fence effective 2027-01-01 so only the fence date gates periods.
      TenantScope.with_company(real_company.id) do
        Timekeeping::NativePayOwnership.new(actor: real_admin).authorize!(
          company: real_company,
          expected_company_name: real_company.name,
          starts_on: "2026-12-06",
          reason: "Pre-cutover standing authorization for dated fence test"
        )
      end

      stub_ownership_fence!("native_active", effective_on: Date.new(2027, 1, 1))

      legacy_period = native_pay_period!(real_company,
        start_date: Date.new(2026, 12, 6), end_date: Date.new(2026, 12, 19), pay_date: Date.new(2026, 12, 24))
      spanning_period = native_pay_period!(real_company,
        start_date: Date.new(2026, 12, 20), end_date: Date.new(2027, 1, 2), pay_date: Date.new(2027, 1, 8))
      native_period = native_pay_period!(real_company,
        start_date: Date.new(2027, 1, 3), end_date: Date.new(2027, 1, 16), pay_date: Date.new(2027, 1, 22))

      [ legacy_period, spanning_period ].each do |blocked_period|
        expect(described_class.availability(blocked_period)).to include("enabled" => false, "reason" => "period_not_native_owned")
        error = begin
          apply_native_time!(blocked_period, real_admin, digest: "a" * 64)
          nil
        rescue described_class::Error => e
          e
        end
        expect([ error.code, error.status ]).to eq([ "period_not_native_owned", :conflict ])
        expect(items(blocked_period)).to be_empty
      end

      travel_to(Time.find_zone!(NativeTimePayFixture::GUAM).local(2027, 1, 17, 9)) do
        approved_native_shifts!(company: real_company, employee: worker, admin: real_admin, setup: real_setup,
          dates: (4..8).map { |day| Date.new(2027, 1, day) })
        expect(described_class.availability(native_period)).to include("enabled" => true)
        result = apply_native_time!(native_period, real_admin)
        expect(result.replayed).to be(false)
        expect(items(native_period).sole.hours_worked.to_d).to eq(40)
      end
    end
  end
end
