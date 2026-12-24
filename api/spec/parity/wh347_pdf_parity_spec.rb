# frozen_string_literal: true

require_relative "parity_helper"

# CP-1.6: the WH-347 PDF renders a certified payroll report's frozen
# calculation_snapshot and never recomputes pay. This ties every figure it
# prints to the snapshot it was rendered from, and the all-work columns
# (7B, 8, 9) to the committed paycheck (PayrollItem) the snapshot froze.
RSpec.describe "WH-347 PDF figures parity (CertifiedPayroll::Wh347Pdf)" do
  include ActiveSupport::Testing::TimeHelpers
  include Parity::CanonicalSchema

  GOLDEN = Rails.root.join("spec/fixtures/certified_payroll/golden")

  let(:extractor) { Parity::Extractors::Wh347PdfExtractor.new }

  def build_reports(name, week_starting_on:)
    input = YAML.safe_load_file(GOLDEN.join(name, "input.yml"))
    built = build_certified_golden_case(input)
    admin, employee = built.values_at(:admin, :employee)
    built.fetch(:runs).each do |key, run|
      certified_calculate!(run, employee, **built.fetch(:worksheets).fetch(key))
      certified_commit!(run, admin)
    end
    reports = built.fetch(:projects).values.map do |project|
      CertifiedPayroll::Reports.build!(project: project.reload, week_starting_on: week_starting_on, final_report: false, actor: admin)
    end
    [ reports, built ]
  end

  def snapshot_rows(report)
    workers = report.calculation_snapshot.fetch("workers").index_by { |worker| worker.fetch("employee_id") }
    seen = Set.new
    report.calculation_snapshot.fetch("rows").map do |row|
      worker = workers.fetch(row.fetch("employee_id"))
      values = {
        entry_number: row.fetch("entry_number").to_s, worker_identifier: worker.fetch("worker_identifier"),
        st_hours: hours(row.fetch("st_hours")), ot_hours: hours(row.fetch("ot_hours")),
        st_rate: money(row.fetch("basic_rate_display")), ot_rate: money(row.fetch("ot_rate_display")),
        fringe_credit: money(row.fetch("fringe_credit_total")), cash_in_lieu: money(row.fetch("cash_in_lieu_total")),
        project_gross: money(row.fetch("project_gross"))
      }
      all_work = seen.add?(row.fetch("employee_id")) ? worker.fetch("all_work") : nil
      values.merge(snapshot_all_work(all_work))
    end
  end

  def snapshot_all_work(all_work)
    return { all_work_gross: nil, withholding: nil, fica: nil, other: nil, total_deductions: nil, net: nil } unless all_work

    deductions = all_work.fetch("deductions")
    {
      all_work_gross: money(all_work.fetch("gross")), withholding: money(deductions.fetch("withholding_tax")),
      fica: money(deductions.fetch("social_security_tax")) + money(deductions.fetch("medicare_tax")),
      other: Array(deductions.fetch("other")).sum(BigDecimal("0")) { |item| money(item.fetch("amount")) },
      total_deductions: money(deductions.fetch("total")), net: money(all_work.fetch("net"))
    }
  end

  def paycheck(run, employee)
    item = PayrollItem.find_by!(pay_period_id: run.id, employee_id: employee.id)
    withholding = item.withholding_tax.to_d + item.additional_withholding.to_d
    fica = item.social_security_tax.to_d + item.medicare_tax.to_d
    {
      all_work_gross: money(item.gross_pay), withholding: money(withholding), fica: money(fica),
      other: money(item.total_deductions.to_d - withholding - fica),
      total_deductions: money(item.total_deductions), net: money(item.net_pay)
    }
  end

  ROW_FIGURES = %i[entry_number worker_identifier st_hours ot_hours st_rate ot_rate fringe_credit cash_in_lieu project_gross].freeze
  # Blank on the form (and empty in the snapshot) when a row has no overtime, fringe credit or cash in lieu.
  OPTIONAL_ROW_FIGURES = %i[ot_rate fringe_credit cash_in_lieu].freeze
  ALL_WORK_FIGURES = %i[all_work_gross withholding fica other total_deductions net].freeze

  def assert_report_parity!(report, run:, employee:, fixture:)
    pdf = extractor.extract(CertifiedPayroll::Wh347Pdf.new(report: report).generate)
    snapshot = snapshot_rows(report)
    expect(pdf.fetch(:rows).length).to eq(snapshot.length)
    expect(pdf.fetch(:payroll_sheets)).to eq((snapshot.length / 8.0).ceil)

    pdf.fetch(:rows).zip(snapshot).each_with_index do |(printed, frozen), index|
      assert_parity_table!(fixture: :"#{fixture}_row#{index + 1}", views: { wh347_pdf: printed, snapshot: frozen },
        figures: ROW_FIGURES + ALL_WORK_FIGURES, allow_nil_figures: OPTIONAL_ROW_FIGURES + ALL_WORK_FIGURES)
    end

    # 7B, 8 and 9 print once, on the worker's first row, and are the whole committed paycheck.
    first_row = pdf.fetch(:rows).first
    assert_parity_table!(fixture: :"#{fixture}_paycheck", views: { wh347_pdf: first_row, paycheck: paycheck(run, employee) },
      figures: ALL_WORK_FIGURES)
    expect(pdf.fetch(:rows).drop(1).map { |row| row.values_at(*ALL_WORK_FIGURES) }).to all(all(be_nil))
    pdf
  end

  it "prints J2's split-trade rows and its one paycheck exactly as the snapshot and the committed paycheck hold them" do
    travel_to(Time.find_zone("Pacific/Guam").parse("2026-07-01 09:00")) do
      reports, built = build_reports("j2_split_trades_private_ot", week_starting_on: "2026-06-07")
      run = built.fetch(:runs).values.sole
      pdf = assert_report_parity!(reports.sole, run: run, employee: built.fetch(:employee), fixture: :j2)
      expect(pdf.fetch(:rows).length).to eq(2)
      # The rows' project gross is this project's share; with private work the paycheck is larger.
      expect(pdf.fetch(:rows).sum { |row| row.fetch(:project_gross) }).to be < pdf.fetch(:rows).first.fetch(:all_work_gross)
    end
  end

  it "prints the same whole paycheck on each covered project's report, with each project's own rows" do
    travel_to(Time.find_zone("Pacific/Guam").parse("2026-07-01 09:00")) do
      reports, built = build_reports("two_covered_projects_same_week", week_starting_on: "2026-06-07")
      run = built.fetch(:runs).fetch("A")
      pdfs = reports.map { |report| assert_report_parity!(report, run: run, employee: built.fetch(:employee), fixture: :"two_projects_#{report.project.code}") }
      expect(pdfs.map { |pdf| pdf.fetch(:rows).first.values_at(*ALL_WORK_FIGURES) }.uniq.length).to eq(1)
      project_gross = pdfs.sum { |pdf| pdf.fetch(:rows).sum { |row| row.fetch(:project_gross) } }
      expect(project_gross).to be <= pdfs.first.fetch(:rows).first.fetch(:all_work_gross)
    end
  end
end
