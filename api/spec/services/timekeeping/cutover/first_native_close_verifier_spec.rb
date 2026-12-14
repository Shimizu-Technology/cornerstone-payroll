# frozen_string_literal: true

require "rails_helper"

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

    authorize_native_pay!(company, admin, starts_on: start_date)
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
    live_emp = TenantScope.as_system(reason: "Create live cutover employee") do
      create(
        :employee,
        :hourly,
        company: live_company,
        department: nil,
        first_name: "Lina",
        last_name: "Cutover",
        pay_rate: 20,
        payment_delivery_method: "direct_deposit",
        readiness_gate_enforced: false
      )
    end
    TenantScope.with_company(live_company.id) do
      EmployeeWorkProfile.create!(
        company: live_company,
        employee: live_emp,
        effective_on: Date.new(2026, 1, 1),
        pay_basis: "hourly",
        overtime_status: "nonexempt",
        timekeeping_mode: "manual",
        source: "operator_confirmed",
        confirmation_status: "confirmed",
        confirmed_by: live_admin,
        confirmed_at: Time.current
      )
      TimekeepingClockSubject.create!(company: live_company, employee: live_emp)
    end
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

  def create_live_native_period!(ctx:, start_date:, end_date:, pay_date:, native_days:, item_regular:, item_overtime:)
    live_company = ctx[:company]
    live_admin = ctx[:admin]
    live_emp = ctx[:employee]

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
      item = period.payroll_items.create!(
        company: live_company,
        employee: live_emp,
        employment_type: "hourly",
        pay_rate: 20,
        hours_worked: item_regular,
        overtime_hours: item_overtime,
        payment_delivery_method: "direct_deposit",
        hours_source_key: Timekeeping::NativePayApply::SOURCE_KEY,
        timekeeping_source: Timekeeping::NativePayApply::TIMEKEEPING_SOURCE
      )
      native_days.each do |work_date, hours|
        dtr = DailyTimeRecord.create!(
          company: live_company,
          employee: live_emp,
          work_date: work_date,
          workweek_started_on: work_date - work_date.wday.days,
          scheduled_hours: 0,
          actual_worked_hours: hours,
          pto_hours: 0,
          holiday_hours: 0,
          source: DailyTimeRecord::NATIVE_CLOCK_SOURCE,
          ledger_key: DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY,
          revision: 1,
          projection_fingerprint: Digest::SHA256.hexdigest("live-dtr-#{live_emp.id}-#{work_date}"),
          projection_evidence: { "schema_version" => 1, "work_date" => work_date.iso8601 }
        )
        item.payroll_time_allocations.create!(
          company: live_company,
          employee: live_emp,
          daily_time_record: dtr,
          work_date: work_date,
          regular_hours: hours,
          overtime_hours: 0,
          ledger_key: DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY,
          source: DailyTimeRecord::NATIVE_CLOCK_SOURCE
        )
      end
      item.calculate!
      item.save!
      calc_time = Time.current
      approve_time = calc_time + 1.second
      commit_time = approve_time + 1.second
      period.update!(status: "calculated", calculated_at: calc_time, calculated_by_id: live_admin.id)
      period.update!(status: "approved", approved_at: approve_time, approved_by_id: live_admin.id)
      PayrollSourceFreshness.new(period.reload).seal!(stage: "staff_approval", actor: live_admin, at: approve_time)
      period.update!(status: "committed", committed_at: commit_time, committed_by_id: live_admin.id)
      PayrollSourceFreshness.new(period.reload).seal!(stage: "commit", actor: live_admin, at: commit_time)
      DirectDepositPaymentConfirmation.create!(
        payroll_item: item.reload,
        user: live_admin,
        settled_on: pay_date,
        bank_reference: "LIVE-ACH-SETTLE-01"
      )
    end
    period.reload
  end

  describe "clean first-native payroll close (Sunday-aligned boundary)" do
    let(:ana) { create_worker!(first_name: "Ana", last_name: "Confidential", pay_rate: 20, delivery_method: "paper_check") }
    let(:ben) { create_worker!(first_name: "Ben", last_name: "PrivateName", pay_rate: 25, delivery_method: "direct_deposit") }

    let(:period) do
      build_committed_native_period!(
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
    end

    before do
      ana_item = period.payroll_items.find_by!(employee_id: ana.id)
      ben_item = period.payroll_items.find_by!(employee_id: ben.id)
      deliver_paper_check!(ana_item, check_number: "9001", delivered_on: Date.new(2026, 12, 24))
      confirm_direct_deposit!(ben_item, settled_on: Date.new(2026, 12, 24))
    end

    it "passes all five gates, emits deterministic SHA-256 zero-PII report, and performs zero DB writes" do
      counts_before = TenantScope.with_company(company.id) do
        {
          seals: PayrollSourceSeal.count,
          audit_logs: AuditLog.count,
          check_events: CheckEvent.count,
          apps: NativeTimePayApplication.count,
          items: PayrollItem.count
        }
      end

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

      counts_after = TenantScope.with_company(company.id) do
        {
          seals: PayrollSourceSeal.count,
          audit_logs: AuditLog.count,
          check_events: CheckEvent.count,
          apps: NativeTimePayApplication.count,
          items: PayrollItem.count
        }
      end

      expect(counts_after).to eq(counts_before)
      expect(report_one["passed"]).to be(true)
      expect(report_one["on_time_delivery_verified"]).to be(true)
      expect(report_one["read_only"]).to be(true)
      expect(report_one["blockers"]).to eq([])
      expect(report_one["report_sha256"]).to match(/\A[0-9a-f]{64}\z/)
      expect(report_one).to eq(report_two)

      recomputed_sha = Digest::SHA256.hexdigest(JSON.generate(report_one.except("report_sha256")))
      expect(report_one["report_sha256"]).to eq(recomputed_sha)

      expect(report_one.dig("checks", "boundary_ownership", "passed")).to be(true)
      expect(report_one.dig("checks", "spanning_workweek", "passed")).to be(true)
      expect(report_one.dig("checks", "spanning_workweek", "spans_workweek")).to be(false)
      expect(report_one.dig("checks", "money_reconciliation", "passed")).to be(true)
      expect(report_one.dig("checks", "money_reconciliation", "totals", "unexplained_gross_diff")).to eq("0.00")
      expect(report_one.dig("checks", "money_reconciliation", "totals", "unexplained_deductions_diff")).to eq("0.00")
      expect(report_one.dig("checks", "money_reconciliation", "totals", "unexplained_net_diff")).to eq("0.00")
      expect(report_one.dig("checks", "approval_freshness", "passed")).to be(true)
      expect(report_one.dig("checks", "delivery_evidence", "passed")).to be(true)
      expect(report_one.dig("checks", "delivery_evidence", "verified_on_time_count")).to eq(2)
      expect(report_one.dig("checks", "period_ownership_fence")).to include("available" => false, "status" => "not_present")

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
        "PRIVATE-RECEIPT-SECRET-123",
        "9001"
      ].each do |forbidden|
        expect(serialized).not_to include(forbidden)
      end
    end
  end

  describe "mid-week boundary spanning workweek (Jan 1, 2027 Friday -> Sun Dec 27..Thu Dec 31 legacy + Fri Jan 1..Sat Jan 2 native)" do
    let(:native_effective_on) { Date.new(2027, 1, 1) } # Friday
    let(:ana) { create_worker!(first_name: "Ana", last_name: "Spanner", pay_rate: 20, delivery_method: "direct_deposit") }

    before do
      ensure_verified_2027_tax_year!
      travel_to Time.find_zone!(NativeTimePayFixture::GUAM).local(2027, 1, 19, 15, 0)
    end

    def build_jan_2027_period!(reconcile_spanning_ot: true)
      # Native hours: Fri Jan 1 (8h) + Sat Jan 2 (4h) = 12h in spanning workweek Sun Dec 27..Sat Jan 2,
      # plus Mon Jan 4..Fri Jan 8 (40h in week 2).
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
        # Prior-week legacy hours Dec 28..31 = 36h -> Fri Jan 1 (8h) splits into 4h reg + 4h OT,
        # Sat Jan 2 (4h) is 4h OT. Total native period: 4 + 40 = 44h reg, 8h OT.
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
        described_class.call(
          company: company,
          pay_period: period,
          native_effective_on: native_effective_on
        )
      end

      expect(report["passed"]).to be(false)
      expect(report.dig("checks", "spanning_workweek", "spans_workweek")).to be(true)
      expect(report.dig("checks", "spanning_workweek", "spanning_workweek_start")).to eq("2026-12-27")
      expect(report.dig("checks", "spanning_workweek", "spanning_workweek_end")).to eq("2027-01-02")
      expect(report.dig("checks", "spanning_workweek", "prior_week_legacy_start")).to eq("2026-12-27")
      expect(report.dig("checks", "spanning_workweek", "prior_week_legacy_end")).to eq("2026-12-31")
      expect(report.dig("summary", "blocker_codes")).to include("missing_spanning_workweek_evidence")
    end

    it "fails closed with missing_spanning_workweek_evidence when evidence is marked non-authoritative" do
      period = build_jan_2027_period!(reconcile_spanning_ot: true)

      report = TenantScope.with_company(company.id) do
        described_class.call(
          company: company,
          pay_period: period,
          native_effective_on: native_effective_on,
          spanning_workweek_evidence: { "authoritative" => false, "employees" => [] }
        )
      end

      expect(report["passed"]).to be(false)
      expect(report.dig("summary", "blocker_codes")).to include("missing_spanning_workweek_evidence")
    end

    it "fails closed with spanning_workweek_overtime_mismatch when native-only split ignored legacy Sun-Thu hours" do
      # Without spanning OT reconciliation, item paid 52h reg + 0h OT instead of 44h reg + 8h OT.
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
      expect(emp_row["actual_regular_hours"]).to eq("52.00")
      expect(emp_row["actual_overtime_hours"]).to eq("0.00")
      expect(emp_row["regular_hours_variance"]).to eq("8.00")
      expect(emp_row["overtime_hours_variance"]).to eq("-8.00")
    end

    it "passes with 0.00h variance when reconciled against authoritative Sun Dec 27..Thu Dec 31 legacy hours" do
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
      expect(report.dig("checks", "spanning_workweek", "passed")).to be(true)
      emp_row = report.dig("checks", "spanning_workweek", "employees").first
      expect(emp_row["prior_week_legacy_hours"]).to eq("36.00")
      expect(emp_row["spanning_workweek_native_regular_hours"]).to eq("4.00")
      expect(emp_row["spanning_workweek_native_overtime_hours"]).to eq("8.00")
      expect(emp_row["regular_hours_variance"]).to eq("0.00")
      expect(emp_row["overtime_hours_variance"]).to eq("0.00")
    end

    it "rejects prior-week spanning evidence containing dates on or after native_effective_on" do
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
                "days" => [ { "work_date" => "2027-01-01", "hours" => "8.00" } ]
              }
            ]
          }
        )
      end

      expect(report["passed"]).to be(false)
      expect(report.dig("summary", "blocker_codes")).to include("invalid_spanning_workweek_evidence")
    end

    it "auto-discovers authoritative DB spanning-workweek hours from a committed finalized prior legacy batch" do
      ctx = create_live_aire_company!
      live_company = ctx[:company]
      live_emp = ctx[:employee]
      source = ctx[:source]

      period = create_live_native_period!(
        ctx: ctx,
        start_date: Date.new(2027, 1, 1),
        end_date: Date.new(2027, 1, 14),
        pay_date: Date.new(2027, 1, 19),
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
      )

      TenantScope.with_company(live_company.id) do
        legacy_period = create(
          :pay_period,
          company: live_company,
          start_date: Date.new(2026, 12, 18),
          end_date: Date.new(2026, 12, 31),
          pay_date: Date.new(2027, 1, 5),
          status: "committed",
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
        legacy_import = TimeTrackingImport.create!(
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
          source_cutoff_at: Time.find_zone!(NativeTimePayFixture::GUAM).local(2027, 1, 1, 0)
        )
        %w[2026-12-28 2026-12-29 2026-12-30 2026-12-31].each_with_index do |date_str, idx|
          TimeTrackingEntryAllocation.create!(
            company: live_company,
            time_tracking_source: source,
            time_tracking_import: legacy_import,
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

      report = TenantScope.with_company(live_company.id) do
        described_class.call(
          company: live_company,
          pay_period: period,
          native_effective_on: native_effective_on
        )
      end

      expect(report["passed"]).to be(true)
      expect(report.dig("checks", "spanning_workweek", "evidence_source")).to eq("db_finalized_legacy_batch")
      expect(report.dig("checks", "spanning_workweek", "employees", 0, "prior_week_legacy_hours")).to eq("36.00")
    end
  end

  describe "Gate (a): boundary and native-source ownership checks" do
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
        described_class.call(
          company: company,
          pay_period: period,
          native_effective_on: Date.new(2026, 12, 13)
        )
      end

      expect(report["passed"]).to be(false)
      expect(report.dig("summary", "blocker_codes")).to include("pay_period_before_native_effective_on")
    end

    it "fails closed when a regular external TimeTrackingImport claims dates >= native_effective_on" do
      ctx = create_live_aire_company!
      live_company = ctx[:company]
      live_period = create_live_native_period!(
        ctx: ctx,
        start_date: Date.new(2026, 12, 6),
        end_date: Date.new(2026, 12, 19),
        pay_date: Date.new(2026, 12, 24),
        native_days: { Date.new(2026, 12, 7) => 8 },
        item_regular: BigDecimal("8.00"),
        item_overtime: BigDecimal("0.00")
      )

      TenantScope.with_company(live_company.id) do
        TimeTrackingImport.create!(
          pay_period: live_period,
          time_tracking_source: ctx[:source],
          status: "applied",
          start_date: Date.new(2026, 12, 6),
          end_date: Date.new(2026, 12, 19),
          fetch_start_date: Date.new(2026, 12, 6),
          fetch_end_date: Date.new(2026, 12, 19),
          source_payload_hash: Digest::SHA256.hexdigest("bad-import"),
          raw_payload: { "purpose" => "regular" }
        )
      end

      report = TenantScope.with_company(live_company.id) do
        described_class.call(company: live_company, pay_period: live_period, native_effective_on: Date.new(2026, 12, 6))
      end

      expect(report["passed"]).to be(false)
      expect(report.dig("summary", "blocker_codes")).to include("external_batch_claims_native_time")
    end

    it "allows explicitly bounded legacy carryover (< native_effective_on) with unique paying path and rejects duplicates" do
      ctx = create_live_aire_company!
      live_company = ctx[:company]
      live_emp = ctx[:employee]
      source = ctx[:source]
      live_period = create_live_native_period!(
        ctx: ctx,
        start_date: Date.new(2026, 12, 6),
        end_date: Date.new(2026, 12, 19),
        pay_date: Date.new(2026, 12, 24),
        native_days: { Date.new(2026, 12, 7) => 8 },
        item_regular: BigDecimal("10.00"),
        item_overtime: BigDecimal("0.00")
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
      expect(report_unique.dig("checks", "boundary_ownership", "passed")).to be(true)
      expect(report_unique.dig("checks", "boundary_ownership", "allowed_legacy_carryover_allocation_count")).to eq(1)

      # Now add a duplicate allocation for the exact same legacy entry on another non-voided period.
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

  describe "Gate (c): gross, deductions, net pay, and legacy adjustments money reconciliation" do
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

    it "fails closed on a $0.01 unexplained net pay discrepancy" do
      item = period.payroll_items.find_by!(employee_id: ana.id)
      TenantScope.with_company(company.id) do
        item.update_columns(net_pay: item.net_pay.to_d - BigDecimal("0.01"))
      end

      report = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period.reload, native_effective_on: Date.new(2026, 12, 6))
      end

      expect(report["passed"]).to be(false)
      expect(report.dig("summary", "blocker_codes")).to include("net_pay_reconciliation_mismatch")
      expect(report.dig("checks", "money_reconciliation", "totals", "unexplained_net_diff")).to eq("0.01")
    end

    it "fails closed on a $0.01 unexplained gross pay discrepancy" do
      item = period.payroll_items.find_by!(employee_id: ana.id)
      TenantScope.with_company(company.id) do
        item.update_columns(gross_pay: item.gross_pay.to_d + BigDecimal("0.01"))
      end

      report = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period.reload, native_effective_on: Date.new(2026, 12, 6))
      end

      expect(report["passed"]).to be(false)
      expect(report.dig("summary", "blocker_codes")).to include("gross_pay_reconciliation_mismatch")
      expect(report.dig("checks", "money_reconciliation", "totals", "unexplained_gross_diff")).to eq("0.01")
    end

    it "reconciles carried legacy adjustments down to $0.00 and blocks boundary violations or mismatches" do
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

      mismatch = TenantScope.with_company(company.id) do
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
              "amount" => "46.00"
            }
          ]
        )
      end

      expect(mismatch["passed"]).to be(false)
      expect(mismatch.dig("summary", "blocker_codes")).to include("legacy_adjustment_money_mismatch")
    end
  end

  describe "Gate (d): approval freshness, stale-commit hold, and approved single-payer late-correction route" do
    let(:ana) { create_worker!(first_name: "Ana", last_name: "Freshness", pay_rate: 20, delivery_method: "direct_deposit") }

    it "fails closed with stale_approval_after_correction when upstream shift changes after approval without disposition" do
      period = build_committed_native_period!(
        workers_shifts: { ana => { Date.new(2026, 12, 7) => 8 } },
        start_date: Date.new(2026, 12, 6),
        end_date: Date.new(2026, 12, 19),
        pay_date: Date.new(2026, 12, 24),
        commit: false
      )

      # A new upstream shift lands after approval.
      native_pay_shift!(company: company, employee: ana, activation: setup[:activation], work_date: Date.new(2026, 12, 10), hours: 4)

      report = TenantScope.with_company(company.id) do
        described_class.call(
          company: company,
          pay_period: period.reload,
          native_effective_on: Date.new(2026, 12, 6),
          stage: "pre_commit"
        )
      end

      expect(report["passed"]).to be(false)
      expect(report.dig("summary", "blocker_codes")).to include("stale_approval_after_correction")
      expect(report.dig("checks", "approval_freshness", "source_fresh")).to be(false)
    end

    it "passes when post-approval upstream change follows an approved timely single-payer PayrollLateCorrectionDisposition" do
      period = build_committed_native_period!(
        workers_shifts: { ana => { Date.new(2026, 12, 7) => 8 } },
        start_date: Date.new(2026, 12, 6),
        end_date: Date.new(2026, 12, 19),
        pay_date: Date.new(2026, 12, 24),
        commit: true
      )
      confirm_direct_deposit!(period.payroll_items.find_by!(employee_id: ana.id), settled_on: Date.new(2026, 12, 24))

      # Late shift recorded after commit.
      native_pay_shift!(company: company, employee: ana, activation: setup[:activation], work_date: Date.new(2026, 12, 10), hours: 4)

      # Without disposition -> blocked.
      blocked = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period.reload, native_effective_on: Date.new(2026, 12, 6))
      end
      expect(blocked["passed"]).to be(false)
      expect(blocked.dig("summary", "blocker_codes")).to include("stale_approval_after_correction")

      # Record approved, timely, single-payer PayrollLateCorrectionDisposition for next regular payroll.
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
      expect(recovered.dig("checks", "approval_freshness", "covered_by_late_correction_disposition")).to be(true)
      expect(recovered.dig("checks", "approval_freshness", "disposition_ids").size).to eq(1)

      # If time advances past deliver_by without target period being committed -> overdue blocker!
      overdue_report = TenantScope.with_company(company.id) do
        described_class.call(
          company: company,
          pay_period: period.reload,
          native_effective_on: Date.new(2026, 12, 6),
          as_of: Date.new(2027, 1, 10)
        )
      end

      expect(overdue_report["passed"]).to be(false)
      expect(overdue_report.dig("summary", "blocker_codes")).to include("late_correction_disposition_overdue")
    end
  end

  describe "Gate (e): dated method-appropriate delivery/settlement evidence & void/replacement chains" do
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

    it "fails closed when delivery/settlement evidence is missing" do
      report = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period, native_effective_on: Date.new(2026, 12, 6))
      end

      expect(report["passed"]).to be(false)
      expect(report["on_time_delivery_verified"]).to be(false)
      expect(report.dig("summary", "blocker_codes")).to include("missing_delivery_evidence")
      expect(report.dig("checks", "delivery_evidence", "missing_or_unverified_count")).to eq(2)
    end

    it "accounts for paper check void/replacement chains and passes when replacement check is delivered on time" do
      ana_item = period.payroll_items.find_by!(employee_id: ana.id)
      ben_item = period.payroll_items.find_by!(employee_id: ben.id)

      # First check 5001 is printed and voided; replacement check 5002 is issued & delivered on pay_date.
      TenantScope.with_company(company.id) do
        ana_item.update_columns(
          check_number: "5001",
          check_date: Date.new(2026, 12, 24),
          check_printed_at: Time.current,
          check_print_count: 1
        )
        ana_item.check_events.create!(user: admin, event_type: "printed", check_number: "5001", effective_on: Date.new(2026, 12, 24))
        ana_item.check_events.create!(
          user: admin,
          event_type: "voided",
          check_number: "5001",
          effective_on: Date.new(2026, 12, 24),
          reason: "Damaged check stock during printing"
        )
        ana_item.update_columns(
          check_number: "5002",
          replaced_check_number: "5001",
          voided: false
        )
        ana_item.check_events.create!(user: admin, event_type: "replaced", check_number: "5002", effective_on: Date.new(2026, 12, 24))
        ana_item.check_events.create!(
          user: admin,
          event_type: "delivered",
          check_number: "5002",
          effective_on: Date.new(2026, 12, 24),
          evidence_type: "hand_delivery"
        )
      end
      confirm_direct_deposit!(ben_item, settled_on: Date.new(2026, 12, 24))

      report = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period.reload, native_effective_on: Date.new(2026, 12, 6))
      end

      expect(report["passed"]).to be(true)
      expect(report["on_time_delivery_verified"]).to be(true)
      ana_delivery = report.dig("checks", "delivery_evidence", "items").find { |r| r["employee_id"] == ana.id }
      expect(ana_delivery["status"]).to eq("on_time")
      expect(ana_delivery.dig("replacement_chain", "void_event_count")).to eq(1)
      expect(ana_delivery.dig("replacement_chain", "replacement_event_count")).to eq(1)
      expect(ana_delivery.dig("replacement_chain", "has_replaced_check")).to be(true)
    end

    it "fails closed with voided_check_without_replacement when paper check stays voided" do
      ana_item = period.payroll_items.find_by!(employee_id: ana.id)
      ben_item = period.payroll_items.find_by!(employee_id: ben.id)

      TenantScope.with_company(company.id) do
        ana_item.update_columns(check_number: "6001", voided: true, voided_at: Time.current)
        ana_item.check_events.create!(user: admin, event_type: "voided", check_number: "6001", effective_on: Date.new(2026, 12, 24))
      end
      confirm_direct_deposit!(ben_item, settled_on: Date.new(2026, 12, 24))

      report = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period.reload, native_effective_on: Date.new(2026, 12, 6))
      end

      expect(report["passed"]).to be(false)
      expect(report["on_time_delivery_verified"]).to be(false)
      expect(report.dig("summary", "blocker_codes")).to include("voided_check_without_replacement")
    end

    it "fails closed on late delivery without remediation and passes delivery gate when remediation is recorded" do
      travel_to Time.find_zone!(NativeTimePayFixture::GUAM).local(2026, 12, 26, 12, 0)
      ana_item = period.payroll_items.find_by!(employee_id: ana.id)
      ben_item = period.payroll_items.find_by!(employee_id: ben.id)

      deliver_paper_check!(ana_item, check_number: "7001", delivered_on: Date.new(2026, 12, 26)) # 2 days late
      confirm_direct_deposit!(ben_item, settled_on: Date.new(2026, 12, 24))

      unremediated = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period.reload, native_effective_on: Date.new(2026, 12, 6))
      end

      expect(unremediated["passed"]).to be(false)
      expect(unremediated["on_time_delivery_verified"]).to be(false)
      expect(unremediated.dig("summary", "blocker_codes")).to include("late_delivery_without_remediation")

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
                "remediation_code" => "holiday_courier_delay_remediated",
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

  describe "optional Phase 3 TimekeepingPeriodOwnershipFence seam" do
    let(:ana) { create_worker!(first_name: "Ana", last_name: "Fence", pay_rate: 20, delivery_method: "direct_deposit") }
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

    it "detects a conflicting TimekeepingPeriodOwnershipFence when the Phase 3 constant is defined" do
      fake_row = Struct.new(:id, :pay_period_id, :source_owner, :native_effective_on).new(
        77, period.id, "aire_external", Date.new(2026, 12, 20)
      )
      fake_relation = double("Relation")
      allow(fake_relation).to receive(:order).with(:id).and_return([ fake_row ])
      fake_fence_class = class_double("TimekeepingPeriodOwnershipFence")
      allow(fake_fence_class).to receive(:table_exists?).and_return(true)
      allow(fake_fence_class).to receive(:column_names).and_return(%w[id company_id pay_period_id source_owner native_effective_on])
      allow(fake_fence_class).to receive(:where).with(company_id: company.id).and_return(fake_relation)

      stub_const("TimekeepingPeriodOwnershipFence", fake_fence_class)

      report = TenantScope.with_company(company.id) do
        described_class.call(company: company, pay_period: period, native_effective_on: Date.new(2026, 12, 6))
      end

      expect(report["passed"]).to be(false)
      expect(report.dig("checks", "period_ownership_fence")).to include("available" => true, "checked" => true, "status" => "conflict")
      expect(report.dig("summary", "blocker_codes")).to include("period_ownership_fence_conflict")
    end
  end

  describe "rake task timekeeping_cutover:verify_first_native_close" do
    require "rake"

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

    def invoke_verify_task(env_overrides)
      prior = env_overrides.keys.index_with { |k| ENV[k] }
      env_overrides.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v.to_s }
      stdout_io = StringIO.new
      stderr_io = StringIO.new
      orig_stdout = $stdout
      orig_stderr = $stderr
      $stdout = stdout_io
      $stderr = stderr_io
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
        prior.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
      end
      { stdout: stdout_io.string, stderr: stderr_io.string, exit_status: exited }
    end

    it "prints DB target to stderr, emits zero-PII JSON to stdout, and exits non-zero on failure and 0 on pass" do
      env_vars = {
        "COMPANY_ID" => company.id.to_s,
        "PAY_PERIOD_ID" => period.id.to_s,
        "NATIVE_EFFECTIVE_ON" => "2026-12-06"
      }

      # Missing delivery evidence -> exits non-zero, still prints DB target and valid zero-PII JSON.
      failed_run = invoke_verify_task(env_vars)
      expect(failed_run[:exit_status]).to eq(1)
      expect(failed_run[:stderr]).to include("db_target=")
      parsed_fail = JSON.parse(failed_run[:stdout])
      expect(parsed_fail["passed"]).to be(false)
      expect(parsed_fail.dig("summary", "blocker_codes")).to include("missing_delivery_evidence")
      expect(failed_run[:stdout]).not_to include(ana.last_name)
      expect(failed_run[:stderr]).not_to include(ana.last_name)

      # After recording on-time ACH settlement -> exits cleanly (no SystemExit) with passed: true.
      confirm_direct_deposit!(period.payroll_items.find_by!(employee_id: ana.id), settled_on: Date.new(2026, 12, 24))
      passed_run = invoke_verify_task(env_vars)
      expect(passed_run[:exit_status]).to be(false)
      expect(passed_run[:stderr]).to include("db_target=")
      parsed_pass = JSON.parse(passed_run[:stdout])
      expect(parsed_pass["passed"]).to be(true)
      expect(parsed_pass["on_time_delivery_verified"]).to be(true)
      expect(parsed_pass["report_sha256"]).to match(/\A[0-9a-f]{64}\z/)
      expect(passed_run[:stdout]).not_to include(company.name)
    end
  end
end
