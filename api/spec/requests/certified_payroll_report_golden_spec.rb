# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.5 acceptance, §6.3: each case with
# expected_report.yml is calculated, committed through
# PayPeriodLifecycleService, and reported in week order through
# CertifiedPayroll::Reports. Expected rows and totals are computed by hand in
# the case's expected_workings.md; All Work figures must equal the committed
# paycheck to the cent, and a rebuild from the same data gives the same
# snapshot.
RSpec.describe "Certified payroll weekly report golden cases (CP-1.5)" do
  include ActiveSupport::Testing::TimeHelpers

  GOLDEN_REPORT_ROOT = Rails.root.join("spec/fixtures/certified_payroll/golden")
  REPORT_CASES = %w[j2_split_trades_private_ot j1_wd_revision_mid_period synthetic_wd_rate_change_mid_week j3_no_work_and_final].freeze

  def reference_text(ref)
    "#{ref.fetch('regime_key')} #{ref.fetch('wd_number')} Mod #{ref.fetch('modification_number')}"
  end

  def row_projection(row)
    [
      row.fetch("classification_code"), row.fetch("apprentice"), row.fetch("basic_rate"),
      row.fetch("daily").map { |day| day.fetch("st_hours") }, row.fetch("daily").map { |day| day.fetch("ot_hours") },
      row.fetch("st_hours"), row.fetch("ot_hours"), row.fetch("ot_rate"), row.fetch("cash_in_lieu_total"),
      row.fetch("fringe_credit_total"), row.fetch("project_gross"), row.fetch("wd_references").map { |ref| reference_text(ref) }
    ]
  end

  REPORT_CASES.each do |name|
    it "#{name} reports its hand-computed rows, numbers and All Work figures" do
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-07-01 09:00")) do
        input = YAML.safe_load_file(GOLDEN_REPORT_ROOT.join(name, "input.yml"))
        expected = YAML.safe_load_file(GOLDEN_REPORT_ROOT.join(name, "expected_report.yml")).fetch("reports")
        built = build_certified_golden_case(input)
        admin, employee = built.values_at(:admin, :employee)
        project = built.fetch(:projects).values.first
        items = built.fetch(:runs).map do |key, run|
          item = certified_calculate!(run, employee, **built.fetch(:worksheets).fetch(key))
          certified_commit!(run, admin)
          item.reload
        end

        expected.each do |want|
          report = CertifiedPayroll::Reports.build!(project: project.reload, week_starting_on: want.fetch("week_starting_on"),
            final_report: want.fetch("final_report"), actor: admin)
          snapshot = report.calculation_snapshot

          expect(report.payroll_sequence_number).to eq(want.fetch("payroll_sequence_number"))
          expect(report.revision_number).to eq(0)
          expect(report.no_work_performed).to eq(want.fetch("no_work_performed"))
          expect(report.final_report).to eq(want.fetch("final_report"))
          expect(report.pay_period_id.nil?).to eq(want.fetch("no_work_performed"))
          expect(report.wd_references_snapshot.map { |ref| reference_text(ref) }).to eq(want.fetch("wd_references"))
          expect(snapshot.fetch("rows").map { |row| row_projection(row) }).to eq(want.fetch("rows"))
          expect(snapshot.fetch("totals")).to eq(want.fetch("totals"))

          # All Work equals the committed paycheck to the cent.
          workers = snapshot.fetch("workers")
          expect(workers.map { |worker| worker.dig("all_work", "gross") }).to eq(want.fetch("all_work_gross"))
          workers.each do |worker|
            item = PayrollItem.find(worker.fetch("payroll_item_ids").sole)
            all_work = worker.fetch("all_work")
            expect(all_work.fetch("gross")).to eq(format("%.2f", item.gross_pay))
            expect(all_work.dig("deductions", "total")).to eq(format("%.2f", item.total_deductions))
            expect(all_work.fetch("net")).to eq(format("%.2f", item.net_pay))
            itemized = %w[withholding_tax social_security_tax medicare_tax].sum { |key| BigDecimal(all_work.dig("deductions", key)) } +
              all_work.dig("deductions", "other").sum { |row| BigDecimal(row.fetch("amount")) }
            expect(itemized).to eq(item.total_deductions.to_d)
            expect(worker.fetch("worker_identifier")).not_to match(/\d{3}-?\d{2}-?\d{4}/)
          end
          expect(workers.flat_map { |worker| worker.fetch("payroll_item_ids") } - items.map(&:id)).to be_empty

          # Rebuilding from the same committed data gives the identical snapshot.
          again = CertifiedPayroll::ReportBuilder.new(project: project, week_starting_on: report.week_starting_on).build!
          expect(again.snapshot).to eq(snapshot)
          expect(again.snapshot_sha256).to eq(report.snapshot_sha256)
          # An unchanged rebuild writes nothing: an hour later the row and its timestamps stay as saved, with no audit entry.
          saved = report.reload.attributes.slice("updated_at", "built_at", "snapshot_sha256")
          audits = AuditLog.count
          travel 1.hour
          expect(CertifiedPayroll::Reports.rebuild!(report: report, actor: admin).reload.attributes.slice(*saved.keys)).to eq(saved)
          expect(AuditLog.count).to eq(audits)
        end
      end
    end
  end
end
