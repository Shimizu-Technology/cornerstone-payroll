# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe Timekeeping::Cutover::FirstNativeCloseVerifier do
  include NativeTimePayFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { native_pay_company!(organization: organization, name: "Confidential Pacific Client LLC") }
  let(:admin) do
    create(
      :user,
      role: :org_admin,
      organization: organization,
      company: company,
      name: "Secret Operator Name",
      email: "secret-operator@example.test"
    )
  end
  let(:setup) { native_pay_setup!(company, admin) }

  before do
    ensure_verified_test_tax_years(2026)
    travel_to Time.find_zone!(NativeTimePayFixture::GUAM).local(2026, 12, 24, 15, 0)
  end

  def ensure_verified_2027_tax_year!
    allow(AnnualTaxConfig).to receive(:supported_withholding_year?).and_call_original
    allow(AnnualTaxConfig).to receive(:supported_withholding_year?).with(2027).and_return(true)
    return if AnnualTaxConfig.for_year(2027)&.verified?

    projection = JSON.parse(Rails.root.join("spec/fixtures/worksheet_1a/projected_2027.json").read)
    source_pdf = "%PDF-1.7\nSynthetic IRS Pub 15-T\n"
    manifest = projection.merge(
      "source" => {
        "status" => "final",
        "tax_year" => 2027,
        "revision" => "Synthetic 2027 final",
        "url" => Worksheet1a.archived_url(2027),
        "sha256" => Digest::SHA256.hexdigest(source_pdf),
        "pages" => [ 10, 12 ]
      }
    )
    importer = Worksheet1aImport.new(manifest.to_json, source_pdf: source_pdf)
    config = importer.apply!(
      approved_manifest_sha256: importer.dry_run.fetch(:manifest_sha256),
      imported_by: admin.id
    )
    verifier = create(:user, role: "admin", organization: organization, company: company)
    config.verify!(actor: verifier, source_note: "Synthetic 2027 test sign-off", reviewed_digest: config.review_digest)
  end

  def create_worker!(first_name:, last_name:, pay_rate: 20, delivery_method: "paper_check")
    emp = native_pay_employee!(company, admin, setup[:group], first_name: first_name, last_name: last_name, pay_rate: pay_rate)
    TenantScope.as_system(reason: "Set delivery method for test") do
      emp.update!(payment_delivery_method: delivery_method, email: "#{first_name.downcase}@private-worker.test")
    end
    emp.reload
  end

  def build_committed_native_period!(
    workers_shifts:,
    start_date: Date.new(2026, 12, 6),
    end_date: Date.new(2026, 12, 19),
    pay_date: Date.new(2026, 12, 24),
    commit: true
  )
    workers_shifts.each do |worker, entries|
      entries.each do |work_date, hours|
        native_pay_shift!(company: company, employee: worker, activation: setup[:activation], work_date: work_date, hours: hours)
      end
    end
    TenantScope.with_company(company.id) do
      TimekeepingShift.where(company_id: company.id).order(:id).each do |shift|
        next if TimekeepingShiftReviewDecision.where(shift_id: shift.id).exists?

        approve_native_shift!(company: company, shift: shift, admin: admin, group: setup[:group], activation: setup[:activation])
      end
    end

    unless TenantScope.with_company(company.id) { NativeTimePayAuthorization.covering(company.id, start_date, end_date) }
      authorize_native_pay!(company, admin, starts_on: start_date)
    end
    period = native_pay_period!(company, start_date: start_date, end_date: end_date, pay_date: pay_date)
    apply_native_time!(period, admin)
    calculate_native_period!(period, admin)
    TenantScope.with_company(company.id) do
      native_lifecycle(period.reload, admin).approve!
      native_lifecycle(period.reload, admin).commit! if commit
    end
    period.reload
  end

  def deliver_paper_check!(item, check_number:, delivered_on:, evidence_type: "hand_delivery")
    TenantScope.with_company(company.id) do
      item.update_columns(
        check_number: check_number,
        check_date: delivered_on,
        check_printed_at: Time.current,
        check_print_count: [ item.check_print_count.to_i, 1 ].max
      )
      item.check_events.create!(
        user: admin,
        event_type: "printed",
        check_number: check_number,
        effective_on: delivered_on
      )
      item.check_events.create!(
        user: admin,
        event_type: "delivered",
        check_number: check_number,
        effective_on: delivered_on,
        evidence_type: evidence_type,
        evidence_reference: "PRIVATE-RECEIPT-SECRET-123"
      )
    end
  end

  def confirm_direct_deposit!(item, settled_on:, bank_reference: "ACH-SECRET-BANK-REF-9988")
    TenantScope.with_company(company.id) do
      DirectDepositPaymentConfirmation.create!(
        payroll_item: item,
        user: admin,
        settled_on: settled_on,
        bank_reference: bank_reference
      )
    end
  end

  # Creates a live (demo: false) company with an AIRE TimeTrackingSource for
  # Phase 4 cutover tests that need both legacy AIRE imports and native pay applications.
  def create_live_aire_company!
    live_company = create(
      :company,
      organization: organization,
      name: "Live AIRE Cutover Client LLC",
      payroll_environment: "live",
      demo: false,
      subdomain_slug: "live-cutover-#{SecureRandom.hex(3)}",
      auto_create_fit_check: false
    )
    live_admin = create(:user, role: :org_admin, organization: organization, company: live_company, name: "Live Admin")
    TenantScope.with_company(live_company.id) do
      CompanyWorkweek.create!(
        company: live_company,
        starts_on_weekday: 0,
        starts_at_minutes: 0,
        timezone: NativeTimePayFixture::GUAM,
        effective_on: Date.new(2026, 1, 1),
        source: "operator_confirmed",
        confirmation_status: "confirmed",
        confirmed_by: live_admin,
        confirmed_at: Time.current,
        notes: "Confirmed Sunday Guam workweek"
      )
    end
    live_emp = create_live_employee!(live_company, live_admin, first_name: "Lina", last_name: "Cutover")
    source = TenantScope.with_company(live_company.id) do
      s = TimeTrackingSource.new(
        company: live_company,
        source_type: "aire_services",
        name: "AIRE Legacy",
        base_url: "https://aire.example.test",
        shared_secret: "test-secret-123",
        connection_uuid: SecureRandom.uuid,
        active: true
      )
      s.save!(validate: false)
      s
    end
    { company: live_company, admin: live_admin, employee: live_emp, source: source }
  end

  def create_live_employee!(live_company, live_admin, first_name:, last_name:)
    emp = TenantScope.as_system(reason: "Create live cutover employee") do
      create(
        :employee,
        :hourly,
        company: live_company,
        department: nil,
        first_name: first_name,
        last_name: last_name,
        pay_rate: 20,
        payment_delivery_method: "direct_deposit",
        readiness_gate_enforced: false
      )
    end
    TenantScope.with_company(live_company.id) do
      EmployeeWorkProfile.create!(
        company: live_company,
        employee: emp,
        effective_on: Date.new(2026, 1, 1),
        pay_basis: "hourly",
        overtime_status: "nonexempt",
        timekeeping_mode: "manual",
        source: "operator_confirmed",
        confirmation_status: "confirmed",
        confirmed_by: live_admin,
        confirmed_at: Time.current
      )
      TimekeepingClockSubject.create!(company: live_company, employee: emp)
    end
    emp
  end

  # Builds a committed native pay period on a live AIRE company with a genuine
  # NativeTimePayAuthorization + NativeTimePayApplication + PayrollSourceSeal.
  def create_live_native_period!(
    ctx:,
    start_date:,
    end_date:,
    pay_date:,
    worker_configs:,
    create_application: true
  )
    live_company = ctx[:company]
    live_admin = ctx[:admin]

    period = nil
    TenantScope.with_company(live_company.id) do
      period = create(
        :pay_period,
        company: live_company,
        start_date: start_date,
        end_date: end_date,
        pay_date: pay_date,
        status: "draft",
        run_purpose: "regular"
      )
      lines = []
      total_days = 0
      worker_configs.each do |cfg|
        emp = cfg[:employee]
        item = period.payroll_items.create!(
          company: live_company,
          employee: emp,
          employment_type: "hourly",
          pay_rate: 20,
          hours_worked: cfg[:item_regular],
          overtime_hours: cfg[:item_overtime],
          payment_delivery_method: "direct_deposit",
          hours_source_key: Timekeeping::NativePayApply::SOURCE_KEY,
          timekeeping_source: Timekeeping::NativePayApply::TIMEKEEPING_SOURCE
        )
        cfg[:native_days].each do |work_date, hours|
          dtr = DailyTimeRecord.create!(
            company: live_company,
            employee: emp,
            work_date: work_date,
            workweek_started_on: work_date - work_date.wday.days,
            scheduled_hours: 0,
            actual_worked_hours: hours,
            pto_hours: 0,
            holiday_hours: 0,
            source: DailyTimeRecord::NATIVE_CLOCK_SOURCE,
            ledger_key: DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY,
            revision: 1,
            projection_fingerprint: Digest::SHA256.hexdigest("live-dtr-#{emp.id}-#{work_date}"),
            projection_evidence: { "schema_version" => 1, "work_date" => work_date.iso8601 }
          )
          item.payroll_time_allocations.create!(
            company: live_company,
            employee: emp,
            daily_time_record: dtr,
            work_date: work_date,
            regular_hours: hours,
            overtime_hours: 0,
            ledger_key: DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY,
            source: DailyTimeRecord::NATIVE_CLOCK_SOURCE
          )
          total_days += 1
        end
        item.calculate!
        item.save!
        lines << {
          "employee_id" => emp.id,
          "outcome" => "applied",
          "regular_hours" => cfg[:item_regular].to_d.to_s("F"),
          "overtime_hours" => cfg[:item_overtime].to_d.to_s("F"),
          "pay_rate" => "20.0",
          "day_count" => cfg[:native_days].size
        }
      end

      calc_time = Time.current
      apply_time = calc_time + 1.second
      approve_time = apply_time + 1.second
      commit_time = approve_time + 1.second
      period.update!(status: "calculated", calculated_at: calc_time, calculated_by_id: live_admin.id)

      if create_application
        auth = NativeTimePayAuthorization.new(
          id: 900_000 + period.id,
          company: live_company,
          starts_on: start_date,
          ends_on: nil,
          reason: "Phase 4 live native cutover authorization",
          authorized_by: live_admin,
          authorized_at: calc_time
        )
        evidence = PayrollSourceFreshness.new(period.reload).evidence(lock: false)
        app = NativeTimePayApplication.new(
          id: 950_000 + period.id,
          company: live_company,
          pay_period: period,
          native_time_pay_authorization: auth,
          idempotency_key: "live-apply-#{SecureRandom.hex(8)}",
          request_fingerprint: Digest::SHA256.hexdigest("live-fp-#{period.id}"),
          manifest_digest: Digest::SHA256.hexdigest("live-manifest-#{period.id}"),
          source_digest: evidence.source_digest,
          payable_revision_digest: evidence.payable_revision_digest,
          employee_count: lines.size,
          day_count: total_days,
          evidence: { "version" => 1, "lines" => lines },
          applied_by: live_admin,
          applied_at: apply_time
        )
        app_relation = double("NativeTimePayApplicationRelation")
        allow(app_relation).to receive(:order).with(:id).and_return([ app ])
        allow(NativeTimePayApplication).to receive(:where).and_call_original
        allow(NativeTimePayApplication).to receive(:where)
          .with(company_id: live_company.id, pay_period_id: period.id)
          .and_return(app_relation)
      end

      period.update!(status: "approved", approved_at: approve_time, approved_by_id: live_admin.id)
      PayrollSourceFreshness.new(period.reload).seal!(stage: "staff_approval", actor: live_admin, at: approve_time)
      period.update!(status: "committed", committed_at: commit_time, committed_by_id: live_admin.id)
      PayrollSourceFreshness.new(period.reload).seal!(stage: "commit", actor: live_admin, at: commit_time)

      period.payroll_items.reload.each do |item|
        DirectDepositPaymentConfirmation.create!(
          payroll_item: item,
          user: live_admin,
          settled_on: pay_date,
          bank_reference: "LIVE-ACH-SETTLE-#{item.id}"
        )
      end
    end
    period.reload
  end

  def stub_active_fence!(target_company: company, effective_on: Date.new(2026, 12, 6), source_id: nil, generation: 1, state: "native_active")
    fence_struct = Struct.new(:id, :company_id, :state, :native_effective_on, :activation_generation, :time_tracking_source_id)
    row = fence_struct.new(77, target_company.id, state, effective_on, generation, source_id)
    fake_fence_class = class_double("TimekeepingPeriodOwnershipFence")
    allow(fake_fence_class).to receive(:table_exists?).and_return(true)
    allow(fake_fence_class).to receive(:find_by).with(company_id: target_company.id).and_return(row)
    allow_fence_relation!(fake_fence_class, target_company, row)
    stub_const("TimekeepingPeriodOwnershipFence", fake_fence_class)
    row
  end

  # The relation reads Timekeeping::NativePayApply.fence_problem makes while
  # setup applies Payroll time: where(company_id:), optionally .lock(mode),
  # then .first, as on the real model.
  def allow_fence_relation!(fake_fence_class, target_company, row)
    relation = double("TimekeepingPeriodOwnershipFence relation")
    allow(relation).to receive(:lock).and_return(relation)
    allow(relation).to receive(:first).and_return(row)
    none = double("No TimekeepingPeriodOwnershipFence", first: nil)
    allow(none).to receive(:lock).and_return(none)
    allow(fake_fence_class).to receive(:where).and_return(none)
    allow(fake_fence_class).to receive(:where).with(company_id: target_company.id).and_return(relation)
  end

  describe "clean first-native payroll close (Sunday-aligned boundary)" do
    let(:ana) { create_worker!(first_name: "Ana", last_name: "Confidential", pay_rate: 20, delivery_method: "paper_check") }
    let(:ben) { create_worker!(first_name: "Ben", last_name: "PrivateName", pay_rate: 25, delivery_method: "direct_deposit") }

    let!(:period) do
      p = build_committed_native_period!(
        workers_shifts: {
          ana => {
            Date.new(2026, 12, 7) => 8,
            Date.new(2026, 12, 8) => 8,
            Date.new(2026, 12, 9) => 8,
            Date.new(2026, 12, 10) => 8,
            Date.new(2026, 12, 11) => 8,
            Date.new(2026, 12, 12) => 4 # 44h in week 1 -> 40 reg + 4 OT
          },
          ben => {
            Date.new(2026, 12, 14) => 8,
            Date.new(2026, 12, 15) => 8,
            Date.new(2026, 12, 16) => 8,
            Date.new(2026, 12, 17) => 8,
            Date.new(2026, 12, 18) => 8
          }
        },
        start_date: Date.new(2026, 12, 6),
        end_date: Date.new(2026, 12, 19),
        pay_date: Date.new(2026, 12, 24)
      )
      deliver_paper_check!(p.payroll_items.find_by!(employee_id: ana.id), check_number: "9001", delivered_on: Date.new(2026, 12, 24))
      confirm_direct_deposit!(p.payroll_items.find_by!(employee_id: ben.id), settled_on: Date.new(2026, 12, 24))
      p
    end

    it "passes all five gates, enforces while_preventing_writes, emits deterministic SHA-256 zero-PII report, and performs zero DB writes" do
      stub_active_fence!(effective_on: Date.new(2026, 12, 6))
      expect(ActiveRecord::Base).to receive(:while_preventing_writes).twice.and_call_original

      report_one = TenantScope.with_company(company.id) do
        described_class.call(
          company: company,
          pay_period: period,
          native_effective_on: Date.new(2026, 12, 6)
        )
      end

      report_two = TenantScope.with_company(company.id) do
        described_class.call(
          company: company,
          pay_period: period,
          native_effective_on: "2026-12-06"
        )
      end

      expect(report_one["passed"]).to be(true)
      expect(report_one["on_time_delivery_verified"]).to be(true)
      expect(report_one["read_only"]).to be(true)
      expect(report_one["fence_checked"]).to be(true)
      expect(report_one["blockers"]).to eq([])
      expect(report_one["report_sha256"]).to match(/\A[0-9a-f]{64}\z/)
      expect(report_one).to eq(report_two)

      recomputed_sha = Digest::SHA256.hexdigest(JSON.generate(report_one.except("report_sha256")))
      expect(report_one["report_sha256"]).to eq(recomputed_sha)

      expect(report_one.dig("checks", "money_reconciliation", "totals", "unexplained_gross_diff")).to eq("0.00")
      expect(report_one.dig("checks", "money_reconciliation", "totals", "unexplained_deductions_diff")).to eq("0.00")
      expect(report_one.dig("checks", "money_reconciliation", "totals", "unexplained_net_diff")).to eq("0.00")
      expect(report_one.dig("checks", "period_ownership_fence")).to include("available" => true, "fence_checked" => true, "status" => "passed")

      # Strictly zero PII in serialized output.
      serialized = JSON.generate(report_one)
      [
        company.name,
        admin.name,
        admin.email,
        ana.first_name,
        ana.last_name,
        ana.email,
        ben.first_name,
        ben.last_name,
        ben.email,
        "ACH-SECRET-BANK-REF-9988",
        "PRIVATE-RECEIPT-SECRET-123"
      ].each do |forbidden|
        expect(serialized).not_to include(forbidden)
      end
      # The check number must not appear anywhere, even formatted
      # ("00009001", "ref9001"). The report's own SHA-256 digests are removed
      # first: they're deterministic for a given as_of date and can contain the
      # digits by chance, as "...a90010..." did on 2026-12-24.
      expect(serialized.gsub(/(?<![0-9a-f])[0-9a-f]{64}(?![0-9a-f])/i, "")).not_to include("9001")
    end

    it "uses REPEATABLE READ + SET TRANSACTION READ ONLY when called outside an open transaction" do
      stub_active_fence!(effective_on: Date.new(2026, 12, 6))
      allow(ApplicationRecord.connection).to receive(:open_transactions).and_return(0)
      expect(ApplicationRecord).to receive(:transaction).with(isolation: :repeatable_read).and_yield
      expect(ApplicationRecord.connection).to receive(:execute).with("SET TRANSACTION READ ONLY")

      report = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period, native_effective_on: Date.new(2026, 12, 6))
      end
      expect(report["passed"]).to be(true)
    end
  end

  describe "mid-week boundary spanning workweek (Jan 1, 2027 Friday -> Sun Dec 27..Thu Dec 31 legacy + Fri Jan 1..Sat Jan 2 native)" do
    let(:native_effective_on) { Date.new(2027, 1, 1) } # Friday
    let(:ana) { create_worker!(first_name: "Ana", last_name: "Spanner", pay_rate: 20, delivery_method: "direct_deposit") }

    before do
      ensure_verified_2027_tax_year!
      travel_to Time.find_zone!(NativeTimePayFixture::GUAM).local(2027, 1, 19, 15, 0)
    end

    # The old payroll's final hours for the week: nine a day, Monday to Thursday.
    def stub_old_clock_hours!
      reader = Timekeeping::Cutover::SpanningWorkweekEvidence
      lines = (28..31).map do |day|
        reader::Line.new(work_date: Date.new(2026, 12, day), hours: BigDecimal("9"), rate: BigDecimal("20"), employee_wage_rate_id: nil, label: "Regular")
      end
      allow_any_instance_of(reader).to receive(:call).and_return(source: reader::SOURCE, authoritative: true, reason: nil,
        message: nil, batch_ids: [], batches: [], as_of: nil,
        employees: { ana.id => { total_hours: BigDecimal("36"), lines: lines, problem: nil } })
    end

    def build_jan_2027_period!(reconcile_spanning_ot: true)
      period = build_committed_native_period!(
        workers_shifts: {
          ana => {
            Date.new(2027, 1, 1) => 8,
            Date.new(2027, 1, 2) => 4,
            Date.new(2027, 1, 4) => 8,
            Date.new(2027, 1, 5) => 8,
            Date.new(2027, 1, 6) => 8,
            Date.new(2027, 1, 7) => 8,
            Date.new(2027, 1, 8) => 8
          }
        },
        start_date: Date.new(2027, 1, 1),
        end_date: Date.new(2027, 1, 14),
        pay_date: Date.new(2027, 1, 19),
        commit: false
      )

      if reconcile_spanning_ot
        TenantScope.with_company(company.id) do
          native_lifecycle(period.reload, admin).unapprove!(reason: "Reconcile spanning workweek OT from authoritative legacy evidence")
          item = period.payroll_items.find_by!(employee_id: ana.id)
          item.update!(hours_worked: BigDecimal("44.00"), overtime_hours: BigDecimal("8.00"))
          item.calculate!
          item.save!
          period.update!(status: "calculated", calculated_at: Time.current, calculated_by_id: admin.id)
          native_lifecycle(period.reload, admin).approve!
        end
      end

      TenantScope.with_company(company.id) do
        native_lifecycle(period.reload, admin).commit!
      end
      item = period.payroll_items.find_by!(employee_id: ana.id)
      confirm_direct_deposit!(item, settled_on: Date.new(2027, 1, 19))
      period.reload
    end

    it "fails closed with missing_spanning_workweek_evidence when prior-week legacy evidence is absent" do
      period = build_jan_2027_period!(reconcile_spanning_ot: true)

      report = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period, native_effective_on: native_effective_on)
      end

      expect(report["passed"]).to be(false)
      expect(report.dig("checks", "spanning_workweek", "spans_workweek")).to be(true)
      expect(report.dig("checks", "spanning_workweek", "spanning_workweek_start")).to eq("2026-12-27")
      expect(report.dig("checks", "spanning_workweek", "spanning_workweek_end")).to eq("2027-01-02")
      expect(report.dig("summary", "blocker_codes")).to include("missing_spanning_workweek_evidence")
    end

    it "requires affirmative boolean authoritative == true and strictly requires a days Array (no aggregate prior_regular_hours fallback)" do
      stub_active_fence!(effective_on: native_effective_on)
      stub_old_clock_hours!
      period = build_jan_2027_period!(reconcile_spanning_ot: true)

      [
        { "employees" => [ { "employee_id" => ana.id, "days" => [] } ] }, # missing authoritative
        { "authoritative" => "false", "employees" => [ { "employee_id" => ana.id, "days" => [] } ] }, # string false
        { "authoritative" => "true", "employees" => [ { "employee_id" => ana.id, "days" => [] } ] }, # string true (non-boolean)
        { "authoritative" => true, "employees" => [ { "employee_id" => ana.id, "days" => nil } ] }, # days: nil must NOT become 0h
        { "authoritative" => true, "employees" => [ { "employee_id" => ana.id, "prior_regular_hours" => "0" } ] } # omitted days with aggregate fallback MUST block
      ].each do |bad_evidence|
        report = TenantScope.with_company(company.id) do
          described_class.call(
            company: company,
            pay_period: period,
            native_effective_on: native_effective_on,
            spanning_workweek_evidence: bad_evidence
          )
        end
        expect(report["passed"]).to be(false)
        expect(report.dig("summary", "blocker_codes")).to include("missing_spanning_workweek_evidence")
      end

      omitted_days_report = TenantScope.with_company(company.id) do
        described_class.call(
          company: company,
          pay_period: period,
          native_effective_on: native_effective_on,
          spanning_workweek_evidence: {
            "authoritative" => true,
            "employees" => [ { "employee_id" => ana.id, "prior_regular_hours" => "0" } ]
          }
        )
      end
      expect(omitted_days_report.dig("summary", "blocker_codes")).to include("invalid_spanning_workweek_evidence")
    end

    it "fails closed with spanning_workweek_overtime_mismatch when native-only split ignored legacy Sun-Thu hours" do
      period = build_jan_2027_period!(reconcile_spanning_ot: false)

      report = TenantScope.with_company(company.id) do
        described_class.call(
          company: company,
          pay_period: period,
          native_effective_on: native_effective_on,
          spanning_workweek_evidence: {
            "authoritative" => true,
            "employees" => [
              {
                "employee_id" => ana.id,
                "days" => [
                  { "work_date" => "2026-12-28", "hours" => "9.00" },
                  { "work_date" => "2026-12-29", "hours" => "9.00" },
                  { "work_date" => "2026-12-30", "hours" => "9.00" },
                  { "work_date" => "2026-12-31", "hours" => "9.00" }
                ]
              }
            ]
          }
        )
      end

      expect(report["passed"]).to be(false)
      expect(report.dig("summary", "blocker_codes")).to include("spanning_workweek_overtime_mismatch")
      emp_row = report.dig("checks", "spanning_workweek", "employees").first
      expect(emp_row["expected_total_regular_hours"]).to eq("44.00")
      expect(emp_row["expected_total_overtime_hours"]).to eq("8.00")
      expect(emp_row["regular_hours_variance"]).to eq("8.00")
      expect(emp_row["overtime_hours_variance"]).to eq("-8.00")
    end

    it "passes with 0.00h variance when reconciled against authoritative Sun Dec 27..Thu Dec 31 legacy hours" do
      stub_active_fence!(effective_on: native_effective_on)
      stub_old_clock_hours!
      period = build_jan_2027_period!(reconcile_spanning_ot: true)

      report = TenantScope.with_company(company.id) do
        described_class.call(
          company: company,
          pay_period: period,
          native_effective_on: native_effective_on,
          spanning_workweek_evidence: {
            "authoritative" => true,
            "employees" => [
              {
                "employee_id" => ana.id,
                "days" => [
                  { "work_date" => "2026-12-28", "hours" => "9.00" },
                  { "work_date" => "2026-12-29", "hours" => "9.00" },
                  { "work_date" => "2026-12-30", "hours" => "9.00" },
                  { "work_date" => "2026-12-31", "hours" => "9.00" }
                ]
              }
            ]
          }
        )
      end

      expect(report["passed"]).to be(true)
      expect(report["on_time_delivery_verified"]).to be(true)
      emp_row = report.dig("checks", "spanning_workweek", "employees").first
      expect(emp_row["prior_week_legacy_hours"]).to eq("36.00")
      expect(emp_row["spanning_workweek_native_regular_hours"]).to eq("4.00")
      expect(emp_row["spanning_workweek_native_overtime_hours"]).to eq("8.00")
      expect(emp_row["regular_hours_variance"]).to eq("0.00")
      expect(emp_row["overtime_hours_variance"]).to eq("0.00")
    end

    it "auto-discovers DB regular finalized legacy batch hours and counts a worker the final batch leaves out as a real zero" do
      ctx = create_live_aire_company!
      live_company = ctx[:company]
      live_emp = ctx[:employee]
      second_emp = create_live_employee!(live_company, ctx[:admin], first_name: "Marco", last_name: "AbsentLegacy")
      source = ctx[:source]
      stub_active_fence!(target_company: live_company, effective_on: native_effective_on, source_id: source.id)

      period = create_live_native_period!(
        ctx: ctx,
        start_date: Date.new(2027, 1, 1),
        end_date: Date.new(2027, 1, 14),
        pay_date: Date.new(2027, 1, 19),
        worker_configs: [
          {
            employee: live_emp,
            native_days: {
              Date.new(2027, 1, 1) => 8,
              Date.new(2027, 1, 2) => 4,
              Date.new(2027, 1, 4) => 8,
              Date.new(2027, 1, 5) => 8,
              Date.new(2027, 1, 6) => 8,
              Date.new(2027, 1, 7) => 8,
              Date.new(2027, 1, 8) => 8
            },
            item_regular: BigDecimal("44.00"),
            item_overtime: BigDecimal("8.00")
          }
        ]
      )

      TenantScope.with_company(live_company.id) do
        legacy_period = create(
          :pay_period,
          company: live_company,
          start_date: Date.new(2026, 12, 18),
          end_date: Date.new(2026, 12, 31),
          pay_date: Date.new(2027, 1, 5),
          status: "committed",
          cycle: "regular",
          run_purpose: "regular",
          committed_at: Time.find_zone!(NativeTimePayFixture::GUAM).local(2027, 1, 4, 10)
        )
        legacy_item = create(
          :payroll_item,
          pay_period: legacy_period,
          company: live_company,
          employee: live_emp,
          employment_type: "hourly",
          pay_rate: 20,
          hours_worked: 36,
          overtime_hours: 0,
          gross_pay: 720,
          net_pay: 650
        )
        # First verify a supplemental batch does NOT satisfy DB spanning-workweek discovery.
        supp_import = TimeTrackingImport.create!(
          pay_period: legacy_period,
          time_tracking_source: source,
          status: "applied",
          start_date: Date.new(2026, 12, 18),
          end_date: Date.new(2026, 12, 31),
          fetch_start_date: Date.new(2026, 12, 13),
          fetch_end_date: Date.new(2026, 12, 31),
          source_payload_hash: Digest::SHA256.hexdigest("supp-only"),
          external_batch_id: "aire-supp-2026-12-31",
          external_batch_checksum: Digest::SHA256.hexdigest("supp-checksum"),
          contract_version: "2026-09",
          source_cutoff_at: Time.find_zone!(NativeTimePayFixture::GUAM).local(2027, 1, 1, 0),
          raw_payload: { "purpose" => "supplemental" }
        )
        expect(supp_import).to be_supplemental_batch

        supp_only_report = described_class.call(
          company: live_company,
          pay_period: period,
          native_effective_on: native_effective_on
        )
        expect(supp_only_report["passed"]).to be(false)
        expect(supp_only_report.dig("summary", "blocker_codes")).to include("missing_spanning_workweek_evidence")

        # Now add a genuine regular finalized legacy batch covering live_emp.
        regular_import = TimeTrackingImport.create!(
          pay_period: legacy_period,
          time_tracking_source: source,
          status: "applied",
          start_date: Date.new(2026, 12, 18),
          end_date: Date.new(2026, 12, 31),
          fetch_start_date: Date.new(2026, 12, 13),
          fetch_end_date: Date.new(2026, 12, 31),
          source_payload_hash: Digest::SHA256.hexdigest("legacy-final-batch"),
          external_batch_id: "aire-batch-2026-12-31",
          external_batch_checksum: Digest::SHA256.hexdigest("aire-batch-checksum"),
          contract_version: "2026-09",
          source_cutoff_at: Time.find_zone!(NativeTimePayFixture::GUAM).local(2027, 1, 1, 0),
          raw_payload: { "purpose" => "regular" }
        )
        %w[2026-12-28 2026-12-29 2026-12-30 2026-12-31].each_with_index do |date_str, idx|
          TimeTrackingEntryAllocation.create!(
            company: live_company,
            time_tracking_source: source,
            time_tracking_import: regular_import,
            pay_period: legacy_period,
            payroll_item: legacy_item,
            employee: live_emp,
            source_user_id: "aire-u-1",
            source_time_entry_id: "aire-te-#{idx + 1}",
            line_key: "line-#{idx + 1}",
            source_kind: "current",
            original_work_date: Date.iso8601(date_str),
            total_hours: BigDecimal("9.00"),
            regular_hours: BigDecimal("9.00"),
            overtime_hours: BigDecimal("0.00")
          )
        end
      end

      passing = TenantScope.with_company(live_company.id) do
        described_class.call(company: live_company, pay_period: period, native_effective_on: native_effective_on)
      end
      spanning_codes = %w[missing_spanning_workweek_evidence invalid_spanning_workweek_evidence spanning_workweek_overtime_mismatch]
      expect(passing.dig("summary", "blocker_codes")).not_to include(*spanning_codes)
      # This run was calculated before the old payroll was final, so it's out of date.
      expect(passing["passed"]).to be(false)
      expect(passing.dig("checks", "spanning_workweek", "employees").sole).to include("prior_week_legacy_hours" => "36.00",
        "regular_hours_variance" => "0.00", "overtime_hours_variance" => "0.00")
      expect(passing.dig("checks", "spanning_workweek", "evidence_source")).to eq("db_finalized_legacy_batch")

      # The final batch left Marco out, so they really worked none of those days.
      period_with_absent_worker = create_live_native_period!(
        ctx: ctx,
        start_date: Date.new(2027, 1, 1),
        end_date: Date.new(2027, 1, 14),
        pay_date: Date.new(2027, 1, 19),
        worker_configs: [
          {
            employee: second_emp,
            native_days: { Date.new(2027, 1, 1) => 8 },
            item_regular: BigDecimal("8.00"),
            item_overtime: BigDecimal("0.00")
          }
        ]
      )

      absent_report = TenantScope.with_company(live_company.id) do
        described_class.call(company: live_company, pay_period: period_with_absent_worker, native_effective_on: native_effective_on)
      end
      expect(absent_report["passed"]).to be(true), absent_report["summary"].inspect
      expect(absent_report.dig("checks", "spanning_workweek", "employees").sole).to include("prior_week_legacy_hours" => "0.00",
        "overtime_hours_variance" => "0.00")
    end
  end

  describe "Gate (a): boundary, genuine NativeTimePayApplication, and company-wide external ownership checks" do
    let(:ana) { create_worker!(first_name: "Ana", last_name: "Boundary", pay_rate: 20, delivery_method: "direct_deposit") }
    let!(:period) do
      p = build_committed_native_period!(
        workers_shifts: { ana => { Date.new(2026, 12, 7) => 8 } },
        start_date: Date.new(2026, 12, 6),
        end_date: Date.new(2026, 12, 19),
        pay_date: Date.new(2026, 12, 24)
      )
      confirm_direct_deposit!(p.payroll_items.find_by!(employee_id: ana.id), settled_on: Date.new(2026, 12, 24))
      p
    end

    it "fails closed when pay_period.start_date is before native_effective_on" do
      report = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period, native_effective_on: Date.new(2026, 12, 13))
      end
      expect(report["passed"]).to be(false)
      expect(report.dig("summary", "blocker_codes")).to include("pay_period_before_native_effective_on")
    end

    it "fails closed with missing_native_time_application when bare allocations exist without NativeTimePayApplication" do
      ctx = create_live_aire_company!
      live_company = ctx[:company]
      live_period = create_live_native_period!(
        ctx: ctx,
        start_date: Date.new(2026, 12, 6),
        end_date: Date.new(2026, 12, 19),
        pay_date: Date.new(2026, 12, 24),
        worker_configs: [
          {
            employee: ctx[:employee],
            native_days: { Date.new(2026, 12, 7) => 8 },
            item_regular: BigDecimal("8.00"),
            item_overtime: BigDecimal("0.00")
          }
        ],
        create_application: false
      )

      report = TenantScope.with_company(live_company.id) do
        described_class.call(company: live_company, pay_period: live_period, native_effective_on: Date.new(2026, 12, 6))
      end

      expect(report["passed"]).to be(false)
      expect(report.dig("summary", "blocker_codes")).to include("missing_native_time_application")
    end

    it "fails closed when an external TimeTrackingImport or manual allocation on ANOTHER period claims >= native_effective_on" do
      ctx = create_live_aire_company!
      live_company = ctx[:company]
      live_period = create_live_native_period!(
        ctx: ctx,
        start_date: Date.new(2026, 12, 6),
        end_date: Date.new(2026, 12, 19),
        pay_date: Date.new(2026, 12, 24),
        worker_configs: [
          {
            employee: ctx[:employee],
            native_days: { Date.new(2026, 12, 7) => 8 },
            item_regular: BigDecimal("8.00"),
            item_overtime: BigDecimal("0.00")
          }
        ]
      )

      TenantScope.with_company(live_company.id) do
        other_period = create(
          :pay_period,
          company: live_company,
          start_date: Date.new(2026, 12, 20),
          end_date: Date.new(2027, 1, 2),
          pay_date: Date.new(2027, 1, 7),
          status: "draft"
        )
        other_item = create(
          :payroll_item,
          pay_period: other_period,
          company: live_company,
          employee: ctx[:employee],
          employment_type: "hourly",
          pay_rate: 20,
          hours_worked: 4,
          gross_pay: 80,
          net_pay: 70
        )
        TimeTrackingImport.create!(
          pay_period: other_period,
          time_tracking_source: ctx[:source],
          status: "applied",
          start_date: Date.new(2026, 12, 20),
          end_date: Date.new(2027, 1, 2),
          fetch_start_date: Date.new(2026, 12, 20),
          fetch_end_date: Date.new(2027, 1, 2),
          source_payload_hash: Digest::SHA256.hexdigest("other-period-import"),
          raw_payload: { "purpose" => "regular" }
        )
        TimeTrackingManualAllocation.create!(
          company: live_company,
          time_tracking_source: ctx[:source],
          pay_period: other_period,
          payroll_item: other_item,
          employee: ctx[:employee],
          created_by: ctx[:admin],
          source_user_uuid: SecureRandom.uuid,
          source_time_entry_id: "aire-manual-99",
          source_time_entry_version: 1,
          original_work_date: Date.new(2026, 12, 21),
          regular_hours: BigDecimal("4.00"),
          overtime_hours: BigDecimal("0.00"),
          reconciliation_note: "Overlap manual entry",
          status: "pending_commit"
        )
      end

      report = TenantScope.with_company(live_company.id) do
        described_class.call(company: live_company, pay_period: live_period, native_effective_on: Date.new(2026, 12, 6))
      end

      expect(report["passed"]).to be(false)
      expect(report.dig("summary", "blocker_codes")).to include(
        "external_batch_claims_native_time",
        "external_allocation_on_or_after_native_boundary"
      )
      expect(report.dig("checks", "boundary_ownership", "cross_period_manual_claim_count")).to eq(1)
    end

    it "allows explicitly bounded legacy carryover (< native_effective_on) with unique paying path and rejects duplicates" do
      ctx = create_live_aire_company!
      live_company = ctx[:company]
      live_emp = ctx[:employee]
      source = ctx[:source]
      stub_active_fence!(target_company: live_company, effective_on: Date.new(2026, 12, 6), source_id: source.id)
      live_period = create_live_native_period!(
        ctx: ctx,
        start_date: Date.new(2026, 12, 6),
        end_date: Date.new(2026, 12, 19),
        pay_date: Date.new(2026, 12, 24),
        worker_configs: [
          {
            employee: live_emp,
            native_days: { Date.new(2026, 12, 7) => 8 },
            item_regular: BigDecimal("10.00"),
            item_overtime: BigDecimal("0.00")
          }
        ]
      )
      item = live_period.payroll_items.find_by!(employee_id: live_emp.id)

      TenantScope.with_company(live_company.id) do
        supplemental_import = TimeTrackingImport.create!(
          pay_period: live_period,
          time_tracking_source: source,
          status: "applied",
          start_date: Date.new(2026, 12, 1),
          end_date: Date.new(2026, 12, 5),
          fetch_start_date: Date.new(2026, 12, 1),
          fetch_end_date: Date.new(2026, 12, 5),
          source_payload_hash: Digest::SHA256.hexdigest("carryover-batch"),
          raw_payload: { "purpose" => "supplemental" }
        )
        TimeTrackingEntryAllocation.create!(
          company: live_company,
          time_tracking_source: source,
          time_tracking_import: supplemental_import,
          pay_period: live_period,
          payroll_item: item,
          employee: live_emp,
          source_user_id: "aire-u-1",
          source_time_entry_id: "aire-carry-1",
          line_key: "carry-1",
          source_kind: "carryover",
          original_work_date: Date.new(2026, 12, 4),
          total_hours: BigDecimal("2.00"),
          regular_hours: BigDecimal("2.00"),
          overtime_hours: BigDecimal("0.00")
        )
      end

      report_unique = TenantScope.with_company(live_company.id) do
        described_class.call(company: live_company, pay_period: live_period, native_effective_on: Date.new(2026, 12, 6))
      end
      expect(report_unique["passed"]).to be(true)
      expect(report_unique.dig("checks", "boundary_ownership", "allowed_legacy_carryover_allocation_count")).to eq(1)
      # Does NOT fabricate expected == applied when legacy_adjustments input is absent.
      expect(report_unique.dig("checks", "money_reconciliation", "legacy_adjustments", "provided")).to be(false)
      expect(report_unique.dig("checks", "money_reconciliation", "legacy_adjustments", "expected_total")).to eq("0.00")
      expect(report_unique.dig("checks", "money_reconciliation", "legacy_adjustments", "applied_total")).to eq("0.00")
      expect(report_unique.dig("checks", "money_reconciliation", "legacy_adjustments", "carryover_hours_dollars")).to eq("40.00")

      TenantScope.with_company(live_company.id) do
        other_period = create(
          :pay_period,
          company: live_company,
          start_date: Date.new(2026, 11, 22),
          end_date: Date.new(2026, 12, 5),
          pay_date: Date.new(2026, 12, 10),
          status: "committed"
        )
        other_item = create(
          :payroll_item,
          pay_period: other_period,
          company: live_company,
          employee: live_emp,
          employment_type: "hourly",
          pay_rate: 20,
          hours_worked: 2,
          gross_pay: 40,
          net_pay: 35
        )
        other_import = TimeTrackingImport.create!(
          pay_period: other_period,
          time_tracking_source: source,
          status: "applied",
          start_date: Date.new(2026, 11, 22),
          end_date: Date.new(2026, 12, 5),
          fetch_start_date: Date.new(2026, 11, 22),
          fetch_end_date: Date.new(2026, 12, 5),
          source_payload_hash: Digest::SHA256.hexdigest("other-batch")
        )
        TimeTrackingEntryAllocation.create!(
          company: live_company,
          time_tracking_source: source,
          time_tracking_import: other_import,
          pay_period: other_period,
          payroll_item: other_item,
          employee: live_emp,
          source_user_id: "aire-u-1",
          source_time_entry_id: "aire-carry-1",
          line_key: "carry-1",
          source_kind: "current",
          original_work_date: Date.new(2026, 12, 4),
          total_hours: BigDecimal("2.00"),
          regular_hours: BigDecimal("2.00"),
          overtime_hours: BigDecimal("0.00")
        )
      end

      report_dup = TenantScope.with_company(live_company.id) do
        described_class.call(company: live_company, pay_period: live_period, native_effective_on: Date.new(2026, 12, 6))
      end
      expect(report_dup["passed"]).to be(false)
      expect(report_dup.dig("summary", "blocker_codes")).to include("duplicate_legacy_paying_path")
    end
  end

  describe "Gate (c): independent BigDecimal money reconciliation, float rejection, and 1:1 unique adjustment matching" do
    let(:ana) { create_worker!(first_name: "Ana", last_name: "Money", pay_rate: 20, delivery_method: "direct_deposit") }
    let(:period) do
      p = build_committed_native_period!(
        workers_shifts: { ana => { Date.new(2026, 12, 7) => 8 } },
        start_date: Date.new(2026, 12, 6),
        end_date: Date.new(2026, 12, 19),
        pay_date: Date.new(2026, 12, 24)
      )
      confirm_direct_deposit!(p.payroll_items.find_by!(employee_id: ana.id), settled_on: Date.new(2026, 12, 24))
      p
    end

    it "fails closed on a $0.01 unexplained net pay or gross pay discrepancy" do
      item = period.payroll_items.find_by!(employee_id: ana.id)
      TenantScope.with_company(company.id) do
        item.update_columns(net_pay: item.net_pay.to_d - BigDecimal("0.01"))
      end

      net_report = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period.reload, native_effective_on: Date.new(2026, 12, 6))
      end
      expect(net_report["passed"]).to be(false)
      expect(net_report.dig("summary", "blocker_codes")).to include("net_pay_reconciliation_mismatch")
      expect(net_report.dig("checks", "money_reconciliation", "totals", "unexplained_net_diff")).to eq("0.01")

      TenantScope.with_company(company.id) do
        item.update_columns(gross_pay: item.gross_pay.to_d + BigDecimal("0.01"))
      end

      gross_report = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period.reload, native_effective_on: Date.new(2026, 12, 6))
      end
      expect(gross_report["passed"]).to be(false)
      expect(gross_report.dig("summary", "blocker_codes")).to include("gross_pay_reconciliation_mismatch")
      expect(gross_report.dig("checks", "money_reconciliation", "totals", "unexplained_gross_diff")).to eq("0.01")
    end

    it "enforces strict 1:1 exact-amount legacy adjustment slot matching (no split/double-claim), rejects Float inputs, and uses pure string BigDecimal formatting" do
      stub_active_fence!(effective_on: Date.new(2026, 12, 6))
      p = build_committed_native_period!(
        workers_shifts: { ana => { Date.new(2026, 12, 7) => 8 } },
        start_date: Date.new(2026, 12, 6),
        end_date: Date.new(2026, 12, 19),
        pay_date: Date.new(2026, 12, 24),
        commit: false
      )
      TenantScope.with_company(company.id) do
        native_lifecycle(p.reload, admin).unapprove!(reason: "Add bounded legacy reimbursement adjustment before close")
        item = p.payroll_items.find_by!(employee_id: ana.id)
        item.update!(
          payroll_adjustments: [
            { "label" => "Legacy Dec 4 Meal Reimbursement", "treatment" => "non_taxable_addition", "amount" => 45.50 }
          ]
        )
        item.mark_payroll_adjustments_overridden!
        item.calculate!
        item.save!
        p.update!(status: "calculated", calculated_at: Time.current, calculated_by_id: admin.id)
        native_lifecycle(p.reload, admin).approve!
        native_lifecycle(p.reload, admin).commit!
        confirm_direct_deposit!(item.reload, settled_on: Date.new(2026, 12, 24))
      end

      # Single 1:1 match passes with $0.00 diff.
      passing = TenantScope.with_company(company.id) do
        described_class.call(
          company: company,
          pay_period: p.reload,
          native_effective_on: Date.new(2026, 12, 6),
          legacy_adjustments: [
            {
              "employee_id" => ana.id,
              "original_work_date" => "2026-12-04",
              "kind" => "non_taxable_addition",
              "label" => "Legacy Dec 4 Meal Reimbursement",
              "reference_id" => "legacy-adj-4001",
              "amount" => "45.50"
            }
          ]
        )
      end
      expect(passing["passed"]).to be(true)
      expect(passing.dig("checks", "money_reconciliation", "totals", "legacy_adjustments_applied")).to eq("45.50")
      expect(passing.dig("checks", "money_reconciliation", "totals", "unexplained_legacy_adjustment_diff")).to eq("0.00")

      # Two distinct references CANNOT reuse the same $45.50 slot to report $91.00 with zero variance!
      double_claim = TenantScope.with_company(company.id) do
        described_class.call(
          company: company,
          pay_period: p.reload,
          native_effective_on: Date.new(2026, 12, 6),
          legacy_adjustments: [
            {
              "employee_id" => ana.id,
              "original_work_date" => "2026-12-04",
              "kind" => "non_taxable_addition",
              "label" => "Legacy Dec 4 Meal Reimbursement",
              "reference_id" => "legacy-adj-4001",
              "amount" => "45.50"
            },
            {
              "employee_id" => ana.id,
              "original_work_date" => "2026-12-04",
              "kind" => "non_taxable_addition",
              "label" => "Legacy Dec 4 Meal Reimbursement",
              "reference_id" => "legacy-adj-4002",
              "amount" => "45.50"
            }
          ]
        )
      end
      expect(double_claim["passed"]).to be(false)
      expect(double_claim.dig("summary", "blocker_codes")).to include("legacy_adjustment_money_mismatch")
      expect(double_claim.dig("checks", "money_reconciliation", "totals", "unexplained_legacy_adjustment_diff")).to eq("45.50")

      # Two distinct claims ($20.00 + $25.50 = $45.50) CANNOT split one $45.50 slot!
      split_claim = TenantScope.with_company(company.id) do
        described_class.call(
          company: company,
          pay_period: p.reload,
          native_effective_on: Date.new(2026, 12, 6),
          legacy_adjustments: [
            {
              "employee_id" => ana.id,
              "original_work_date" => "2026-12-04",
              "kind" => "non_taxable_addition",
              "label" => "Legacy Dec 4 Meal Reimbursement",
              "reference_id" => "legacy-adj-split-1",
              "amount" => "20.00"
            },
            {
              "employee_id" => ana.id,
              "original_work_date" => "2026-12-04",
              "kind" => "non_taxable_addition",
              "label" => "Legacy Dec 4 Meal Reimbursement",
              "reference_id" => "legacy-adj-split-2",
              "amount" => "25.50"
            }
          ]
        )
      end
      expect(split_claim["passed"]).to be(false)
      expect(split_claim.dig("summary", "blocker_codes")).to include("legacy_adjustment_money_mismatch")
      expect(split_claim.dig("checks", "money_reconciliation", "totals", "legacy_adjustments_applied")).to eq("0.00")
      expect(split_claim.dig("checks", "money_reconciliation", "totals", "unexplained_legacy_adjustment_diff")).to eq("45.50")

      # Sub-cent precision ("45.504") MUST NOT round to match "$45.50"!
      sub_cent_claim = TenantScope.with_company(company.id) do
        described_class.call(
          company: company,
          pay_period: p.reload,
          native_effective_on: Date.new(2026, 12, 6),
          legacy_adjustments: [
            {
              "employee_id" => ana.id,
              "original_work_date" => "2026-12-04",
              "kind" => "non_taxable_addition",
              "label" => "Legacy Dec 4 Meal Reimbursement",
              "reference_id" => "legacy-adj-subcent",
              "amount" => "45.504"
            }
          ]
        )
      end
      expect(sub_cent_claim["passed"]).to be(false)
      expect(sub_cent_claim.dig("summary", "blocker_codes")).to include("legacy_adjustment_money_mismatch")

      # Zero-dollar claim ("0.00") without a matching slot MUST fail closed!
      zero_dollar_claim = TenantScope.with_company(company.id) do
        described_class.call(
          company: company,
          pay_period: p.reload,
          native_effective_on: Date.new(2026, 12, 6),
          legacy_adjustments: [
            {
              "employee_id" => ana.id,
              "original_work_date" => "2026-12-04",
              "kind" => "non_taxable_addition",
              "reference_id" => "legacy-adj-zero",
              "amount" => "0.00"
            }
          ]
        )
      end
      expect(zero_dollar_claim["passed"]).to be(false)
      expect(zero_dollar_claim.dig("summary", "blocker_codes")).to include("legacy_adjustment_money_mismatch")

      # Pure string BigDecimal formatter preserves precision beyond IEEE-754 float64 and rejects Float inputs.
      verifier_instance = described_class.new(company: company, pay_period: p, native_effective_on: Date.new(2026, 12, 6))
      expect(verifier_instance.send(:fmt_dec, BigDecimal("12345678901234567890.12"))).to eq("12345678901234567890.12")
      expect { verifier_instance.send(:fmt_dec, 12.34) }.to raise_error(ArgumentError, /float/i)

      # Binary Float amount is rejected.
      float_rejected = TenantScope.with_company(company.id) do
        described_class.call(
          company: company,
          pay_period: p.reload,
          native_effective_on: Date.new(2026, 12, 6),
          legacy_adjustments: [
            {
              "employee_id" => ana.id,
              "original_work_date" => "2026-12-04",
              "kind" => "non_taxable_addition",
              "reference_id" => "legacy-adj-float",
              "amount" => 45.5
            }
          ]
        )
      end
      expect(float_rejected["passed"]).to be(false)
      expect(float_rejected.dig("summary", "blocker_codes")).to include("legacy_adjustment_money_mismatch")

      # Non-allowlisted kind with embedded PII is rejected and NEVER echoed in output JSON.
      bad_kind = TenantScope.with_company(company.id) do
        described_class.call(
          company: company,
          pay_period: p.reload,
          native_effective_on: Date.new(2026, 12, 6),
          legacy_adjustments: [
            {
              "employee_id" => ana.id,
              "original_work_date" => "2026-12-04",
              "kind" => "JaneDoe-SSN-123-45-6789",
              "amount" => "45.50"
            }
          ]
        )
      end
      expect(bad_kind["passed"]).to be(false)
      expect(bad_kind.dig("summary", "blocker_codes")).to include("legacy_adjustment_invalid_kind")
      expect(JSON.generate(bad_kind)).not_to include("JaneDoe-SSN-123-45-6789")
    end
  end

  describe "Gate (d): fresh approval seal (no stale fallback) and unconditional recovery payday deadline" do
    let(:ana) { create_worker!(first_name: "Ana", last_name: "Freshness", pay_rate: 20, delivery_method: "direct_deposit") }

    it "fails closed with missing_approval_seal when approved_at has no matching seal even if an older seal exists" do
      period = build_committed_native_period!(
        workers_shifts: { ana => { Date.new(2026, 12, 7) => 8 } },
        start_date: Date.new(2026, 12, 6),
        end_date: Date.new(2026, 12, 19),
        pay_date: Date.new(2026, 12, 24),
        commit: false
      )
      # Simulate a newer approval timestamp with NO corresponding seal row.
      TenantScope.with_company(company.id) do
        period.update_columns(approved_at: period.approved_at + 10.minutes)
      end

      report = TenantScope.with_company(company.id) do
        described_class.call(
          company: company,
          pay_period: period.reload,
          native_effective_on: Date.new(2026, 12, 6),
          stage: "pre_commit"
        )
      end

      expect(report["passed"]).to be(false)
      expect(report.dig("summary", "blocker_codes")).to include("missing_approval_seal")
    end

    it "passes via approved timely PayrollLateCorrectionDisposition and enforces target payday deadline even when committed" do
      stub_active_fence!(effective_on: Date.new(2026, 12, 6))
      period = build_committed_native_period!(
        workers_shifts: { ana => { Date.new(2026, 12, 7) => 8 } },
        start_date: Date.new(2026, 12, 6),
        end_date: Date.new(2026, 12, 19),
        pay_date: Date.new(2026, 12, 24),
        commit: true
      )
      confirm_direct_deposit!(period.payroll_items.find_by!(employee_id: ana.id), settled_on: Date.new(2026, 12, 24))

      # Late shift recorded after commit -> blocked without disposition.
      native_pay_shift!(company: company, employee: ana, activation: setup[:activation], work_date: Date.new(2026, 12, 10), hours: 4)

      blocked = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period.reload, native_effective_on: Date.new(2026, 12, 6))
      end
      expect(blocked["passed"]).to be(false)
      expect(blocked.dig("summary", "blocker_codes")).to include("stale_approval_after_correction")

      # Record approved, timely, single-payer PayrollLateCorrectionDisposition targeting next regular payroll.
      next_period = native_pay_period!(
        company,
        start_date: Date.new(2026, 12, 20),
        end_date: Date.new(2027, 1, 2),
        pay_date: Date.new(2027, 1, 7)
      )
      TenantScope.with_company(company.id) do
        freshness = PayrollSourceFreshness.new(period.reload)
        digest = freshness.status_payload.fetch("expected_source_digest")
        freshness.record_disposition!(
          actor: admin,
          expected_source_digest: digest,
          paying_path: "next_regular_payroll",
          deliver_by: Date.new(2027, 1, 7).iso8601,
          target_pay_period_id: next_period.id,
          reason: "Pay late Thursday native shift on the next regular payroll"
        )
      end

      recovered = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period.reload, native_effective_on: Date.new(2026, 12, 6))
      end
      expect(recovered["passed"]).to be(true)
      expect(recovered.dig("checks", "approval_freshness", "state")).to eq("covered_by_late_correction_disposition")

      # Advance business clock past deliver_by with target still uncommitted -> overdue!
      travel_to Time.find_zone!(NativeTimePayFixture::GUAM).local(2027, 1, 10, 12, 0)
      overdue_report = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period.reload, native_effective_on: Date.new(2026, 12, 6))
      end
      expect(overdue_report["passed"]).to be(false)
      expect(overdue_report.dig("summary", "blocker_codes")).to include("late_correction_disposition_overdue")

      # Even if the target recovery payroll IS committed, a pay_date AFTER deliver_by (e.g. Jan 10 > Jan 7) MUST fail!
      TenantScope.with_company(company.id) do
        next_period.update_columns(status: "committed", committed_at: Time.current, pay_date: Date.new(2027, 1, 10))
      end
      late_committed_report = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period.reload, native_effective_on: Date.new(2026, 12, 6))
      end
      expect(late_committed_report["passed"]).to be(false)
      expect(late_committed_report.dig("summary", "blocker_codes")).to include("invalid_late_correction_disposition")
    end
  end

  describe "Gate (e): authoritative DB delivery evidence, AS_OF cap, allowlisted remediation, and check chain validation" do
    let(:ana) { create_worker!(first_name: "Ana", last_name: "Check", pay_rate: 20, delivery_method: "paper_check") }
    let(:ben) { create_worker!(first_name: "Ben", last_name: "Ach", pay_rate: 25, delivery_method: "direct_deposit") }

    let!(:period) do
      build_committed_native_period!(
        workers_shifts: {
          ana => { Date.new(2026, 12, 7) => 8 },
          ben => { Date.new(2026, 12, 8) => 8 }
        },
        start_date: Date.new(2026, 12, 6),
        end_date: Date.new(2026, 12, 19),
        pay_date: Date.new(2026, 12, 24)
      )
    end

    it "never allows supplemental JSON to fabricate missing DB check delivery or ACH settlement evidence" do
      ana_item = period.payroll_items.find_by!(employee_id: ana.id)
      ben_item = period.payroll_items.find_by!(employee_id: ben.id)

      report = TenantScope.with_company(company.id) do
        described_class.call(
          company: company,
          pay_period: period,
          native_effective_on: Date.new(2026, 12, 6),
          delivery_evidence: {
            "items" => [
              { "payroll_item_id" => ana_item.id, "method" => "paper_check", "delivered_on" => "2026-12-24", "authoritative" => true },
              { "payroll_item_id" => ben_item.id, "method" => "direct_deposit", "settled_on" => "2026-12-24", "authoritative" => true }
            ]
          }
        )
      end

      expect(report["passed"]).to be(false)
      expect(report["on_time_delivery_verified"]).to be(false)
      expect(report.dig("summary", "blocker_codes")).to include("missing_delivery_evidence")
      expect(report.dig("checks", "delivery_evidence", "missing_or_unverified_count")).to eq(2)
    end

    it "rejects future as_of dates capped at business today" do
      ana_item = period.payroll_items.find_by!(employee_id: ana.id)
      ben_item = period.payroll_items.find_by!(employee_id: ben.id)
      deliver_paper_check!(ana_item, check_number: "9101", delivered_on: Date.new(2026, 12, 24))
      confirm_direct_deposit!(ben_item, settled_on: Date.new(2026, 12, 24))

      report = TenantScope.with_company(company.id) do
        described_class.call(
          company: company,
          pay_period: period.reload,
          native_effective_on: Date.new(2026, 12, 6),
          as_of: Date.new(2026, 12, 30)
        )
      end

      expect(report["passed"]).to be(false)
      expect(report["as_of"]).to eq("2026-12-24")
      expect(report.dig("summary", "blocker_codes")).to include("future_as_of_date")
    end

    it "rejects an orphaned check void without a matching replacement or reprint event" do
      stub_active_fence!(effective_on: Date.new(2026, 12, 6))
      ana_item = period.payroll_items.find_by!(employee_id: ana.id)
      ben_item = period.payroll_items.find_by!(employee_id: ben.id)
      confirm_direct_deposit!(ben_item, settled_on: Date.new(2026, 12, 24))

      TenantScope.with_company(company.id) do
        ana_item.update_columns(check_number: "5002", check_date: Date.new(2026, 12, 24), voided: false)
        ana_item.check_events.create!(user: admin, event_type: "voided", check_number: "5001", effective_on: Date.new(2026, 12, 24), reason: "Damaged stock before reprint")
        ana_item.check_events.create!(user: admin, event_type: "delivered", check_number: "5002", effective_on: Date.new(2026, 12, 24), evidence_type: "hand_delivery")
      end

      orphan_void = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period.reload, native_effective_on: Date.new(2026, 12, 6))
      end
      expect(orphan_void["passed"]).to be(false)
      expect(orphan_void.dig("summary", "blocker_codes")).to include("invalid_check_replacement_chain")
    end

    it "rejects a check reprint event without a prior void event" do
      stub_active_fence!(effective_on: Date.new(2026, 12, 6))
      ana_item = period.payroll_items.find_by!(employee_id: ana.id)
      ben_item = period.payroll_items.find_by!(employee_id: ben.id)
      confirm_direct_deposit!(ben_item, settled_on: Date.new(2026, 12, 24))

      TenantScope.with_company(company.id) do
        ana_item.update_columns(check_number: "5102", reprint_of_check_number: "5101", check_date: Date.new(2026, 12, 24), voided: false)
        ana_item.check_events.create!(user: admin, event_type: "reprinted", check_number: "5102", effective_on: Date.new(2026, 12, 24))
        ana_item.check_events.create!(user: admin, event_type: "delivered", check_number: "5102", effective_on: Date.new(2026, 12, 24), evidence_type: "hand_delivery")
      end

      reprint_no_void = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period.reload, native_effective_on: Date.new(2026, 12, 6))
      end
      expect(reprint_no_void["passed"]).to be(false)
      expect(reprint_no_void.dig("summary", "blocker_codes")).to include("invalid_check_replacement_chain")
    end

    it "rejects a delivered event preceding a subsequent reprint and passes once delivered after the final reprint" do
      stub_active_fence!(effective_on: Date.new(2026, 12, 6))
      ana_item = period.payroll_items.find_by!(employee_id: ana.id)
      ben_item = period.payroll_items.find_by!(employee_id: ben.id)
      confirm_direct_deposit!(ben_item, settled_on: Date.new(2026, 12, 24))

      TenantScope.with_company(company.id) do
        ana_item.update_columns(check_number: "5202", reprint_of_check_number: "5201", check_date: Date.new(2026, 12, 24), voided: false)
        ana_item.check_events.create!(user: admin, event_type: "voided", check_number: "5201", effective_on: Date.new(2026, 12, 24), reason: "Damaged original check")
        ana_item.check_events.create!(user: admin, event_type: "delivered", check_number: "5202", effective_on: Date.new(2026, 12, 24), evidence_type: "hand_delivery")
        ana_item.check_events.create!(user: admin, event_type: "reprinted", check_number: "5202", effective_on: Date.new(2026, 12, 24))
      end

      delivered_before_reprint = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period.reload, native_effective_on: Date.new(2026, 12, 6))
      end
      expect(delivered_before_reprint["passed"]).to be(false)
      expect(delivered_before_reprint.dig("summary", "blocker_codes")).to include("invalid_check_replacement_chain")

      TenantScope.with_company(company.id) do
        ana_item.check_events.create!(user: admin, event_type: "delivered", check_number: "5202", effective_on: Date.new(2026, 12, 24), evidence_type: "hand_delivery")
      end

      valid_chain = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period.reload, native_effective_on: Date.new(2026, 12, 6))
      end
      expect(valid_chain["passed"]).to be(true)
      expect(valid_chain["on_time_delivery_verified"]).to be(true)
    end

    it "matches every void 1:1 to a replacement/reprint and rejects void A -> void B -> reprint C from B -> deliver C" do
      stub_active_fence!(effective_on: Date.new(2026, 12, 6))
      ana_item = period.payroll_items.find_by!(employee_id: ana.id)
      ben_item = period.payroll_items.find_by!(employee_id: ben.id)
      confirm_direct_deposit!(ben_item, settled_on: Date.new(2026, 12, 24))

      TenantScope.with_company(company.id) do
        ana_item.update_columns(check_number: "5303", reprint_of_check_number: "5302", check_date: Date.new(2026, 12, 24), voided: false)
        ana_item.check_events.create!(user: admin, event_type: "voided", check_number: "5301", effective_on: Date.new(2026, 12, 24), reason: "Void check A")
        ana_item.check_events.create!(user: admin, event_type: "voided", check_number: "5302", effective_on: Date.new(2026, 12, 24), reason: "Void check B")
        ana_item.check_events.create!(user: admin, event_type: "reprinted", check_number: "5303", effective_on: Date.new(2026, 12, 24), details: { "reprint_of_check_number" => "5302" })
        ana_item.check_events.create!(user: admin, event_type: "delivered", check_number: "5303", effective_on: Date.new(2026, 12, 24), evidence_type: "hand_delivery")
      end

      unmatched_void = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period.reload, native_effective_on: Date.new(2026, 12, 6))
      end
      expect(unmatched_void["passed"]).to be(false)
      expect(unmatched_void.dig("summary", "blocker_codes")).to include("invalid_check_replacement_chain")
    end

    it "rejects a multi-hop reissue chain when an intermediate replacement omits its origin (void A -> replace B without origin -> void B -> reprint C from B -> deliver C)" do
      stub_active_fence!(effective_on: Date.new(2026, 12, 6))
      ana_item = period.payroll_items.find_by!(employee_id: ana.id)
      ben_item = period.payroll_items.find_by!(employee_id: ben.id)
      confirm_direct_deposit!(ben_item, settled_on: Date.new(2026, 12, 24))

      TenantScope.with_company(company.id) do
        ana_item.update_columns(check_number: "5403", reprint_of_check_number: "5402", check_date: Date.new(2026, 12, 24), voided: false)
        ana_item.check_events.create!(user: admin, event_type: "voided", check_number: "5401", effective_on: Date.new(2026, 12, 24), reason: "Void check A")
        ana_item.check_events.create!(user: admin, event_type: "replaced", check_number: "5402", effective_on: Date.new(2026, 12, 24))
        ana_item.check_events.create!(user: admin, event_type: "voided", check_number: "5402", effective_on: Date.new(2026, 12, 24), reason: "Void check B")
        ana_item.check_events.create!(user: admin, event_type: "reprinted", check_number: "5403", effective_on: Date.new(2026, 12, 24), details: { "reprint_of_check_number" => "5402" })
        ana_item.check_events.create!(user: admin, event_type: "delivered", check_number: "5403", effective_on: Date.new(2026, 12, 24), evidence_type: "hand_delivery")
      end

      missing_origin = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period.reload, native_effective_on: Date.new(2026, 12, 6))
      end
      expect(missing_origin["passed"]).to be(false)
      expect(missing_origin.dig("summary", "blocker_codes")).to include("invalid_check_replacement_chain")
      chain_blocker = missing_origin["blockers"].find { |b| b["code"] == "invalid_check_replacement_chain" }
      expect(chain_blocker.dig("details", "reason")).to eq("reprint_missing_origin")
    end

    it "rejects arbitrary non-allowlisted remediation codes (preventing PII leak) and accepts allowlisted remediation codes" do
      stub_active_fence!(effective_on: Date.new(2026, 12, 6))
      travel_to Time.find_zone!(NativeTimePayFixture::GUAM).local(2026, 12, 26, 12, 0)
      ana_item = period.payroll_items.find_by!(employee_id: ana.id)
      ben_item = period.payroll_items.find_by!(employee_id: ben.id)

      deliver_paper_check!(ana_item, check_number: "7001", delivered_on: Date.new(2026, 12, 26))
      confirm_direct_deposit!(ben_item, settled_on: Date.new(2026, 12, 24))

      # Arbitrary free-text remediation code containing PII -> rejected & NOT echoed.
      bad_remediation = TenantScope.with_company(company.id) do
        described_class.call(
          company: company,
          pay_period: period.reload,
          native_effective_on: Date.new(2026, 12, 6),
          delivery_evidence: {
            "remediations" => [
              {
                "payroll_item_id" => ana_item.id,
                "remediation_recorded" => true,
                "remediation_code" => "SecretEmployeeName_LatePickup",
                "remediated_on" => "2026-12-26"
              }
            ]
          }
        )
      end
      expect(bad_remediation["passed"]).to be(false)
      expect(bad_remediation.dig("summary", "blocker_codes")).to include("invalid_delivery_remediation")
      expect(JSON.generate(bad_remediation)).not_to include("SecretEmployeeName_LatePickup")

      # Allowlisted closed-enum remediation code passes delivery gate while honestly keeping on_time_delivery_verified == false.
      remediated = TenantScope.with_company(company.id) do
        described_class.call(
          company: company,
          pay_period: period.reload,
          native_effective_on: Date.new(2026, 12, 6),
          delivery_evidence: {
            "remediations" => [
              {
                "payroll_item_id" => ana_item.id,
                "remediation_recorded" => true,
                "remediation_code" => "courier_delay",
                "remediated_on" => "2026-12-26"
              }
            ]
          }
        )
      end
      expect(remediated["passed"]).to be(true)
      expect(remediated["on_time_delivery_verified"]).to be(false)
      expect(remediated.dig("checks", "delivery_evidence", "late_remediated_count")).to eq(1)
    end
  end

  describe "exact p3.16 TimekeepingPeriodOwnershipFence seam" do
    let(:ana) { create_worker!(first_name: "Ana", last_name: "Fence", pay_rate: 20, delivery_method: "direct_deposit") }
    let!(:period) do
      p = build_committed_native_period!(
        workers_shifts: { ana => { Date.new(2026, 12, 7) => 8 } },
        start_date: Date.new(2026, 12, 6),
        end_date: Date.new(2026, 12, 19),
        pay_date: Date.new(2026, 12, 24)
      )
      confirm_direct_deposit!(p.payroll_items.find_by!(employee_id: ana.id), settled_on: Date.new(2026, 12, 24))
      p
    end

    def stub_fence!(row)
      fake_fence_class = class_double("TimekeepingPeriodOwnershipFence")
      allow(fake_fence_class).to receive(:table_exists?).and_return(true)
      allow(fake_fence_class).to receive(:find_by).with(company_id: company.id).and_return(row)
      allow_fence_relation!(fake_fence_class, company, row)
      stub_const("TimekeepingPeriodOwnershipFence", fake_fence_class)
    end

    it "fails closed with fence_not_deployed when TimekeepingPeriodOwnershipFence is undefined, rejects arbitrary source_id when company has no sources, and validates live source binding" do
      # Undefined TimekeepingPeriodOwnershipFence MUST fail closed with fence_not_deployed
      # (p3.16 now defines it, so hide it to keep a Payroll without p3.16 covered).
      hide_const("TimekeepingPeriodOwnershipFence")
      allow(Timekeeping::PeriodOwnershipFence).to receive(:fence_for).and_return(nil)
      undeployed_report = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period, native_effective_on: Date.new(2026, 12, 6))
      end
      expect(undeployed_report["passed"]).to be(false)
      expect(undeployed_report["fence_checked"]).to be(false)
      expect(undeployed_report.dig("summary", "blocker_codes")).to include("fence_not_deployed")
      allow(Timekeeping::PeriodOwnershipFence).to receive(:fence_for).and_call_original

      fence_struct = Struct.new(:id, :company_id, :state, :native_effective_on, :activation_generation, :time_tracking_source_id)

      # legacy_only MUST fail closed!
      stub_fence!(fence_struct.new(77, company.id, "legacy_only", Date.new(2026, 12, 6), 1, nil))
      legacy_report = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period, native_effective_on: Date.new(2026, 12, 6))
      end
      expect(legacy_report["passed"]).to be(false)
      expect(legacy_report["fence_checked"]).to be(true)
      expect(legacy_report.dig("summary", "blocker_codes")).to include("period_ownership_fence_conflict")

      # nil or zero activation_generation MUST fail closed!
      [ nil, 0 ].each do |bad_gen|
        stub_fence!(fence_struct.new(77, company.id, "native_active", Date.new(2026, 12, 6), bad_gen, nil))
        gen_report = TenantScope.with_company(company.id) do
          described_class.call(company: company, pay_period: period, native_effective_on: Date.new(2026, 12, 6))
        end
        expect(gen_report["passed"]).to be(false)
        expect(gen_report.dig("summary", "blocker_codes")).to include("period_ownership_fence_conflict")
      end

      # Company has NO TimeTrackingSource rows, yet fence sets time_tracking_source_id = 999 -> MUST fail closed!
      stub_fence!(fence_struct.new(77, company.id, "native_active", Date.new(2026, 12, 6), 1, 999))
      phantom_source_report = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period, native_effective_on: Date.new(2026, 12, 6))
      end
      expect(phantom_source_report["passed"]).to be(false)
      expect(phantom_source_report.dig("summary", "blocker_codes")).to include("period_ownership_fence_conflict")

      # Non-demo live company migrating from external clock: nil source_id OR mismatched source_id MUST fail, real matching source_id passes!
      ctx = create_live_aire_company!
      live_company = ctx[:company]
      live_period = create_live_native_period!(
        ctx: ctx,
        start_date: Date.new(2026, 12, 6),
        end_date: Date.new(2026, 12, 19),
        pay_date: Date.new(2026, 12, 24),
        worker_configs: [
          {
            employee: ctx[:employee],
            native_days: { Date.new(2026, 12, 7) => 8 },
            item_regular: BigDecimal("8.00"),
            item_overtime: BigDecimal("0.00")
          }
        ]
      )
      stub_active_fence!(target_company: live_company, effective_on: Date.new(2026, 12, 6), source_id: nil, generation: 1)
      nil_live_source_report = TenantScope.with_company(live_company.id) do
        described_class.call(company: live_company, pay_period: live_period, native_effective_on: Date.new(2026, 12, 6))
      end
      expect(nil_live_source_report["passed"]).to be(false)
      expect(nil_live_source_report.dig("summary", "blocker_codes")).to include("period_ownership_fence_conflict")

      stub_active_fence!(
        target_company: live_company,
        effective_on: Date.new(2026, 12, 6),
        source_id: ctx[:source].id + 999,
        generation: 1
      )
      mismatch_source_report = TenantScope.with_company(live_company.id) do
        described_class.call(company: live_company, pay_period: live_period, native_effective_on: Date.new(2026, 12, 6))
      end
      expect(mismatch_source_report["passed"]).to be(false)
      expect(mismatch_source_report.dig("summary", "blocker_codes")).to include("period_ownership_fence_conflict")

      stub_active_fence!(
        target_company: live_company,
        effective_on: Date.new(2026, 12, 6),
        source_id: ctx[:source].id,
        generation: 1
      )
      active_live_report = TenantScope.with_company(live_company.id) do
        described_class.call(company: live_company, pay_period: live_period, native_effective_on: Date.new(2026, 12, 6))
      end
      expect(active_live_report["passed"]).to be(true)
      expect(active_live_report["fence_checked"]).to be(true)
      expect(active_live_report.dig("checks", "period_ownership_fence")).to include(
        "available" => true,
        "fence_checked" => true,
        "status" => "passed",
        "state" => "native_active",
        "activation_generation" => 1,
        "time_tracking_source_id" => ctx[:source].id
      )
    end
  end

  describe "rake task timekeeping_cutover:verify_first_native_close" do
    let(:ana) { create_worker!(first_name: "Ana", last_name: "RakeSecret", pay_rate: 20, delivery_method: "direct_deposit") }
    let!(:period) do
      build_committed_native_period!(
        workers_shifts: { ana => { Date.new(2026, 12, 7) => 8 } },
        start_date: Date.new(2026, 12, 6),
        end_date: Date.new(2026, 12, 19),
        pay_date: Date.new(2026, 12, 24)
      )
    end

    before do
      Rails.application.load_tasks unless Rake::Task.task_defined?("timekeeping_cutover:verify_first_native_close")
    end

    def invoke_verify_task(env_overrides, verbose: $VERBOSE)
      prior = env_overrides.keys.index_with { |k| ENV[k] }
      env_overrides.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v.to_s }
      stdout_io = StringIO.new
      stderr_io = StringIO.new
      orig_stdout = $stdout
      orig_stderr = $stderr
      orig_verbose = $VERBOSE
      $stdout = stdout_io
      $stderr = stderr_io
      $VERBOSE = verbose
      exited = false
      begin
        task = Rake::Task["timekeeping_cutover:verify_first_native_close"]
        task.reenable
        task.invoke
      rescue SystemExit => e
        exited = e.status
      ensure
        $stdout = orig_stdout
        $stderr = orig_stderr
        $VERBOSE = orig_verbose
        prior.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
      end
      { stdout: stdout_io.string, stderr: stderr_io.string, exit_status: exited }
    end

    it "prints DB target unconditionally under -W0 before ENV reads, sanitizes errors, and exits non-zero on failure / 0 on pass" do
      # Even under ruby -W0 ($VERBOSE = nil) and missing ENV, db_target is printed first to stderr.
      missing_run = invoke_verify_task(
        { "COMPANY_ID" => nil, "PAY_PERIOD_ID" => nil, "NATIVE_EFFECTIVE_ON" => nil },
        verbose: nil
      )
      expect(missing_run[:exit_status]).to eq(1)
      expect(missing_run[:stderr]).to include("db_target=")
      expect(missing_run[:stderr]).to include("error_code=missing_required_env")

      # Invalid date containing PII is NEVER echoed in error output.
      bad_date_run = invoke_verify_task(
        {
          "COMPANY_ID" => company.id.to_s,
          "PAY_PERIOD_ID" => period.id.to_s,
          "NATIVE_EFFECTIVE_ON" => "PrivateName-123-45-6789"
        },
        verbose: nil
      )
      expect(bad_date_run[:exit_status]).to eq(1)
      expect(bad_date_run[:stderr]).to include("db_target=")
      expect(bad_date_run[:stderr]).to include("error_code=invalid_arguments")
      expect(bad_date_run[:stderr]).not_to include("PrivateName-123-45-6789")

      env_vars = {
        "COMPANY_ID" => company.id.to_s,
        "PAY_PERIOD_ID" => period.id.to_s,
        "NATIVE_EFFECTIVE_ON" => "2026-12-06"
      }

      # Missing delivery evidence -> exits 1 with valid zero-PII JSON.
      failed_run = invoke_verify_task(env_vars, verbose: nil)
      expect(failed_run[:exit_status]).to eq(1)
      expect(failed_run[:stderr]).to include("db_target=")
      parsed_fail = JSON.parse(failed_run[:stdout])
      expect(parsed_fail["passed"]).to be(false)
      expect(parsed_fail.dig("summary", "blocker_codes")).to include("missing_delivery_evidence")
      expect(failed_run[:stdout]).not_to include(ana.last_name)

      # After recording on-time ACH settlement -> exits 0 with passed: true.
      stub_active_fence!(effective_on: Date.new(2026, 12, 6))
      confirm_direct_deposit!(period.payroll_items.find_by!(employee_id: ana.id), settled_on: Date.new(2026, 12, 24))
      passed_run = invoke_verify_task(env_vars, verbose: nil)
      expect(passed_run[:exit_status]).to be(false)
      expect(passed_run[:stderr]).to include("db_target=")
      parsed_pass = JSON.parse(passed_run[:stdout])
      expect(parsed_pass["passed"]).to be(true)
      expect(parsed_pass["on_time_delivery_verified"]).to be(true)
      expect(parsed_pass["report_sha256"]).to match(/\A[0-9a-f]{64}\z/)
      expect(parsed_pass[:stdout].to_s).not_to include(company.name)
    end
  end
