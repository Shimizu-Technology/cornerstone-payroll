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
# - Rehearsal Run #2: an unreviewed or open shift on Dec 1-5, in the next
#   pay period but the same Sun Nov 29 - Sat Dec 5 workweek, held the Nov
#   16-30 run as `incomplete_workweek` for a multi-rate contractor and two
#   hourly workers whose Nov 29-30 pay those days can't change.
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
  def contractor!(first_name, rates, profile_status: "confirmed", pay_type: "hourly", group: setup[:group])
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
        review_group: group, version: 1, assigned_at: Time.find_zone!(guam).local(2026, 11, 1),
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

  # One completed shift per [date, category (or nil), hours, review status,
  # Guam start hour] line, back to back from 6:00 AM with ten minutes between
  # them unless a start hour is given. Every shift is recorded before any is
  # decided, so each decision covers its workweek. A status of :unreviewed
  # leaves the shift undecided; nil approves it.
  def reviewed_shifts!(employee, lines, group: setup[:group])
    clock = Hash.new { |hash, date| hash[date] = Time.find_zone!(guam).local(date.year, date.month, date.day, 6).utc }
    shifts = TenantScope.with_company(company.id) do
      subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee.id)
      lines.map do |date, category, hours, _status, start_hour|
        seconds = (hours.to_r * 3600).round
        in_at = start_hour ? Time.find_zone!(guam).local(date.year, date.month, date.day, start_hour).utc : clock[date]
        clock[date] = in_at + seconds + 600 unless start_hour
        out_date = (in_at + seconds).in_time_zone(guam).to_date
        shift = TimekeepingShift.create!(company: company, clock_subject: subject, module_switch: setup[:activation],
          status: "completed", entry_source: "manual_recovery", timezone: guam, clocked_in_at: in_at,
          clocked_out_at: in_at + seconds, clock_in_work_date: date, clock_out_work_date: out_date,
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
      decide!(shift, status || "approved", group: group) unless status == :unreviewed
    end
    shifts
  end

  def decide!(shift, status, group: setup[:group])
    TenantScope.with_company(company.id) do
      snapshot = Timekeeping::ShiftReview.new.material_snapshot_for_shift(company: company, shift: shift, now: Time.current)
      prior = TimekeepingShiftReviewDecision.where(shift_id: shift.id).order(:decision_number).last
      number = prior&.decision_number.to_i + 1
      TimekeepingShiftReviewDecision.create!(company: company, clock_subject: shift.clock_subject, supersedes_decision: prior,
        employee_id: shift.clock_subject.employee_id, shift: shift, module_switch: setup[:activation],
        review_group: group, actor_user: admin, decision_number: number, target_source_revision: 0,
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
        # One bucket with the preview's exact cents, so the paycheck can't drift.
        expect(item.wage_rate_hours.map { |entry| entry.slice("label", "regular_hours", "regular_pay") })
          .to eq([ { "label" => "Flight Hours", "regular_hours" => 45.0, "regular_pay" => "1350.0" } ])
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

  describe "review follow-ups" do
    let(:rates) { { "Flight Hours" => 30, "Admin Duties" => 10 } }

    def change_pay_basis!(employee, effective_on, basis, pay_rate)
      # W-2 <-> 1099 in place needs the explicit classification override.
      employee.reload.allow_tax_classification_change = true
      TenantScope.with_company(company.id) do
        EmployeeCompensationChangeService.new(employee: employee, actor: admin, source: "staff",
          reason: "Pay basis changed for rehearsal", effective_on: effective_on, pay_rate: pay_rate, basis: basis).call!
      end
      employee.reload
    end

    it "agrees to the cent across preview, applied earnings and calculated gross for fractional hours" do
      kai = contractor!("Kai", rates)
      # One minute at $30 and one hour at $10: $0.50 + $10.00. Rounded hours
      # (0.02h x $30) would price $10.60.
      reviewed_shifts!(kai, [ [ d("11-17"), "Flight Hours", "1/60" ], [ d("11-17"), "Admin Duties", "1" ] ])
      period = nov_period

      expect(preview_row(period, kai).dig("pay_preview", "estimated_gross_pay")).to eq(10.5)
      result = apply_native_time!(period, admin)
      line = result.application.lines.find { |row| row["employee_id"] == kai.id }
      expect(line["wage_rate_hours"].sum { |bucket| bucket["regular_pay"].to_d + bucket["overtime_pay"].to_d }).to eq(10.5.to_d)
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) do
        item = period.payroll_items.find_by!(employee_id: kai.id)
        expect(item.gross_pay.to_d).to eq(10.5.to_d)
        expect(item.payroll_item_earnings.sum(:amount).to_d).to eq(10.5.to_d)
        expect(earnings(item)).to contain_exactly(
          [ "regular", "Admin Duties", 1.to_d, 10.to_d, 10.to_d ], [ "regular", "Flight Hours", 0.02.to_d, 30.to_d, 0.5.to_d ]
        )
        expect(taxes(item).values.uniq).to eq([ 0.to_d ])
      end
    end

    it "zeroes a contractor's applied hours once their only shift is denied, through apply" do
      kai = contractor!("Kai", rates)
      shift, = reviewed_shifts!(kai, [ [ d("11-17"), "Flight Hours", "3" ] ])
      period = nov_period
      apply_native_time!(period, admin)
      TenantScope.with_company(company.id) do
        expect(period.payroll_items.find_by!(employee_id: kai.id).hours_worked.to_d).to eq(3)
      end

      decide!(shift, "denied")
      row = preview_row(period, kai)
      expect(row["compensable_hours"]).to include("allocation_complete" => true, "total_seconds" => 0)
      result = apply_native_time!(period, admin)
      expect(result.application.lines.select { |line| line["employee_id"] == kai.id }.map { |line| line["outcome"] }).to eq([ "removed" ])
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) do
        item = period.payroll_items.find_by!(employee_id: kai.id)
        expect(item).to have_attributes(hours_source_key: nil, timekeeping_source: nil, wage_rate_hours: [])
        expect(item.hours_worked.to_d).to eq(0)
        expect(item.gross_pay.to_d).to eq(0)
        expect(item.payroll_time_allocations.native_clock.count).to eq(0)
      end
    end

    it "refuses time worked as a contractor when the worker is hourly at period end" do
      kai = contractor!("Kai", { "Flight Hours" => 30 })
      reviewed_shifts!(kai, [ [ d("11-17"), "Flight Hours", "3" ] ])
      change_pay_basis!(kai, d("11-25"), { "employment_type" => "hourly" }, 30)
      period = nov_period

      expect(preview_row(period, kai).dig("pay_preview", "pay_basis")).to eq("contractor")
      error = apply_error(period)
      expect(blocker_codes(error, kai)).to eq([ "pay_basis_changed" ])
      TenantScope.with_company(company.id) { expect(period.payroll_items.count).to eq(0) }
    end

    it "refuses time worked as an hourly employee when the worker is a contractor at period end" do
      ana = native_pay_employee!(company, admin, setup[:group], first_name: "Ana", pay_rate: 20,
        assigned_at: Time.find_zone!(guam).local(2026, 11, 1))
      reviewed_shifts!(ana, [ [ d("11-17"), nil, "3" ] ])
      TenantScope.as_system(reason: "Contractor fields for pay-basis rehearsal") do
        ana.update_columns(contractor_type: "individual")
      end
      change_pay_basis!(ana, d("11-25"), { "employment_type" => "contractor", "contractor_pay_type" => "hourly" }, 20)
      period = nov_period

      expect(preview_row(period, ana).dig("pay_preview", "pay_basis")).to eq("hourly")
      error = apply_error(period)
      expect(blocker_codes(error, ana)).to eq([ "pay_basis_changed" ])
      TenantScope.with_company(company.id) { expect(period.payroll_items.count).to eq(0) }
    end

    it "marks applied contractor time stale when the pay basis changes after the apply" do
      kai = contractor!("Kai", { "Flight Hours" => 30 })
      reviewed_shifts!(kai, [ [ d("11-17"), "Flight Hours", "3" ] ])
      period = nov_period
      apply_native_time!(period, admin)
      TenantScope.with_company(company.id) do
        expect(PayrollSourceFreshness.new(period.reload).applied_time_problem).to be_nil
      end

      change_pay_basis!(kai, d("11-25"), { "employment_type" => "hourly" }, 30)
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) do
        # The paycheck still says contractor, but the worker is now hourly.
        code, message, = PayrollSourceFreshness.new(period.reload).applied_time_problem
        expect(code).to eq("payroll_time_stale")
        expect(message).to eq(PayrollSourceFreshness::APPLIED_TIME_PAY_CHANGED_MESSAGE)
        expect { native_lifecycle(period.reload, admin).approve! }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError)
      end
    end

    it "marks applied contractor time stale when the contractor moves to a flat fee after the apply" do
      kai = contractor!("Kai", { "Flight Hours" => 30 })
      reviewed_shifts!(kai, [ [ d("11-17"), "Flight Hours", "3" ] ])
      period = nov_period
      apply_native_time!(period, admin)
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) do
        expect(period.payroll_items.find_by!(employee_id: kai.id).gross_pay.to_d).to eq(90)
        expect(PayrollSourceFreshness.new(period.reload).applied_time_problem).to be_nil
      end

      # Same rate and buckets, but a flat fee is paid as the rate itself.
      change_pay_basis!(kai, d("11-25"), { "contractor_pay_type" => "flat_fee" }, 30)
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) do
        item = period.payroll_items.find_by!(employee_id: kai.id)
        expect(item.employment_type).to eq("contractor")
        expect(item.gross_pay.to_d).to eq(30)
        code, message, = PayrollSourceFreshness.new(period.reload).applied_time_problem
        expect(code).to eq("payroll_time_stale")
        expect(message).to eq(PayrollSourceFreshness::APPLIED_TIME_PAY_CHANGED_MESSAGE)
        expect { native_lifecycle(period.reload, admin).approve! }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError)
      end
    end

    it "keeps a denied shift spanning Guam midnight out of both days" do
      kai = contractor!("Kai", rates)
      reviewed_shifts!(kai, [
        [ d("11-17"), "Flight Hours", "2" ], [ d("11-18"), "Flight Hours", "2" ],
        [ d("11-17"), "Admin Duties", "2", "denied", 23 ]
      ])
      period = nov_period

      row = preview_row(period, kai)
      expect(row.dig("review_disposition", "held_day_count")).to eq(0)
      days = row["days"].index_by { |day| day["work_date"] }
      expect(days.fetch("2026-11-17")["worked_seconds"]).to eq(7200)
      expect(days.fetch("2026-11-18")["worked_seconds"]).to eq(7200)
      [ "2026-11-17", "2026-11-18" ].each do |date|
        expect(days.fetch(date)["contributing_shifts"].map { |shift| shift["review_status"] }).to eq([ "approved" ])
      end
      pay = row["pay_preview"]
      expect(pay["rate_segments"].map { |segment| segment["label"] }.uniq).to eq([ "Flight Hours" ])
      expect(pay["estimated_gross_pay"]).to eq(120.0)
    end

    it "pays a worker in a review group the applier doesn't review, denied shifts left out" do
      ana = native_pay_employee!(company, admin, setup[:group], first_name: "Ana", pay_rate: 20,
        assigned_at: Time.find_zone!(guam).local(2026, 11, 1))
      reviewed_shifts!(ana, [ [ d("11-18"), nil, "4" ] ])
      other_group = TenantScope.with_company(company.id) do
        TimekeepingReviewGroup.create!(company: company, name: "Ramp Crew", code: "RAMP", status: "active", created_by_user: admin)
      end
      hidden = native_pay_employee!(company, admin, other_group, first_name: "Hoku", pay_rate: 20,
        assigned_at: Time.find_zone!(guam).local(2026, 11, 1))
      reviewed_shifts!(hidden, [ [ d("11-17"), nil, "0.02", "denied" ], [ d("11-17"), nil, "3" ] ], group: other_group)
      period = nov_period

      expect(project_native_time!(company, admin, period).fetch("employees").map { |row| row["employee_id"] }).to contain_exactly(ana.id, hidden.id)
      apply_native_time!(period, admin)
      TenantScope.with_company(company.id) do
        expect(period.payroll_items.pluck(:employee_id, :hours_worked)).to contain_exactly([ ana.id, 4 ], [ hidden.id, 3 ])
      end
    end
  end

  # Nov 16-30 ends on a Monday, so its last workweek runs Sun Nov 29 - Sat
  # Dec 5. Overtime is allocated in date order, so Dec 1-5 can change Nov
  # 29-30 pay only through a 29 CFR 778.115 weighted regular rate.
  describe "time after the period end in its last workweek" do
    let(:rates) { { "Flight Hours" => 30, "Admin Duties" => 10 } }
    let(:ana) { native_pay_employee!(company, admin, setup[:group], first_name: "Ana", pay_rate: 20, assigned_at: Time.find_zone!(guam).local(2026, 11, 1)) }

    # A shift still clocked in (no clock-out yet) from the Guam start hour.
    def open_shift!(employee, date, start_hour)
      TenantScope.with_company(company.id) do
        subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee.id)
        TimekeepingShift.create!(company: company, clock_subject: subject, module_switch: setup[:activation],
          status: "working", entry_source: "manual_recovery", timezone: guam,
          clocked_in_at: Time.find_zone!(guam).local(date.year, date.month, date.day, start_hour).utc,
          clock_in_work_date: date, workweek_started_on: date - date.wday.days, paid_break_seconds: 0, unpaid_break_seconds: 0)
      end
    end

    def freshness(period)
      TenantScope.with_company(company.id) { PayrollSourceFreshness.new(period.reload).status_payload }
    end

    def workweek(row, started_on)
      row["workweeks"].find { |ww| ww["workweek_started_on"] == started_on }
    end

    it "pays a multi-rate contractor with unreviewed Dec 5 shifts, and approving them later leaves the run fresh" do
      wren = contractor!("Wren", rates)
      dec5 = reviewed_shifts!(wren, [
        [ d("11-17"), "Flight Hours", "2.5" ], [ d("11-17"), "Admin Duties", "1.5" ],
        [ d("11-29"), "Flight Hours", "4" ], [ d("11-30"), "Admin Duties", "2" ],
        [ d("12-05"), "Flight Hours", "2", :unreviewed ], [ d("12-05"), "Admin Duties", "1", :unreviewed ]
      ]).last(2)
      # A verified weighted mixed-rate coworker with no overtime by Nov 30:
      # their own Dec 1-5 time can't change this run's pay either.
      lei, = aire_worker!("Lei", rates, weighted: true)
      reviewed_shifts!(lei, [ [ d("11-23"), "Flight Hours", "4" ] ])
      period = nov_period

      manifest = project_native_time!(company, admin, period)
      row = manifest.fetch("employees").find { |employee_row| employee_row["employee_id"] == wren.id }
      expect(row["review_disposition"]).to include("all_days_approved" => true, "held_day_count" => 0)
      expect(workweek(row, "2026-11-29")).to include("allocation_complete" => true, "incomplete_reason" => nil,
        "context_ended_on" => "2026-11-30", "worked_hours" => 6.0)
      expect(row["compensable_hours"]).to include("allocation_complete" => true, "total_hours" => 10.0, "overtime_hours" => 0.0)
      expect(row["pay_preview"]).to include("supported" => true, "calculation_method" => "contractor_straight_time",
        "estimated_overtime_premium_pay" => 0.0, "estimated_gross_pay" => 230.0)
      expect(manifest.dig("manifest", "held_days")).to eq([])

      apply_native_time!(period, admin)
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) do
        item = period.payroll_items.find_by!(employee_id: wren.id)
        # Flight Hours 6.5h x $30 + Admin Duties 3.5h x $10, straight time.
        expect(item.wage_rate_hours.to_h { |entry| [ entry["label"], [ entry["regular_hours"].to_d, entry["overtime_hours"].to_d ] ] })
          .to eq("Flight Hours" => [ 6.5.to_d, 0.to_d ], "Admin Duties" => [ 3.5.to_d, 0.to_d ])
        expect(item.gross_pay.to_d).to eq(230)
        expect(item.net_pay.to_d).to eq(230)
        expect(taxes(item).values.uniq).to eq([ 0.to_d ])
        native_lifecycle(period.reload, admin).approve!
      end
      expect(freshness(period)).to include("state" => "fresh", "material_ended_on" => "2026-11-30")

      # After approval: Lei records Dec 2, and it is reviewed.
      lei_dec2 = reviewed_shifts!(lei, [ [ d("12-02"), "Admin Duties", "3", :unreviewed ] ]).last
      expect(freshness(period)).to include("state" => "fresh")
      decide!(lei_dec2, "approved")
      expect(freshness(period)).to include("state" => "fresh")

      # Dec 5 is reviewed during the next period's work.
      dec5.each { |shift| decide!(shift, "approved") }
      after = project_native_time!(company, admin, period)
      expect(after.dig("manifest", "manifest_digest")).to eq(manifest.dig("manifest", "manifest_digest"))
      expect(after.dig("manifest", "boundary_workweek_revisions").map { |rev| rev["work_date"] }).not_to include("2026-12-05")
      expect(freshness(period)).to include("state" => "fresh", "commit_allowed" => true)
      TenantScope.with_company(company.id) { native_lifecycle(period.reload, admin).commit! }
      expect(period.reload).to be_committed

      # After commit, Lei's Dec 3 time still can't change this run's pay.
      reviewed_shifts!(lei, [ [ d("12-03"), "Admin Duties", "2" ] ])
      expect(freshness(period)).to include("state" => "fresh", "release_allowed" => true)
    end

    it "pays a single-rate worker with an open Dec 3 shift, and closing and approving it later leaves the run fresh" do
      travel_to Time.find_zone!(guam).local(2026, 12, 3, 20)
      open = open_shift!(ana, d("12-03"), 14)
      reviewed_shifts!(ana, [ [ d("11-18"), nil, "8" ], [ d("11-29"), nil, "8" ], [ d("11-30"), nil, "8" ] ])
      period = nov_period

      row = preview_row(period, ana)
      expect(row["review_disposition"]).to include("all_days_approved" => true, "held_day_count" => 0)
      expect(workweek(row, "2026-11-29")).to include("incomplete_reason" => nil, "context_ended_on" => "2026-11-30")
      expect(row["pay_preview"]).to include("supported" => true, "calculation_method" => "single_rate", "estimated_gross_pay" => 480.0)

      apply_native_time!(period, admin)
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) do
        expect(period.payroll_items.find_by!(employee_id: ana.id).gross_pay.to_d).to eq(480)
        native_lifecycle(period.reload, admin).approve!
      end

      travel_to Time.find_zone!(guam).local(2026, 12, 6, 9)
      TenantScope.with_company(company.id) do
        clocked_out_at = open.clocked_in_at + 8.hours
        open.update!(status: "completed", clocked_out_at: clocked_out_at, clock_out_work_date: d("12-03"), worked_seconds: 8 * 3600)
      end
      decide!(open.reload, "approved")
      project_native_time!(company, admin, period)
      expect(freshness(period)).to include("state" => "fresh", "commit_allowed" => true)
    end

    it "pays a single-rate worker already in overtime by Nov 30 at time and a half, whatever Dec 3 holds" do
      reviewed_shifts!(ana, [
        [ d("11-29"), nil, "21", nil, 0 ], [ d("11-30"), nil, "21", nil, 0 ], [ d("12-03"), nil, "8", :unreviewed ]
      ])
      period = nov_period

      row = preview_row(period, ana)
      expect(row["compensable_hours"]).to include("allocation_complete" => true, "regular_hours" => 40.0, "overtime_hours" => 2.0)
      expect(workweek(row, "2026-11-29")).to include("context_ended_on" => "2026-11-30")
      # 40h x $20 + 2h x $30.
      expect(row["pay_preview"]).to include("supported" => true, "calculation_method" => "single_rate", "estimated_gross_pay" => 860.0)

      apply_native_time!(period, admin)
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) do
        item = period.payroll_items.find_by!(employee_id: ana.id)
        expect(item).to have_attributes(hours_worked: 40.to_d, overtime_hours: 2.to_d)
        expect(item.gross_pay.to_d).to eq(860)
      end
    end

    it "pays a weighted multi-rate worker with no overtime by Nov 30 before the week ends, beside an unreviewed Dec 3 shift" do
      travel_to Time.find_zone!(guam).local(2026, 12, 4, 9)
      kai, = aire_worker!("Kai", rates, weighted: true)
      reviewed_shifts!(kai, [
        [ d("11-23"), "Flight Hours", "4" ], [ d("11-29"), "Flight Hours", "6" ], [ d("11-30"), "Admin Duties", "4" ],
        [ d("12-03"), "Flight Hours", "8", :unreviewed ]
      ])
      period = nov_period

      row = preview_row(period, kai)
      expect(row["review_disposition"]).to include("all_days_approved" => true, "held_day_count" => 0)
      expect(workweek(row, "2026-11-29")).to include("incomplete_reason" => nil, "overtime_seconds" => 0)
      # 10h x $30 + 4h x $10, no overtime: no weighted premium to wait for.
      expect(row["pay_preview"]).to include("supported" => true, "calculation_method" => "weighted_average_29_cfr_778_115",
        "estimated_overtime_premium_pay" => 0.0, "estimated_gross_pay" => 340.0)

      apply_native_time!(period, admin)
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) do
        item = period.payroll_items.find_by!(employee_id: kai.id)
        expect(item.wage_rate_hours.to_h { |entry| [ entry["label"], entry["regular_hours"].to_d ] })
          .to eq("Flight Hours" => 10.to_d, "Admin Duties" => 4.to_d)
        expect(item.gross_pay.to_d).to eq(340)
      end
    end

    it "still holds the run for an unreviewed Sun Nov 15 shift before the period start in its first workweek" do
      reviewed_shifts!(ana, [ [ d("11-15"), nil, "8", :unreviewed ], [ d("11-16"), nil, "8" ], [ d("11-30"), nil, "8" ] ])
      period = nov_period

      row = preview_row(period, ana)
      expect(workweek(row, "2026-11-15")).to include("allocation_complete" => false, "incomplete_reason" => "incomplete_workweek_context")
      expect(row["compensable_hours"]["allocation_complete"]).to be(false)
      expect(row["pay_preview"]).to include("supported" => false, "rate_profile_status" => "incomplete_workweek_context")

      expect(blocker_codes(apply_error(period), ana)).to eq([ "incomplete_workweek" ])
    end

    it "still holds a weighted multi-rate worker already in overtime by Nov 30 until the whole workweek is reviewed and over" do
      travel_to Time.find_zone!(guam).local(2026, 12, 4, 9)
      kai, = aire_worker!("Kai", rates, weighted: true)
      dec3 = reviewed_shifts!(kai, [
        [ d("11-29"), "Flight Hours", "21", nil, 0 ], [ d("11-30"), "Admin Duties", "21", nil, 0 ],
        [ d("12-03"), "Flight Hours", "4", :unreviewed ]
      ]).last
      period = nov_period

      # 42h by Nov 30: the 2h of overtime take the whole week's weighted rate.
      row = preview_row(period, kai)
      expect(workweek(row, "2026-11-29")).to include("allocation_complete" => false,
        "incomplete_reason" => "incomplete_workweek_context", "context_ended_on" => "2026-12-05")
      expect(row["pay_preview"]).to include("supported" => false, "rate_profile_status" => "incomplete_workweek_context")
      expect(blocker_codes(apply_error(period), kai)).to eq([ "incomplete_workweek" ])

      # Reviewed, but the week is not over yet.
      decide!(dec3, "approved")
      row = preview_row(period, kai)
      expect(row["compensable_hours"]).to include("allocation_complete" => true, "regular_hours" => 40.0, "overtime_hours" => 2.0)
      expect(row["pay_preview"]).to include("supported" => false, "rate_profile_status" => "provisional_mixed_rate_boundary_workweek")
      expect(blocker_codes(apply_error(period), kai)).to eq([ "provisional_mixed_rate_boundary_workweek" ])

      # After Sat Dec 5: $960 over 46h sets the regular rate, so the 2h
      # premium is $20.87, not the $20.00 the Nov 29-30 hours alone give.
      travel_to Time.find_zone!(guam).local(2026, 12, 6, 9)
      row = preview_row(period, kai)
      expect(row["pay_preview"]).to include("supported" => true, "calculation_method" => "weighted_average_29_cfr_778_115",
        "estimated_straight_time_pay" => 840.0, "estimated_overtime_premium_pay" => 20.87, "estimated_gross_pay" => 860.87)
      expect(row.dig("pay_preview", "workweek_rate_calculations").find { |calc| calc["workweek_started_on"] == "2026-11-29" })
        .to include("workweek_worked_hours" => 46.0)

      # Kai's later days set this run's pay, so their next-period time is
      # this run's evidence too.
      apply_native_time!(period, admin)
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) { native_lifecycle(period.reload, admin).approve! }
      expect(freshness(period)).to include("state" => "fresh", "material_ended_on" => "2026-12-05")
      reviewed_shifts!(kai, [ [ d("12-04"), "Admin Duties", "2", :unreviewed ] ])
      status = freshness(period)
      expect(status).to include("state" => "stale", "commit_allowed" => false)
      expect(status["changes"]).to include(include("kind" => "shift", "employee_id" => kai.id, "work_date" => "2026-12-04"))
    end

    it "holds an unverified worker with two pay rates and overtime by Nov 30 until the week ends, and counts their later time" do
      travel_to Time.find_zone!(guam).local(2026, 12, 2, 9)
      mele, = aire_worker!("Mele", { "Flight Hours" => 20, "Admin Duties" => 30 })
      reviewed_shifts!(mele, [ [ d("11-29"), "Flight Hours", "21", nil, 0 ], [ d("11-30"), "Flight Hours", "21", nil, 0 ] ])
      period = nov_period

      # 42h at $20 by Nov 30. A $30 shift on Dec 3 would raise the regular
      # rate, so $860 can't be paid before Sat Dec 5 is over.
      row = preview_row(period, mele)
      expect(workweek(row, "2026-11-29")).to include("allocation_complete" => true, "context_ended_on" => "2026-12-05")
      expect(row["pay_preview"]).to include("supported" => false, "rate_profile_status" => "provisional_mixed_rate_boundary_workweek")
      expect(blocker_codes(apply_error(period), mele)).to eq([ "provisional_mixed_rate_boundary_workweek" ])

      travel_to Time.find_zone!(guam).local(2026, 12, 6, 9)
      expect(preview_row(period, mele)["pay_preview"]).to include("supported" => true, "estimated_gross_pay" => 860.0)
      apply_native_time!(period, admin)
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) do
        expect(period.payroll_items.find_by!(employee_id: mele.id).gross_pay.to_d).to eq(860)
        native_lifecycle(period.reload, admin).approve!
      end
      # Mele's later time counts, but none is recorded yet.
      expect(freshness(period)).to include("state" => "fresh", "material_ended_on" => "2026-11-30")

      dec4 = reviewed_shifts!(mele, [ [ d("12-04"), "Admin Duties", "4", :unreviewed ] ]).last
      status = freshness(period)
      expect(status).to include("state" => "stale", "commit_allowed" => false, "material_ended_on" => "2026-12-05")
      expect(status["changes"]).to include(include("kind" => "shift", "employee_id" => mele.id, "work_date" => "2026-12-04"))
      # A multi-rate overtime week's later time still needs Nov 30, which holds
      # the overtime, reviewed again; Nov 29 has none, so it stays approved.
      days = preview_row(period, mele)["days"].to_h { |day| [ day["work_date"], day["status"] ] }
      expect(days).to include("2026-11-29" => "approved_projected", "2026-11-30" => "held_stale_review")
      decide!(dec4, "approved")
    end

    it "keeps a single-rate worker's approved Nov 29-30 overtime paid when Dec 3 is clocked in afterwards" do
      travel_to Time.find_zone!(guam).local(2026, 12, 2, 9)
      reviewed_shifts!(ana, [ [ d("11-29"), nil, "21", nil, 0 ], [ d("11-30"), nil, "21", nil, 0 ] ])
      period = nov_period
      apply_native_time!(period, admin)
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) { native_lifecycle(period.reload, admin).approve! }

      # Approved first; Ana then clocks in on Dec 3, and clocks out after 8 hours.
      travel_to Time.find_zone!(guam).local(2026, 12, 3, 20)
      open = open_shift!(ana, d("12-03"), 14)
      check = lambda do
        row = preview_row(period, ana)
        expect(row["review_disposition"]).to include("all_days_approved" => true, "held_day_count" => 0)
        expect(row["days"].map { |day| day["status"] }.uniq).to eq([ "approved_projected" ])
        expect(row["compensable_hours"]).to include("regular_hours" => 40.0, "overtime_hours" => 2.0)
        expect(row["pay_preview"]).to include("supported" => true, "estimated_gross_pay" => 860.0)
        expect(freshness(period)).to include("state" => "fresh", "commit_allowed" => true)
      end
      check.call
      travel_to Time.find_zone!(guam).local(2026, 12, 4, 9)
      TenantScope.with_company(company.id) do
        open.update!(status: "completed", clocked_out_at: open.clocked_in_at + 8.hours, clock_out_work_date: d("12-03"),
          worked_seconds: 8 * 3600)
      end
      check.call

      TenantScope.with_company(company.id) do
        native_lifecycle(period.reload, admin).unapprove!(reason: "Apply Payroll time again after the Dec 3 clock-in")
      end
      result = apply_native_time!(period, admin)
      expect(result.application.lines.find { |line| line["employee_id"] == ana.id }["outcome"]).to be_in(%w[applied unchanged])
    end

    it "keeps approvals, worksheet days and the approval seal recorded before this rule unchanged when Dec 3 is clocked in" do
      travel_to Time.find_zone!(guam).local(2026, 12, 2, 9)
      # Before this deploy no later-date shift was set aside.
      allow_any_instance_of(Timekeeping::ShiftReview).to receive(:later_neighbor_context).and_return(nil)
      reviewed_shifts!(ana, [ [ d("11-29"), nil, "21", nil, 0 ], [ d("11-30"), nil, "21", nil, 0 ] ])
      period = nov_period
      apply_native_time!(period, admin)
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) do
        native_lifecycle(period.reload, admin).approve!
        # The approval seal as the code before evidence version 3 wrote it.
        legacy = PayrollSourceFreshness.new(period.reload).evidence.as_of(2)
        PayrollSourceSeal.create!(company_id: company.id, pay_period_id: period.id, stage: "staff_approval",
          payable_revision_digest: legacy.payable_revision_digest, source_digest: legacy.source_digest,
          native_manifest_digest: legacy.native_manifest_digest, source_watermark_at: legacy.source_watermark_at,
          spanning_started_on: legacy.spanning_started_on, spanning_ended_on: legacy.spanning_ended_on,
          material_ended_on: legacy.material_ended_on, sealed_by: admin, sealed_at: period.approved_at,
          evidence: { "version" => 2, "entries" => legacy.entries })
      end
      revisions = lambda do
        TenantScope.with_company(company.id) do
          DailyTimeRecord.current.native_clock.where(employee_id: ana.id).order(:work_date).pluck(:work_date, :id, :revision)
        end
      end
      recorded = revisions.call
      expect(recorded.map(&:first)).to eq([ d("11-29"), d("11-30") ])

      check = lambda do
        row = preview_row(period, ana)
        expect(row["review_disposition"]).to include("all_days_approved" => true, "held_day_count" => 0)
        expect(row["days"].map { |day| day["status"] }.uniq).to eq([ "approved_projected" ])
        expect(revisions.call).to eq(recorded)
        expect(freshness(period)).to include("state" => "fresh", "commit_allowed" => true)
      end
      # The deploy, then a worksheet refresh.
      allow_any_instance_of(Timekeeping::ShiftReview).to receive(:later_neighbor_context).and_call_original
      check.call
      # Ana clocks in on Dec 3, then the worksheet is refreshed again.
      travel_to Time.find_zone!(guam).local(2026, 12, 3, 20)
      open_shift!(ana, d("12-03"), 14)
      check.call
    end

    it "keeps worksheet days and the seal unchanged when a Dec 3 shift that was already open at approval is closed" do
      travel_to Time.find_zone!(guam).local(2026, 12, 3, 20)
      # Dec 3 is already clocked in when Nov 29-30 are approved under this rule.
      open = open_shift!(ana, d("12-03"), 14)
      reviewed_shifts!(ana, [ [ d("11-29"), nil, "21", nil, 0 ], [ d("11-30"), nil, "21", nil, 0 ] ])
      period = nov_period
      apply_native_time!(period, admin)
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) { native_lifecycle(period.reload, admin).approve! }
      days = lambda do
        TenantScope.with_company(company.id) do
          DailyTimeRecord.current.native_clock.where(employee_id: ana.id).order(:work_date)
            .pluck(:work_date, :id, :revision, :projection_fingerprint)
        end
      end
      recorded = days.call
      expect(recorded.map(&:first)).to eq([ d("11-29"), d("11-30") ])
      expect(freshness(period)).to include("state" => "fresh")

      # Ana clocks out of Dec 3, and the worksheet is refreshed.
      travel_to Time.find_zone!(guam).local(2026, 12, 4, 9)
      TenantScope.with_company(company.id) do
        open.update!(status: "completed", clocked_out_at: open.clocked_in_at + 8.hours, clock_out_work_date: d("12-03"),
          worked_seconds: 8 * 3600)
      end
      row = preview_row(period, ana)
      expect(row["review_disposition"]).to include("all_days_approved" => true, "held_day_count" => 0)
      expect(days.call).to eq(recorded)
      expect(freshness(period)).to include("state" => "fresh", "commit_allowed" => true)
    end

    it "still holds the run when a confirmed salary profile with overtime still in review starts later in the workweek" do
      reviewed_shifts!(ana, [ [ d("11-29"), nil, "8" ], [ d("11-30"), nil, "8" ] ])
      # Only the pay basis matters here, so the row skips the salary setup checks.
      TenantScope.with_company(company.id) do
        EmployeeWorkProfile.find_by!(employee_id: ana.id).update!(ends_on: d("11-30"))
        EmployeeWorkProfile.new(company: company, employee: ana, effective_on: d("12-01"), pay_basis: "salary",
          overtime_status: "needs_review", timekeeping_mode: "manual", source: "operator_confirmed",
          confirmation_status: "confirmed", confirmed_by: admin, confirmed_at: Time.current).save!(validate: false)
      end
      period = nov_period

      row = preview_row(period, ana)
      expect(workweek(row, "2026-11-29")).to include("allocation_complete" => false, "incomplete_reason" => "mixed_pay_basis_workweek")
      expect(blocker_codes(apply_error(period), ana)).to eq([ "incomplete_workweek" ])
    end

    it "keeps a committed run releasable when a later rate change starts counting time after Nov 30 that isn't there yet" do
      travel_to Time.find_zone!(guam).local(2026, 12, 2, 9)
      reviewed_shifts!(ana, [ [ d("11-29"), nil, "21", nil, 0 ], [ d("11-30"), nil, "21", nil, 0 ] ])
      period = nov_period
      apply_native_time!(period, admin)
      calculate_native_period!(period, admin)
      TenantScope.with_company(company.id) do
        native_lifecycle(period.reload, admin).approve!
        native_lifecycle(period.reload, admin).commit!
        # From Wed Dec 3 Ana earns $25, so later hours in the week could now
        # change the overtime already earned, but none are recorded.
        EmployeeCompensationChangeService.new(employee: ana, actor: admin, source: "admin", effective_on: d("12-03"),
          pay_rate: 25, reason: "Raise from Wednesday").call!
      end
      expect(freshness(period)).to include("state" => "fresh", "release_allowed" => true, "material_ended_on" => "2026-11-30")

      # Time recorded on Dec 4 now counts.
      reviewed_shifts!(ana, [ [ d("12-04"), nil, "4", :unreviewed ] ])
      expect(freshness(period)).to include("state" => "stale", "release_allowed" => false, "material_ended_on" => "2026-12-05")
    end

    it "treats two pay rates at the same amount as one rate for overtime by Nov 30" do
      noe, = aire_worker!("Noe", { "Flight Hours" => 30, "Ground Instruction" => 30 })
      reviewed_shifts!(noe, [
        [ d("11-29"), "Flight Hours", "21", nil, 0 ], [ d("11-30"), "Flight Hours", "21", nil, 0 ],
        [ d("12-03"), "Ground Instruction", "4", :unreviewed ]
      ])
      period = nov_period

      row = preview_row(period, noe)
      expect(workweek(row, "2026-11-29")).to include("incomplete_reason" => nil, "context_ended_on" => "2026-11-30")
      # 40h x $30 + 2h x $45.
      expect(row["pay_preview"]).to include("supported" => true, "estimated_gross_pay" => 1290.0)
    end

    it "still holds the run when a contractor moves to an exempt salary later in the same workweek" do
      wren = contractor!("Wren", { "Flight Hours" => 30 })
      reviewed_shifts!(wren, [ [ d("11-29"), nil, "8" ], [ d("11-30"), nil, "8" ] ])
      # Both are straight time, so only the pay basis tells them apart. Only
      # the pay basis matters here, so the row skips the salary setup checks.
      TenantScope.with_company(company.id) do
        EmployeeWorkProfile.find_by!(employee_id: wren.id).update!(ends_on: d("11-30"))
        EmployeeWorkProfile.new(company: company, employee: wren, effective_on: d("12-01"), pay_basis: "salary",
          overtime_status: "exempt", timekeeping_mode: "manual", source: "operator_confirmed",
          confirmation_status: "confirmed", confirmed_by: admin, confirmed_at: Time.current).save!(validate: false)
      end
      period = nov_period

      row = preview_row(period, wren)
      expect(workweek(row, "2026-11-29")).to include("allocation_complete" => false, "incomplete_reason" => "mixed_pay_basis_workweek")
      expect(row["pay_preview"]).to include("supported" => false, "rate_profile_status" => "mixed_pay_basis_workweek")
      expect(blocker_codes(apply_error(period), wren)).to eq([ "incomplete_workweek" ])
    end

    it "still holds the run for an unreviewed shift inside the period on Nov 30" do
      reviewed_shifts!(ana, [ [ d("11-29"), nil, "8" ], [ d("11-30"), nil, "8", :unreviewed ] ])
      period = nov_period

      row = preview_row(period, ana)
      expect(row["review_disposition"]).to include("all_days_approved" => false, "held_day_count" => 1)
      expect(workweek(row, "2026-11-29")).to include("incomplete_reason" => "incomplete_workweek_context")

      error = apply_error(period)
      expect(error.code).to eq("apply_blocked")
      expect(blocker_codes(error, ana)).to eq([ "unreviewed_time" ])
    end
  end
end
