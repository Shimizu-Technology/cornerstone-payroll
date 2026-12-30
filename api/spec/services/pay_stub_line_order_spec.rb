# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

# #1334: a pay stub's deduction lines came out in the database's physical row
# order, which changes whenever a row is rewritten. Paychecks from
# PAYROLL_LINE_ORDER_FROM_ID on read their lines in the order they were written
# (id). Earlier paychecks keep the order their rows load in, exactly as before,
# so their posted stubs and sealed check packages still match.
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
      pay_rate: 20, hours_worked: 80, gross_pay: 1_600, net_pay: 1_200, ytd_gross: 1_600, ytd_net: 1_200, check_number: "1001")
  end
  let(:labels) { [ "Tool loan", "Wage garnishment", "Union dues" ] }
  let(:field_labels) { [ "Credit union", "Parking" ] }

  def threshold(value)
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with(PayrollItem::LINE_ORDER_FROM_ID_ENV).and_return(value)
  end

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
      facts_sha256: generator.employee_payroll_facts_sha256,
      check_digest: CheckPrintRenderFingerprint.for_record(PayrollItem.find(item.id), company: company, check_stock_type: company.check_stock_type),
      check_deductions: CheckGenerator.new(PayrollItem.find(item.id), company: company).render_input_payload
        .fetch("deduction_rows").map(&:first).select { |label| (labels + field_labels).include?(label) }
    }
  end

  def printed_order(lines)
    printed = lines.select { |line| (labels + field_labels).any? { |label| line.start_with?(label) } }
    printed.map { |line| (labels + field_labels).find { |label| line.start_with?(label) } }
  end

  # What main read: the same unordered query its associations ran.
  def loaded_order(table)
    ActiveRecord::Base.connection.select_values("SELECT label FROM #{table} WHERE payroll_item_id = #{item.id}")
  end

  # Force the physical order a table scan gives, so the read cannot be rescued by an index.
  def scan_in_physical_order
    ActiveRecord::Base.connection.execute("SET LOCAL enable_indexscan = off")
    ActiveRecord::Base.connection.execute("SET LOCAL enable_bitmapscan = off")
  end

  # Rewriting a row makes PostgreSQL write a new copy of it elsewhere in the table.
  def rewrite_in_place(klass, labels_in_order)
    labels_in_order.each { |label| klass.find_by!(payroll_item_id: item.id, label: label).touch }
  end

  # Space freed by earlier examples' rolled-back rows is reused, so the order
  # rows were inserted in does not decide where they land. Rewrite rows until a
  # table scan returns both tables out of id order.
  def scramble!
    { PayrollItemDeduction => labels, PayrollItemFieldEntry => field_labels }.each do |klass, in_id_order|
      20.times do
        break unless loaded_order(klass.table_name) == in_id_order

        rewrite_in_place(klass, in_id_order.first(1))
      end
      expect(loaded_order(klass.table_name)).not_to eq(in_id_order)
    end
  end

  it "leaves both associations unordered, as on main" do
    expect(item.payroll_item_deductions.to_sql).not_to include("ORDER BY")
    expect(item.payroll_item_field_entries.to_sql).not_to include("ORDER BY")
  end

  context "with no threshold set (every paycheck ordered)" do
    before { threshold(nil) }

    it "prints deductions and field entries in id order after rows are inserted in reverse" do
      scan_in_physical_order
      write_deductions(labels.reverse)
      write_field_entries(field_labels.reverse)
      scramble!
      reverse_inserted = output

      expect(reverse_inserted[:deductions]).to eq(labels + field_labels)
      expect(printed_order(reverse_inserted[:pdf_lines])).to eq(labels + field_labels)
      expect(reverse_inserted[:check_deductions]).to eq(labels + field_labels)
    end

    it "gives the same stub, PDF text, check and fingerprints however the rows sit in the table" do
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

  context "with the threshold above the paycheck (a paycheck saved before the deploy)" do
    before { threshold((item.id + 1).to_s) }

    it "prints lines in the order they load, exactly as main read them" do
      scan_in_physical_order
      write_deductions(labels.reverse)
      write_field_entries(field_labels.reverse)
      scramble!
      legacy = output

      loaded = loaded_order("payroll_item_deductions") + loaded_order("payroll_item_field_entries")
      expect(legacy[:deductions]).to eq(loaded)
      expect(printed_order(legacy[:pdf_lines])).to eq(loaded)
      expect(legacy[:check_deductions]).to eq(loaded)
    end

    it "keeps main's stub, fingerprints and check digest for a reordered paycheck" do
      scan_in_physical_order
      write_deductions(labels)
      write_field_entries(field_labels)
      scramble!
      loaded = loaded_order("payroll_item_deductions") + loaded_order("payroll_item_field_entries")
      legacy = output

      threshold(nil)
      ordered = output
      threshold((item.id + 1).to_s)

      # Main iterated the associations as loaded, with nothing sorting them.
      allow_any_instance_of(PayrollItem).to receive(:ordered_lines) { |_item, rows| rows.to_a }
      as_main = output

      expect(legacy).to eq(as_main)
      expect(legacy[:deductions]).to eq(loaded)
      # The reorder is real: an ordered read of the same rows changes every digest.
      expect(ordered[:deductions]).to eq(labels + field_labels)
      expect(ordered.values_at(:fingerprint, :facts_sha256, :check_digest)).to all(satisfy { |digest| !legacy.values.include?(digest) })
    end
  end

  context "with the threshold at the paycheck (the first paycheck after the deploy)" do
    before { threshold(item.id.to_s) }

    it "prints lines in id order" do
      scan_in_physical_order
      write_deductions(labels.reverse)
      write_field_entries(field_labels.reverse)
      scramble!
      ordered = output

      expect(ordered[:deductions]).to eq(labels + field_labels)
      expect(printed_order(ordered[:pdf_lines])).to eq(labels + field_labels)
      expect(ordered[:check_deductions]).to eq(labels + field_labels)
    end
  end

  # Taxable additions print under earnings; non-taxable ones under other pay.
  context "with addition fields" do
    let(:additions) { { "Shift bonus" => "taxable_addition", "Spot bonus" => "taxable_addition",
      "Meal allowance" => "non_taxable_addition", "Tool allowance" => "non_taxable_addition" } }

    def write_additions(insertion_order)
      insertion_order.each do |label|
        index = additions.keys.index(label)
        definition = create(:payroll_field_definition, company: company, name: label, kind: "addition",
          tax_treatment: additions.fetch(label), category: "other")
        PayrollItemFieldEntry.create!(id: 910_000 + index, payroll_item: item, payroll_field_definition: definition,
          label: label, amount: 20 + index, kind: "addition", tax_treatment: additions.fetch(label), category: "other")
      end
    end

    def addition_output
      statement = PayStubGenerator.new(PayrollItem.find(item.id), employee_copy: true).statement
      { earnings: statement.fetch(:earnings).map { |row| row.fetch(:label) } & additions.keys,
        other_pay: statement.fetch(:other_pay).map { |row| row.fetch(:label) } & additions.keys }
    end

    # Both the earnings pair and the other-pay pair must load out of id order.
    def scramble_additions!
      pairs = [ additions.keys.first(2), additions.keys.last(2) ]
      in_id_order = -> { pairs.select { |pair| loaded_order("payroll_item_field_entries") & pair == pair } }
      20.times do
        break if in_id_order.call.empty?

        in_id_order.call.each { |pair| rewrite_in_place(PayrollItemFieldEntry, pair.first(1)) }
      end
      expect(in_id_order.call).to be_empty
    end

    before do
      scan_in_physical_order
      write_additions(additions.keys.reverse)
      scramble_additions!
      # Gross that foots with the taxable fields prints itemized earnings rows.
      item.update_columns(gross_pay: 1_641, ytd_gross: 1_641)
    end

    it "prints them in id order from the threshold on" do
      threshold(item.id.to_s)

      expect(addition_output).to eq(earnings: additions.keys.first(2), other_pay: additions.keys.last(2))
      expect(PayrollItem.find(item.id).payroll_field_entries_for_calculation.map(&:label)).to eq(additions.keys)
    end

    it "prints them in loaded order before the threshold" do
      threshold((item.id + 1).to_s)
      loaded = loaded_order("payroll_item_field_entries")

      expect(addition_output).to eq(earnings: loaded & additions.keys.first(2), other_pay: loaded & additions.keys.last(2))
      expect(PayrollItem.find(item.id).payroll_field_entries_for_calculation.map(&:label)).to eq(loaded)
    end
  end

  describe "PAYROLL_LINE_ORDER_FROM_ID" do
    it "reads unset as 0, so every paycheck is ordered" do
      threshold(nil)
      expect(PayrollItem.line_order_from_id).to eq(0)
      expect(PayrollItem.new(id: 1)).to be_deterministic_line_order
    end

    it "orders a paycheck at or after the threshold and an unsaved one" do
      threshold("500")
      expect(PayrollItem.line_order_from_id).to eq(500)
      expect(PayrollItem.new(id: 499)).not_to be_deterministic_line_order
      expect(PayrollItem.new(id: 500)).to be_deterministic_line_order
      expect(PayrollItem.new).to be_deterministic_line_order
    end

    [ "", " ", "0", "-5", "12x", " 12", "12 ", "1.5", "0x10", "1e3", "١٢" ].each do |raw|
      it "fails closed to the loaded order for #{raw.inspect} and logs it once" do
        threshold(raw)
        PayrollItem.instance_variable_set(:@malformed_line_order_from_id, nil)
        allow(Rails.logger).to receive(:warn)

        expect(PayrollItem.line_order_from_id).to be_nil
        expect(PayrollItem.new(id: 10**12)).not_to be_deterministic_line_order
        expect(PayrollItem.new).not_to be_deterministic_line_order
        rows = [ PayrollItemDeduction.new(id: 3), PayrollItemDeduction.new(id: 1) ]
        expect(PayrollItem.new(id: 10**12).ordered_lines(rows)).to eq(rows)

        expect(Rails.logger).to have_received(:warn).with(/PAYROLL_LINE_ORDER_FROM_ID=.*not a positive integer/).once
      end
    end

    it "puts unsaved rows after saved ones, in the order they were built" do
      threshold(nil)
      built_first = PayrollItemDeduction.new(label: "first")
      built_second = PayrollItemDeduction.new(label: "second")
      rows = [ built_first, PayrollItemDeduction.new(id: 9), built_second, PayrollItemDeduction.new(id: 2) ]

      expect(PayrollItem.new.ordered_lines(rows).map { |row| row.id || row.label }).to eq([ 2, 9, "first", "second" ])
    end
  end
end
