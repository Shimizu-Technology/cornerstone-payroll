# frozen_string_literal: true

require "rails_helper"
require "rake"

# #1334 rollout gate. Lines on a paycheck whose rows sit out of id order print
# in a new order after the deploy, and so do the YTD rows of every later
# paycheck that adds it up. The gate lists both, and stops the deploy when a
# posted stub or an unprinted, packaged check depends on either.
RSpec.describe "payroll:line_order_rollout_check" do
  let(:company) { create(:company) }
  let(:employee) { create(:employee, company: company) }
  let(:user) { create(:user, company: company) }

  def period(pay_date)
    create(:pay_period, :committed, company: company, start_date: pay_date - 14, end_date: pay_date - 1, pay_date: pay_date)
  end

  def paycheck(pay_period, employee: self.employee, **attributes)
    create(:payroll_item, pay_period: pay_period, company: company, employee: employee, **attributes)
  end

  def field_entries(item, labels)
    labels.map do |label|
      definition = create(:payroll_field_definition, company: company, name: label, kind: "deduction",
        tax_treatment: "post_tax_deduction", category: "other")
      PayrollItemFieldEntry.create!(payroll_item: item, payroll_field_definition: definition, label: label, amount: 5,
        kind: "deduction", tax_treatment: "post_tax_deduction", category: "other")
    end
  end

  # PostgreSQL writes an updated row as a new copy after the others, so the
  # first-written entry now comes last in physical (ctid) order.
  def rewrite(record)
    record.update_columns(updated_at: record.updated_at + 1.second)
  end

  def prepared_package(item, status: "prepared")
    item.update_columns(check_number: "5001")
    item.update_columns(check_prepared_at: Time.current, check_prepared_source_updated_at: item.updated_at) if status == "prepared"
    CheckPrintRun.create!(company: company, pay_period: item.pay_period, created_by: user, status: status,
      check_stock_type: company.check_stock_type, starting_slot: 1, selected_count: 1,
      manifest: [ { "key" => "payroll_item:#{item.id}", "source_type" => "payroll_item", "source_id" => item.id,
                    "check_number" => item.check_number, "amount" => item.net_pay.to_s } ],
      storage_key: "check-print-runs/line-order-#{item.id}.pdf", filename: "line-order.pdf",
      sha256: "a" * 64, byte_size: 100, generated_at: Time.current)
  end

  def report
    PayrollLineOrderRolloutCheck.new.run
  end

  def entry(report, item)
    report[:items].find { |row| row[:payroll_item_id] == item.id }
  end

  let(:april) { period(Date.new(2026, 4, 15)) }
  let!(:earlier) { paycheck(april) }
  let!(:entries) { field_entries(earlier, [ "Credit union", "Parking" ]) }

  it "is clean when every row sits in id order" do
    prepared_package(paycheck(period(Date.new(2026, 4, 30))))

    expect(report).to include(clean: true, transaction_read_only: true)
    expect(report[:counts]).to include(reordered: 0, ytd_dependent: 0, blocking: 0)
  end

  # Codex round 2, finding 3: the earlier paycheck has no package, but a later
  # prepared check's YTD rows add its reordered field entries up.
  it "flags a later prepared check whose YTD rows depend on reordered field entries on an earlier paycheck" do
    later = paycheck(period(Date.new(2026, 4, 30)))
    run = prepared_package(later)
    rewrite(entries.first)

    result = report
    expect(result[:clean]).to be(false)
    expect(result[:ids]).to include(reordered: [ earlier.id ], ytd_dependent: [ later.id ], blocking: [ later.id ])
    expect(entry(result, earlier)).to include(reordered: [ "field_entries" ], blocking: false)
    expect(entry(result, later)).to include(reordered: [], ytd_depends_on: [ earlier.id ], blocking: true,
      check: { printed: false, prepared: true, packages: [ { check_print_run_id: run.id, status: "prepared" } ], blocking: true })
    expect(entry(result, later)[:recommendation]).to start_with("Stop:")
  end

  it "flags an unprinted check in a generated package that is not marked prepared" do
    later = paycheck(period(Date.new(2026, 4, 30)))
    run = prepared_package(later, status: "generated")
    rewrite(entries.first)

    expect(entry(report, later)).to include(blocking: true,
      check: { printed: false, prepared: false, packages: [ { check_print_run_id: run.id, status: "generated" } ], blocking: true })
  end

  it "covers same-day periods by id, and skips earlier paychecks, other employees and other years" do
    rewrite(entries.first)
    same_day_later = paycheck(period(april.pay_date))
    before = paycheck(period(Date.new(2026, 3, 31)))
    colleague = paycheck(period(Date.new(2026, 5, 15)), employee: create(:employee, company: company))
    next_year = paycheck(period(Date.new(2027, 1, 15)))

    dependents = report[:ids][:ytd_dependent]
    expect(dependents).to include(same_day_later.id)
    expect(dependents).not_to include(before.id, colleague.id, next_year.id, earlier.id)
  end

  it "flags reordered deductions and a posted stub with a stored fingerprint" do
    deductions = [ "Union dues", "Tool loan" ].map do |label|
      type = company.deduction_types.create!(name: label, category: "post_tax")
      PayrollItemDeduction.create!(payroll_item: earlier, deduction_type: type, label: label, category: "post_tax", amount: 10)
    end
    rewrite(deductions.first)
    document = EmployeeDocument.create!(company: company, payroll_item: earlier, status: "posted", revision: 1,
      storage_key: "employee_documents/line-order.pdf", sha256: "a" * 64, posted_at: Time.current, payroll_facts_sha256: "b" * 64)

    result = report
    expect(result[:clean]).to be(false)
    expect(entry(result, earlier)).to include(reordered: [ "deductions" ], posted_stub_document_ids: [ document.id ], blocking: true)
    expect(result[:counts]).to include(posted_stubs: 1)
  end

  it "lists a printed, undelivered check without blocking, and matches delivery on the current check number" do
    rewrite(entries.first)
    printed = paycheck(period(Date.new(2026, 5, 15)), check_number: "6001", check_printed_at: Time.current)
    renumbered = paycheck(period(Date.new(2026, 5, 31)), check_number: "6003", check_printed_at: Time.current)
    create(:check_event, payroll_item: renumbered, user: user, event_type: "delivered", check_number: "6002",
      effective_on: Date.current)
    delivered = paycheck(period(Date.new(2026, 6, 15)), check_number: "6004", check_printed_at: Time.current)
    create(:check_event, payroll_item: delivered, user: user, event_type: "delivered", check_number: "6004",
      effective_on: Date.current)

    result = report
    expect(result[:clean]).to be(true)
    expect(result[:ids][:undelivered_check_payroll_item_ids]).to contain_exactly(printed.id, renumbered.id)
    expect(entry(result, printed)[:check]).to include(printed: true, blocking: false)
    expect(entry(result, printed)[:recommendation]).to start_with("No action: printed")
  end

  it "exits 1 from the rake task when anything blocks, and writes nothing" do
    load Rails.root.join("lib/tasks/payroll_line_order.rake")
    Rake::Task.define_task(:environment)
    prepared_package(paycheck(period(Date.new(2026, 4, 30))))
    rewrite(entries.first)

    counts = -> { [ CheckPrintRun.count, EmployeeDocument.count, PayrollItemFieldEntry.count ] }
    before = counts.call

    expect do
      expect { Rake::Task["payroll:line_order_rollout_check"].invoke }.to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }
    end.to output(/"clean": false/).to_stdout
    expect(counts.call).to eq(before)
  ensure
    Rake::Task["payroll:line_order_rollout_check"].reenable if Rake::Task.task_defined?("payroll:line_order_rollout_check")
  end
end
