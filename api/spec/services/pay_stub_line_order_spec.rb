# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

# #1334: a pay stub's deduction lines came out in the database's physical row
# order, which changes whenever a row is rewritten. Lines now read back in the
# order they were written (id), so a stub, its fingerprint and the statement
# rows never depend on where PostgreSQL happens to keep a row.
RSpec.describe "Pay stub line order" do
  include ActiveSupport::Testing::TimeHelpers

  # The PDF footer prints the minute it was generated.
  around { |example| travel_to(Time.utc(2026, 4, 20, 2)) { example.run } }

  let(:company) { create(:company, name: "Stub Company") }
  let(:employee) { create(:employee, company: company, first_name: "Pat", last_name: "Stub", employment_type: "hourly", pay_rate: 20) }
  let(:pay_period) do
    create(:pay_period, :committed, company: company,
      start_date: Date.new(2026, 4, 1), end_date: Date.new(2026, 4, 14), pay_date: Date.new(2026, 4, 15))
  end
  let(:item) do
    create(:payroll_item, pay_period: pay_period, company: company, employee: employee, employment_type: "hourly",
      pay_rate: 20, hours_worked: 80, gross_pay: 1_600, net_pay: 1_200, ytd_gross: 1_600, ytd_net: 1_200)
  end
  let(:labels) { [ "Tool loan", "Wage garnishment", "Union dues" ] }
  let(:field_labels) { [ "Credit union", "Parking" ] }

  # Rows land in the table in the given order, but carry ids in `labels` order.
  def write_deductions(insertion_order)
    insertion_order.each do |label|
      type = company.deduction_types.find_or_create_by!(name: label) { |t| t.category = "post_tax" }
      PayrollItemDeduction.create!(id: 900_000 + labels.index(label), payroll_item: item, deduction_type: type,
        label: label, category: "post_tax", amount: 10 + labels.index(label))
    end
  end

  def write_field_entries(insertion_order)
    insertion_order.each do |label|
      definition = company.payroll_field_definitions.find_by(name: label) ||
        create(:payroll_field_definition, company: company, name: label, kind: "deduction",
          tax_treatment: "post_tax_deduction", category: "other")
      PayrollItemFieldEntry.create!(id: 900_000 + field_labels.index(label), payroll_item: item,
        payroll_field_definition: definition, label: label, amount: 5 + field_labels.index(label), kind: "deduction",
        tax_treatment: "post_tax_deduction", category: "other")
    end
  end

  # What a customer sees and what the digests cover, read through a fresh load.
  def output
    generator = PayStubGenerator.new(PayrollItem.find(item.id), employee_copy: true)
    pdf = generator.generate
    {
      deductions: generator.statement.fetch(:deductions).map { |row| row.fetch(:label) },
      pdf_lines: PDF::Reader.new(StringIO.new(pdf)).pages.map(&:text).join("\n").lines.map { |line| line.squish }.reject(&:empty?),
      fingerprint: generator.send(:employee_payroll_fingerprint),
      facts_sha256: generator.employee_payroll_facts_sha256
    }
  end

  # Force the physical order a table scan gives, so the read cannot be rescued by an index.
  def scan_in_physical_order
    ActiveRecord::Base.connection.execute("SET LOCAL enable_indexscan = off")
    ActiveRecord::Base.connection.execute("SET LOCAL enable_bitmapscan = off")
  end

  # Rewriting a row makes PostgreSQL write a new copy of it after the others.
  def rewrite_in_place(klass, labels_in_order)
    labels_in_order.each { |label| klass.find_by!(payroll_item_id: item.id, label: label).touch }
  end

  it "reads both associations in id order" do
    expect(item.payroll_item_deductions.to_sql).to match(/ORDER BY "payroll_item_deductions"."id" ASC\z/)
    expect(item.payroll_item_field_entries.to_sql).to match(/ORDER BY "payroll_item_field_entries"."id" ASC\z/)
    expect(PayrollItem.where(id: item.id).includes(:payroll_item_deductions).first.association(:payroll_item_deductions).scope.to_sql)
      .to include('ORDER BY "payroll_item_deductions"."id" ASC')
  end

  it "prints deductions and field entries in id order after rows are inserted in reverse" do
    scan_in_physical_order
    write_deductions(labels.reverse)
    write_field_entries(field_labels.reverse)
    reverse_inserted = output

    expect(reverse_inserted[:deductions]).to eq(labels + field_labels)
    printed = reverse_inserted[:pdf_lines].select { |line| (labels + field_labels).any? { |label| line.start_with?(label) } }
    expect(printed.map { |line| (labels + field_labels).find { |label| line.start_with?(label) } }).to eq(labels + field_labels)
  end

  it "gives the same stub, PDF text and fingerprints however the rows sit in the table" do
    scan_in_physical_order
    write_deductions(labels)
    write_field_entries(field_labels)
    in_order = output

    rewrite_in_place(PayrollItemDeduction, labels)
    rewrite_in_place(PayrollItemFieldEntry, field_labels)
    rewrite_in_place(PayrollItemDeduction, labels.first(1))
    rewrite_in_place(PayrollItemFieldEntry, field_labels.first(1))
    rewritten = output

    PayrollItemDeduction.where(payroll_item_id: item.id).delete_all
    PayrollItemFieldEntry.where(payroll_item_id: item.id).delete_all
    write_deductions(labels.reverse)
    write_field_entries(field_labels.reverse)
    reinserted = output

    expect(in_order[:deductions]).to eq(labels + field_labels)
    expect(rewritten).to eq(in_order)
    expect(reinserted).to eq(in_order)
  end
end
