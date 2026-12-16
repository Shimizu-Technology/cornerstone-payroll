# frozen_string_literal: true

require "rails_helper"

# Two gaps the real-data AIRE Lane E/F and p3.20 parity rehearsal hit on
# November 16-30, 2026 (synthetic names, rates and IDs; the shapes are masked
# from the real data):
# - 1099 contractors paid by the hour from their wage rates, e.g. Flight
#   Hours $30/hr and Admin Duties $10/hr on one day, straight time only and
#   no withholding, were refused as `unsupported_pay_basis`.
# - A shift a manager denied (an accidental 0.02-0.03h punch, or a
#   wrong-category entry) held its whole day as `held_unapproved`, so the
#   workweek was `incomplete_workweek_context` and no approved shift was paid.
RSpec.describe Timekeeping::NativePayApply do
  include NativeTimePayFixture
  include NativeMultiRateFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { native_pay_company!(organization: organization) }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin") }
  let(:setup) { native_pay_setup!(company, admin) }
  let(:site) do
    TenantScope.with_company(company.id) do
      TimekeepingSite.create!(company: company, name: "Main Hangar", timezone: guam, status: "active", created_by_user: admin)
    end
  end
  let(:categories) do
    TenantScope.with_company(company.id) do
      [ "Flight Hours", "Ground Instruction", "Admin Duties" ].index_with do |name|
        TimekeepingWorkCategory.create!(company: company, name: name, status: "active", created_by_user: admin)
      end
    end
  end

  before do
    ensure_verified_test_tax_years(2026)
    travel_to Time.find_zone!(guam).local(2026, 12, 10, 9)
  end

  # An hourly 1099 contractor (label => dollars, first is primary) on a
  # confirmed contractor work profile, assigned the site and every category.
  def contractor!(first_name, rates, profile_status: "confirmed", pay_type: "hourly")
    employee = TenantScope.as_system(reason: "Native pay contractor fixture") do
      create(:employee, :contractor, company: company, department: nil, first_name: first_name, last_name: "Pilot",
        contractor_pay_type: pay_type, pay_rate: rates.values.first, payment_delivery_method: "paper_check",
        readiness_gate_enforced: false)
    end
    TenantScope.with_company(company.id) do
      confirmed = profile_status == "confirmed"
      EmployeeWorkProfile.create!(company: company, employee: employee, effective_on: Date.new(2026, 1, 1),
        pay_basis: "contractor", overtime_status: "nonexempt", timekeeping_mode: "manual", source: "operator_confirmed",
        confirmation_status: profile_status, confirmed_by: (admin if confirmed), confirmed_at: (Time.current if confirmed))
      subject = TimekeepingClockSubject.create!(company: company, employee: employee)
      assignment = TimekeepingWorkerAssignment.create!(company: company, clock_subject: subject, employee: employee,
        review_group: setup[:group], version: 1, assigned_at: Time.find_zone!(guam).local(2026, 11, 1),
        assigned_by_user: admin, status: "active")
      employee.employee_wage_rates.destroy_all
      rates.each_with_index do |(label, rate), index|
        EmployeeWageRate.create!(employee: employee, company_id: company.id, label: label, rate: rate, is_primary: index.zero?)
      end
      TimekeepingWorkerAssignmentSite.create!(company: company, worker_assignment: assignment, site: site, is_primary: true)
      categories.each_value do |category|
        TimekeepingWorkerAssignmentCategory.create!(company: company, worker_assignment: assignment, work_category: category)
      end
    end
    employee.reload
  end

  # One completed shift per [date, category (or nil), hours, review status]
  # line, back to back from 6:00 AM with ten minutes between them. Every shift
  # is recorded before any is decided, so each decision covers its workweek.
  # A nil status leaves the shift unreviewed.
  def reviewed_shifts!(employee, lines)
    clock = Hash.new { |hash, date| hash[date] = Time.find_zone!(guam).local(date.year, date.month, date.day, 6).utc }
    shifts = TenantScope.with_company(company.id) do
      subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee.id)
      lines.map do |date, category, hours, _status|
        seconds = (hours.to_r * 3600).round
        in_at = clock[date]
        clock[date] = in_at + seconds + 600
        shift = TimekeepingShift.create!(company: company, clock_subject: subject, module_switch: setup[:activation],
          status: "completed", entry_source: "manual_recovery", timezone: guam, clocked_in_at: in_at,
          clocked_out_at: in_at + seconds, clock_in_work_date: date, clock_out_work_date: date,
          workweek_started_on: date - date.wday.days, paid_break_seconds: 0, unpaid_break_seconds: 0, worked_seconds: seconds)
        if category
          punch = TimekeepingPunch.create!(company: company, clock_subject: subject, employee: employee, shift: shift,
            module_switch: setup[:activation], actor_user: admin, punch_type: "clock_in", capture_channel: "manual_recovery",
            occurred_at: in_at, work_date: date, workweek_started_on: date - date.wday.days, timezone: guam,
            client_action_key: "pr-a-#{shift.id}-in", metadata: { "recovery_source" => "outage" })
          selection = Timekeeping::Assignments.validate_selection!(company: company, clock_subject: subject, site_id: site.id,
            work_category_id: categories.fetch(category).id)
          Timekeeping::Assignments.record_recovered_choice!(selection: selection, shift: shift, punch: punch,
            activation: setup[:activation])
        end
        shift
      end
    end
    shifts.zip(lines).each do |shift, (_date, _category, _hours, status)|
      decide!(shift, status || "approved") unless status == :unreviewed
    end
    shifts
  end

  def decide!(shift, status)
    TenantScope.with_company(company.id) do
      snapshot = Timekeeping::ShiftReview.new.material_snapshot_for_shift(company: company, shift: shift, now: Time.current)
      prior = TimekeepingShiftReviewDecision.where(shift_id: shift.id).order(:decision_number).last
      number = prior&.decision_number.to_i + 1
      TimekeepingShiftReviewDecision.create!(company: company, clock_subject: shift.clock_subject, supersedes_decision: prior,
        employee_id: shift.clock_subject.employee_id, shift: shift, module_switch: setup[:activation],
        review_group: setup[:group], actor_user: admin, decision_number: number, target_source_revision: 0,
        review_status: status, overtime_authorization_status: "not_applicable",
        compensable_worked_seconds: shift.worked_seconds, reason: "Reviewed for Payroll time (#{status})",
        action_key: "pr-a-#{shift.id}-#{SecureRandom.hex(4)}",
        request_fingerprint: Digest::SHA256.hexdigest("pr-a-#{shift.id}-#{number}"), decided_at: Time.current,
        metadata: { "material_evidence_fingerprint" => snapshot[:material_evidence_fingerprint] })
    end
  end

  def project!(employee, start_date: nov_start, end_date: nov_end)
    TenantScope.with_company(company.id) do
      subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee.id)
      Timekeeping::NativeDayProjection.new.project_subject_days!(company: company, actor: admin,
        clock_subject_id: subject.id, start_date: start_date, end_date: end_date, persist: true)
    end
  end

  def current_record(employee, date)
    TenantScope.with_company(company.id) do
      DailyTimeRecord.current.find_by(company_id: company.id, employee_id: employee.id, work_date: date,
        ledger_key: DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY)
    end
  end

  def nov_period
    @nov_period ||= begin
      authorize_native_pay!(company, admin, starts_on: nov_start)
      native_pay_period!(company, start_date: nov_start, end_date: nov_end, pay_date: Date.new(2026, 12, 4))
    end
  end

  def apply_error(period)
    apply_native_time!(period, admin)
    raise "expected Payroll time to be refused"
  rescue described_class::Error => e
    e
  end

  def blocker_codes(error, employee)
    Array(error.details["blockers"]).select { |row| row["employee_id"] == employee.id }.map { |row| row["code"] }
  end

  # The legacy/intake path: the AIRE import's rate buckets on a contractor
  # paycheck, priced by the same calculator. Label => regular hours.
  def legacy_contractor_reference!(period, twin, buckets)
    TenantScope.with_company(company.id) do
      rates = twin.wage_rates_on(period.end_date).index_by(&:label)
      item = period.payroll_items.create!(company_id: company.id, employee: twin, employment_type: "contractor",
        pay_rate: rates.values.find(&:is_primary).rate)
      item.wage_rate_hours = buckets.map do |label, regular|
        rate = rates.fetch(label)
        { "employee_wage_rate_id" => rate.id, "label" => label, "rate" => rate.rate, "is_primary" => rate.is_primary,
          "active" => true, "regular_hours" => regular.to_d, "overtime_hours" => 0, "holiday_hours" => 0, "pto_hours" => 0 }
      end
      item.hours_worked = buckets.values.sum(&:to_d)
      item.overtime_hours = 0
      item.save!
      item
    end
  end

  def taxes(item)
    item.reload.slice(:withholding_tax, :social_security_tax, :medicare_tax, :additional_withholding,
      :employer_social_security_tax, :employer_medicare_tax, :additional_medicare_tax, :fit_taxable_wages,
      :social_security_taxable_wages, :medicare_taxable_wages).transform_values(&:to_d)
  end

  def earnings(item)
    item.payroll_item_earnings.reload.order(:category, :label).map do |earning|
      [ earning.category, earning.label, earning.hours&.to_d, earning.rate&.to_d, earning.amount.to_d ]
    end
  end

  describe "hourly 1099 contractors" do
    # Masked shapes: one Guam workday mixing $30/hr Flight Hours and $10/hr
    # Admin Duties beside a 0.03h denied punch, and a 42.5-hour workweek
    # that stays straight time.
    let(:lines) do
      [
        [ d("11-17"), "Flight Hours", "2.5" ], [ d("11-17"), "Admin Duties", "1.5" ],
        [ d("11-17"), "Admin Duties", "0.03", "denied" ], [ d("11-17"), "Flight Hours", "0.5" ],
        [ d("11-23"), "Flight Hours", "8.5" ], [ d("11-24"), "Flight Hours", "8.5" ], [ d("11-25"), "Flight Hours", "8.5" ],
        [ d("11-26"), "Flight Hours", "8.5" ], [ d("11-27"), "Flight Hours", "8.5" ]
      ]
    end
    let(:rates) { { "Flight Hours" => 30, "Admin Duties" => 10 } }

    it "pays a same-day $30/$10 contractor at straight time with no taxes, matching the legacy path and 1099-NEC" do
      kai = contractor!("Kai", rates)
      twin = contractor!("KaiTwin", rates)
      reviewed_shifts!(kai, lines)
      period = nov_period
      legacy = legacy_contractor_reference!(period, twin, { "Flight Hours" => "45.5", "Admin Duties" => "1.5" })

      row = preview_row(period, kai)
      expect(row.dig("review_disposition", "all_days_approved")).to be(true)
      expect(row.dig("review_disposition", "held_day_count")).to eq(0)
      expect(row["workweeks"].map { |ww| ww["incomplete_reason"] }.uniq).to eq([ nil ])
      # 42.5h in one workweek: a contractor's hours are all straight time.
      expect(row["compensable_hours"]).to include("regular_hours" => 47.0, "overtime_hours" => 0.0, "total_hours" => 47.0)
      pay = row["pay_preview"]
      expect(pay).to include("supported" => true, "rate_profile_status" => "verified_contractor_straight_time",
        "calculation_method" => "contractor_straight_time", "rate_source" => "work_category",
        "estimated_overtime_premium_pay" => 0.0, "estimated_overtime_pay" => 0.0, "estimated_gross_pay" => 1380.0)
      hours_by_label = pay["rate_segments"].group_by { |segment| segment["label"] }
        .transform_values { |segments| segments.sum { |segment| segment["period_worked_hours"] } }
      expect(hours_by_label).to eq("Flight Hours" => 45.5, "Admin Duties" => 1.5)
      # The denied punch adds no time and no category share to Nov 17.
      nov17 = row["days"].find { |day| day["work_date"] == "2026-11-17" }
      expect(nov17).to include("status" => "approved_projected", "worked_seconds" => (4.5 * 3600).to_i)
      expect(nov17["contributing_shifts"].map { |shift| shift["review_status"] }).to eq(%w[approved approved approved])

      result = apply_native_time!(period, admin)
      expect(result.application.lines.find { |line| line["employee_id"] == kai.id }["outcome"]).to eq("applied")
      calculate_native_period!(period, admin)

      TenantScope.with_company(company.id) do
        item = period.payroll_items.find_by!(employee_id: kai.id)
        expect(item).to have_attributes(employment_type: "contractor", hours_source_key: "payroll_time")
        expect(item.wage_rate_hours.to_h { |entry| [ entry["label"], [ entry["regular_hours"].to_d, entry["overtime_hours"].to_d ] ] })
          .to eq("Flight Hours" => [ 45.5.to_d, 0.to_d ], "Admin Duties" => [ 1.5.to_d, 0.to_d ])
        expect(item.hours_worked.to_d).to eq(47)
        expect(item.overtime_hours.to_d).to eq(0)
        expect(item.gross_pay.to_d).to eq(1380)
        expect(item.net_pay.to_d).to eq(1380)
        expect(item.tax_rule_snapshot["engine"]).to eq("contractor_no_withholding")
        expect(taxes(item).values.uniq).to eq([ 0.to_d ])
        expect(item.payroll_item_earnings.pluck(:category).uniq).to eq([ "regular" ])

        # $0.00 parity with the legacy contractor import's paycheck.
        expect(taxes(item)).to eq(taxes(legacy))
        expect(earnings(item)).to eq(earnings(legacy))
        expect(item.slice(:hours_worked, :overtime_hours, :gross_pay, :net_pay, :total_deductions).transform_values(&:to_d))
          .to eq(legacy.reload.slice(:hours_worked, :overtime_hours, :gross_pay, :net_pay, :total_deductions).transform_values(&:to_d))

        native_lifecycle(period.reload, admin).approve!
        native_lifecycle(period.reload, admin).commit!
        expect(period.reload).to be_committed

        InformationReturnThreshold.find_or_initialize_by(form_type: "1099_nec", tax_year: 2026).tap do |rule|
          rule.update!(threshold_amount: 600, source_url: "https://www.irs.gov/instructions/i1099mec",
            effective_on: Date.new(2026, 1, 1))
        end
        report = Form1099NecAggregator.new(company, 2026).generate
        kai_row = report[:all_contractors].find { |contractor| contractor[:employee_id] == kai.id }
        expect(kai_row).to include(total_compensation: 1380.0)
        expect(kai_row[:federal_withheld].to_d).to eq(0)
        expect(report[:reportable_contractors].map { |contractor| contractor[:employee_id] }).to include(kai.id)
        expect(report[:totals][:total_compensation]).to eq(2760.0)
      end
    end

    it "pays a single-rate contractor at its one rate, straight time" do
      noa = contractor!("Noa", { "Flight Hours" => 30 })
      reviewed_shifts!(noa, (23..27).map { |day| [ d("11-#{day}"), nil, "9" ] })
      period = nov_period

      pay = preview_row(period, noa)["pay_preview"]
      expect(pay).to include("supported" => true, "calculation_method" => "single_rate", "pay_rate" => 30.0,
        "estimated_gross_pay" => 1350.0, "estimated_overtime_pay" => 0.0)

      apply_native_time!(period, admin)
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) do
        item = period.payroll_items.find_by!(employee_id: noa.id)
        expect(item).to have_attributes(employment_type: "contractor")
        expect(item.wage_rate_hours).to eq([])
        expect(item.hours_worked.to_d).to eq(45)
        expect(item.overtime_hours.to_d).to eq(0)
        expect(item.gross_pay.to_d).to eq(1350)
        expect(taxes(item).values.uniq).to eq([ 0.to_d ])
      end
    end

    it "fails closed for an unconfirmed contractor profile, a missing or unmapped category, and a flat-fee contractor" do
      unconfirmed = contractor!("Lani", rates, profile_status: "needs_confirmation")
      reviewed_shifts!(unconfirmed, [ [ d("11-17"), "Flight Hours", "2" ] ])
      uncategorized = contractor!("Malia", rates)
      reviewed_shifts!(uncategorized, [ [ d("11-18"), nil, "2" ] ])
      unmapped = contractor!("Pua", rates)
      reviewed_shifts!(unmapped, [ [ d("11-19"), "Ground Instruction", "2" ] ])
      flat_fee = contractor!("Ike", { "Flight Hours" => 30 }, pay_type: "flat_fee")
      reviewed_shifts!(flat_fee, [ [ d("11-20"), nil, "2" ] ])
      period = nov_period

      rows = project_native_time!(company, admin, period).fetch("employees").index_by { |row| row["employee_id"] }
      expect(rows.fetch(unconfirmed.id).dig("pay_preview", "rate_profile_status")).to eq("unconfirmed_work_profile")
      [ uncategorized, unmapped ].each do |employee|
        expect(rows.fetch(employee.id).dig("pay_preview", "supported")).to be(false)
      end
      expect(rows.fetch(flat_fee.id).dig("pay_preview", "rate_profile_status")).to eq("unsupported_pay_basis")

      error = apply_error(period)
      expect(error.code).to eq("apply_blocked")
      [ unconfirmed, uncategorized, unmapped, flat_fee ].each do |employee|
        expect(blocker_codes(error, employee)).to be_present
      end
      TenantScope.with_company(company.id) { expect(period.payroll_items.count).to eq(0) }
    end
  end

  describe "denied shifts" do
    let(:ana) { native_pay_employee!(company, admin, setup[:group], first_name: "Ana", pay_rate: 20, assigned_at: Time.find_zone!(guam).local(2026, 11, 1)) }

    it "pays the approved shifts beside a 0.02h denied punch, with the denied seconds left out of the day" do
      reviewed_shifts!(ana, [
        [ d("11-30"), nil, "1.6" ], [ d("11-30"), nil, "0.02", "denied" ], [ d("11-30"), nil, "1.7" ],
        [ d("11-30"), nil, "1.5" ], [ d("11-17"), nil, "0.02", "denied" ], [ d("11-18"), nil, "4" ]
      ])

      result = project!(ana)
      expect(result.held_days).to eq({})
      nov30 = result.projected_days.fetch(d("11-30"))
      expect(nov30[:reported_seconds]).to eq((4.8 * 3600).round)
      expect(nov30[:projection_evidence]["contributing_shifts"].map { |trace| trace["review_status"] }).to eq(%w[approved approved approved])
      # A day with only a denied punch and nothing projected before stays empty.
      expect(result.projected_days).not_to have_key(d("11-17"))
      expect(current_record(ana, d("11-17"))).to be_nil

      period = nov_period
      row = preview_row(period, ana)
      expect(row.dig("review_disposition", "held_day_count")).to eq(0)
      expect(row["workweeks"].map { |ww| ww["incomplete_reason"] }.uniq).to eq([ nil ])
      expect(row["compensable_hours"]).to include("total_hours" => 8.8, "overtime_hours" => 0.0)

      apply_native_time!(period, admin)
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) do
        item = period.payroll_items.find_by!(employee_id: ana.id)
        expect(item.hours_worked.to_d).to eq(8.8.to_d)
        expect(item.gross_pay.to_d).to eq(176)
        expect(item.payroll_time_allocations.native_clock.pluck(:work_date)).to contain_exactly(d("11-18"), d("11-30"))
        native_lifecycle(period.reload, admin).approve!
        expect(period.reload).to be_approved
      end
    end

    it "keeps a denied wrong-category shift out of a same-day mixed-category day's rate shares" do
      kai, = aire_worker!("Kai", { "Flight Hours" => 30, "Ground Instruction" => 30, "Admin Duties" => 10 }, weighted: true)
      reviewed_shifts!(kai, [
        [ d("11-23"), "Flight Hours", "1.0" ], [ d("11-23"), "Admin Duties", "5.25", "denied" ],
        [ d("11-23"), "Ground Instruction", "1.0" ]
      ])
      period = nov_period

      pay = preview_row(period, kai)["pay_preview"]
      expect(pay["supported"]).to be(true)
      expect(pay["rate_segments"].to_h { |segment| [ segment["label"], segment["period_worked_hours"] ] })
        .to eq("Flight Hours" => 1.0, "Ground Instruction" => 1.0)
      expect(pay["estimated_gross_pay"]).to eq(60.0)

      apply_native_time!(period, admin)
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) do
        item = period.payroll_items.find_by!(employee_id: kai.id)
        expect(item.wage_rate_hours.map { |entry| entry["label"] }).to contain_exactly("Flight Hours", "Ground Instruction")
        expect(item.gross_pay.to_d).to eq(60)
      end
    end

    it "clears a projected day with a 0h revision once its only shift is denied" do
      shift, = reviewed_shifts!(ana, [ [ d("11-17"), nil, "3" ] ])
      first = project!(ana).projected_days.fetch(d("11-17"))[:record]
      expect(first.actual_worked_hours.to_d).to eq(3)

      decide!(shift, "denied")
      result = project!(ana)
      expect(result.held_days).to eq({})
      cleared = result.projected_days.fetch(d("11-17"))[:record]
      expect(cleared).to have_attributes(revision: first.revision + 1, supersedes_id: first.id)
      expect(cleared.actual_worked_hours.to_d).to eq(0)
      expect(cleared.projection_evidence).to include("contributing_shifts" => [], "cleared_shift_ids" => [ shift.id ])
      expect(first.reload.superseded_at).to be_present

      replay = project!(ana).projected_days.fetch(d("11-17"))
      expect(replay).to include(replayed: true, changed: false)
      expect(replay[:record].id).to eq(cleared.id)
    end

    it "lets the run apply when a worker's only period time is a denied punch" do
      reviewed_shifts!(ana, [ [ d("11-18"), nil, "4" ] ])
      ben = native_pay_employee!(company, admin, setup[:group], first_name: "Ben", pay_rate: 20,
        assigned_at: Time.find_zone!(guam).local(2026, 11, 1))
      reviewed_shifts!(ben, [ [ d("11-17"), nil, "0.02", "denied" ] ])
      period = nov_period

      expect(project_native_time!(company, admin, period).fetch("employees").map { |row| row["employee_id"] }).to eq([ ana.id ])
      result = apply_native_time!(period, admin)
      expect(result.application.lines.map { |line| line["employee_id"] }).to eq([ ana.id ])
      TenantScope.with_company(company.id) { expect(period.payroll_items.find_by(employee_id: ben.id)).to be_nil }
    end

    it "still holds a day for stale, unreviewed, needs-correction and open shifts" do
      stale_denied, = reviewed_shifts!(ana, [ [ d("11-17"), nil, "0.03", "denied" ], [ d("11-17"), nil, "2" ] ])
      # The denied punch is edited after the denial, so the denial no longer
      # covers the shift's current evidence.
      TenantScope.with_company(company.id) do
        review = Timekeeping::ShiftReview.new
        revision = review.shift_detail_payload(company: company, actor: admin, shift_id: stale_denied.id)
          .dig("shift", "source_revision")
        review.correct_shift!(company: company, actor: admin, shift_id: stale_denied.id, action_key: "pr-a-stale-denied",
          corrected_clocked_in_at: stale_denied.clocked_in_at.iso8601, corrected_clocked_out_at: (stale_denied.clocked_out_at + 60).iso8601,
          reason: "Punch out was a minute later", expected_correction_revision: revision["correction_revision"],
          expected_decision_number: revision["decision_number"], expected_revision_token: revision["revision_token"])
      end
      reviewed_shifts!(ana, [ [ d("11-19"), nil, "2", :unreviewed ] ])
      reviewed_shifts!(ana, [ [ d("11-24"), nil, "2", "needs_correction" ], [ d("11-24"), nil, "2" ] ])
      TenantScope.with_company(company.id) do
        subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: ana.id)
        in_at = Time.find_zone!(guam).local(2026, 11, 30, 8).utc
        TimekeepingShift.create!(company: company, clock_subject: subject, module_switch: setup[:activation],
          status: "working", entry_source: "phone", timezone: guam, clocked_in_at: in_at, clock_in_work_date: d("11-30"),
          workweek_started_on: d("11-29"))
      end

      snapshot = TenantScope.with_company(company.id) do
        Timekeeping::ShiftReview.new.effective_review_snapshot_for_shift(company: company, shift: stale_denied, now: Time.current)
      end
      expect(snapshot[:decision_current]).to be(false)

      held = project!(ana).held_days
      expect(held.fetch(d("11-17"))).to include(status: "held_stale_review", hold_reasons: include("stale_review_evidence"))
      expect(held.fetch(d("11-19"))[:hold_reasons]).to eq([ "unreviewed" ])
      expect(held.fetch(d("11-24"))[:hold_reasons]).to eq([ "needs_correction" ])
      expect(held.fetch(d("11-30"))[:hold_reasons]).to include("open_shift")

      row = preview_row(nov_period, ana)
      expect(row["workweeks"].map { |ww| ww["allocation_complete"] }.uniq).to eq([ false ])
      expect(row.dig("pay_preview", "supported")).to be(false)
    end
  end
end