end

RSpec.describe "Timekeeping::Cutover::FirstNativeCloseVerifier non-transactional Postgres read-only enforcement" do
  self.use_transactional_tests = false

  let!(:organization) { create(:organization, name: "RO Probe Org #{SecureRandom.hex(4)}") }
  let!(:company) do
    create(
      :company,
      organization: organization,
      name: "RO Probe Co #{SecureRandom.hex(4)}",
      payroll_environment: "live",
      demo: false,
      subdomain_slug: "ro-probe-#{SecureRandom.hex(3)}",
      auto_create_fit_check: false
    )
  end
  let!(:pay_period) do
    TenantScope.with_company(company.id) do
      create(
        :pay_period,
        company: company,
        start_date: Date.new(2026, 12, 6),
        end_date: Date.new(2026, 12, 19),
        pay_date: Date.new(2026, 12, 24),
        status: "draft"
      )
    end
  end

  after do
    TenantScope.as_system(reason: "Cleanup non-transactional read-only probe") do
      PayPeriod.where(id: pay_period.id).delete_all
      Company.where(id: company.id).delete_all
      Organization.where(id: organization.id).delete_all
    end
  end

  it "enforces PostgreSQL SET TRANSACTION READ ONLY so Postgres itself rejects writes inside read_snapshot" do
    expect(ApplicationRecord.connection.open_transactions).to eq(0)
    verifier = Timekeeping::Cutover::FirstNativeCloseVerifier.new(
      company: company,
      pay_period: pay_period,
      native_effective_on: Date.new(2026, 12, 6)
    )

    TenantScope.with_company(company.id) do
      # 1. Rails while_preventing_writes raises ActiveRecord::ReadOnlyError.
      expect do
        verifier.send(:read_snapshot) do
          ApplicationRecord.connection.execute("UPDATE pay_periods SET notes = 'blocked' WHERE id = #{pay_period.id}")
        end
      end.to raise_error(ActiveRecord::ReadOnlyError)

      # 2. Even executing directly on the raw PG connection (bypassing Rails while_preventing_writes),
      #    PostgreSQL itself rejects the write with PG::ReadOnlySqlTransaction because
      #    SET TRANSACTION READ ONLY is active on the transaction.
      expect do
        verifier.send(:read_snapshot) do
          ApplicationRecord.connection.raw_connection.exec("UPDATE pay_periods SET notes = 'blocked' WHERE id = #{pay_period.id}")
        end
      end.to raise_error(PG::ReadOnlySqlTransaction)
    end
  end
end
