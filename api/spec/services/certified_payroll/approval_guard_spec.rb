# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.4: what CP-1.3a/b's FinalGate
# didn't already cover. The missing-rate blocker gets its own message; a line
# paid below a floor is refused; and three reviewable warnings
# (PayrollWageWarnings): missing worker contact details, pending SF-1444
# conformance, and the certified report deadline (29 CFR 3.4(a)).
RSpec.describe "Certified payroll approval guard and warnings (CP-1.4)" do
  include ActiveSupport::Testing::TimeHelpers

  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) { setup.fetch(:admin) }
  let(:j2) { j2_setup!(company, admin) }
  let(:worker) { joaquin!(company) }
  let(:run) { weekly_run!(company) } # June 7-13, 2026, paid Friday June 19
  let(:gate_error) { PayPeriodLifecycleService::InvalidTransitionError }

  def covered_week = (8..12).map { |day| [ format("2026-06-%02d", day), 8, j2.fetch(:project), j2.fetch(:carpenter) ] }

  def warnings(at: Time.zone.parse("2026-06-15 09:00"))
    travel_to(at) { PayrollWageWarnings.new(run.reload).warnings }
  end

  def codes(list) = list.map { |warning| warning.fetch(:code) }.grep(/\Acertified_/)

  before { open_certified_switch!(company, admin) }

  describe "hard blockers" do
    before { certified_entries!(run, worker, admin, covered_week) }

    it "names the worker, the trade and the fix when a worked classification's WD rate is removed" do
      certified_calculate!(run, worker)
      CertifiedPayrollWdRate.find_by!(classification: j2.fetch(:carpenter)).delete
      expect { certified_approve!(run, admin) }.to raise_error(gate_error,
        "Joaquin Cruz, June 8, 2026, Carpenter (Form Work Only): Missing rate for CARP on GU20260010 Mod 1 on 2026-06-08. " \
        "Fix the rate on the project's wage determination, then recalculate this payroll.")
    end

    it "refuses a saved line paid below the WD floor, whatever wrote it" do
      item = certified_calculate!(run, worker)
      # 15.00 base is below the 17.48 Carpenter floor, so the line pays 17.48.
      line = PayrollItemCertifiedLine.where(payroll_item: item).order(:line_index).first
      expect(line.applied_basic_rate.to_d).to eq(BigDecimal("17.48"))
      PayrollItemCertifiedLine.where(id: line.id).update_all(applied_basic_rate: BigDecimal("15.00"))
      expect { certified_approve!(run, admin) }.to raise_error(gate_error, /\AJoaquin Cruz: Certified hours, rates or settings changed/)
    end

    it "isn't lifted by recording a review of the warnings" do
      certified_calculate!(run, worker)
      CertifiedPayrollWdRate.find_by!(classification: j2.fetch(:carpenter)).delete
      warnings.each do |warning|
        PayrollWageWarnings.record_review!(period: run, warning_key: warning.fetch(:key), reason: "Reviewed for the spec", user: admin)
      end
      expect { certified_approve!(run, admin) }.to raise_error(gate_error, /Missing rate for CARP/)
    end
  end

  describe "reviewable warnings" do
    it "flags a covered worker with no phone or email, and stops once both are on file" do
      certified_entries!(run, worker, admin, covered_week)
      certified_calculate!(run, worker)
      contact = warnings.find { |warning| warning.fetch(:code) == "certified_contact_missing" }
      expect(contact.fetch(:message)).to eq("Joaquin Cruz: no phone number or email address on file. Certified payroll records keep " \
        "each worker's phone number and email address when they have one (29 CFR 5.5(a)(3)(i)). Add them, or record that the worker has none.")

      worker.update!(phone: "671-555-0100")
      expect(warnings.find { |warning| warning.fetch(:code) == "certified_contact_missing" }.fetch(:message))
        .to start_with("Joaquin Cruz: no email address on file.")
      worker.update!(email: "worker@example.test")
      expect(codes(warnings)).not_to include("certified_contact_missing")
      # Reviewable, and approval isn't held by an unreviewed one.
      expect { certified_approve!(run, admin) }.not_to raise_error
    end

    it "adds nothing for a paycheck with only private certified hours" do
      certified_entries!(run, worker, admin, (8..12).map { |day| [ format("2026-06-%02d", day), 8, nil, nil ] })
      certified_calculate!(run, worker)
      expect(codes(warnings(at: Time.zone.parse("2026-06-30 09:00")))).to eq([])
    end

    it "flags a conformed rate DOL hasn't approved yet" do
      CertifiedPayrollWdRate.find_by!(classification: j2.fetch(:carpenter))
        .update!(is_conformance: true, conformance_sf1444_status: "pending_dol", conformance_retroactive_from: Date.new(2026, 6, 1))
      certified_entries!(run, worker, admin, covered_week)
      certified_calculate!(run, worker)
      pending = warnings.select { |warning| warning.fetch(:code) == "certified_conformance_pending" }
      expect(pending.map { |warning| warning.fetch(:message) }).to eq([
        "Joaquin Cruz (Carpenter (Form Work Only)): paid at a conformed rate on GU20260010 that DOL hasn't approved yet " \
        "(SF-1444 pending). If DOL sets a different rate, back pay may be owed (29 CFR 5.5(a)(1)(iii))."
      ])
      key = pending.sole.fetch(:key)
      PayrollWageWarnings.record_review!(period: run, warning_key: key, reason: "Conformance requested from the contracting officer", user: admin)
      logs = AuditLog.where(company_id: company.id, action: PayrollWageWarnings::REVIEW_ACTION).to_a
      reviewed = PayrollWageWarnings.new(run.reload).warnings(audit_logs: logs).find { |warning| warning.fetch(:key) == key }
      expect(reviewed.dig(:review, :reason)).to eq("Conformance requested from the contracting officer")
    end

    # federal_dbra v1: certified_report_due_days_after_payday = 7, so a June 19
    # payday is due Friday June 26, 2026; the reminder shows from June 23.
    it "reminds about the report deadline three days ahead and after it passes" do
      certified_entries!(run, worker, admin, covered_week)
      certified_calculate!(run, worker)
      deadline = ->(at) { warnings(at: Time.find_zone("Pacific/Guam").parse(at)).find { |warning| warning.fetch(:code) == "certified_report_deadline" } }

      expect(deadline.call("2026-06-22 23:59")).to be_nil
      expect(deadline.call("2026-06-23 00:01").fetch(:message))
        .to eq("Project PROJ-A: the certified payroll report for this payroll is due June 26, 2026, 7 days after payday (29 CFR 3.4(a)).")
      late = deadline.call("2026-06-27 08:00")
      expect(late.fetch(:message)).to eq("Project PROJ-A: the certified payroll report for this payroll was due June 26, 2026, 7 days after payday (29 CFR 3.4(a)).")
      # The key doesn't change as days pass, so one review covers it.
      expect(late.fetch(:key)).to eq(deadline.call("2026-06-24 08:00").fetch(:key))
      # A parallel run reports nothing, so it gets no reminder.
      run.update_columns(parallel_run: true)
      expect(deadline.call("2026-06-27 08:00")).to be_nil
    end
  end
end
