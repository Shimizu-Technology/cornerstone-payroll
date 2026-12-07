# frozen_string_literal: true

require "rails_helper"
require "csv"
require "pdf/reader"

# The CSV and PDF read only the WorkSummary payload, so these build one by hand.
RSpec.describe "Timekeeping::WorkSummary exports" do
  def payload(clients: [], worker: "Ana Cruz", total: 0, notes: [ "A note" ])
    status_keys = %w[approved pending needs_correction denied]
    zero = { "minutes" => 0, "hours" => "0.00" }
    {
      "worker" => { "name" => worker, "kind" => "employee" },
      "company" => { "name" => "Harbor Summary Demo", "demo" => true },
      "period" => { "key" => "2026-11-16..2026-11-29", "start_date" => "2026-11-16", "end_date" => "2026-11-29",
                    "label" => "Nov 16 – Nov 29, 2026", "source" => "pay_run", "source_label" => "Pay period", "current" => false },
      "statuses" => status_keys.map { |key| { "key" => key, "label" => Timekeeping::WorkSummary::STATUS_LABELS.fetch(key) } },
      "sources" => [ { "key" => "clock", "label" => "Clock sessions" }, { "key" => "day_log", "label" => "Log my day" } ],
      "clients" => clients,
      "totals" => { "minutes" => total, "hours" => Timekeeping::WorkSummary.hours(total),
                    "by_status" => status_keys.index_with { |key| key == "pending" ? { "minutes" => total, "hours" => Timekeeping::WorkSummary.hours(total) } : zero },
                    "by_source" => { "clock" => zero, "day_log" => zero } },
      "notes" => notes,
      "generated_at" => "2026-12-08T09:00:00+10:00"
    }
  end

  def client_row(client, category: "Bookkeeping", task: "Reconciliation", minutes: 90)
    by_status = %w[approved pending needs_correction denied].index_with do |key|
      key == "pending" ? { "minutes" => minutes, "hours" => Timekeeping::WorkSummary.hours(minutes) } : { "minutes" => 0, "hours" => "0.00" }
    end
    { "name" => client, "categories" => [ { "name" => category, "tasks" => [
      { "name" => task, "minutes" => minutes, "hours" => Timekeeping::WorkSummary.hours(minutes), "by_status" => by_status }
    ] } ] }
  end

  def pdf_text(bytes)
    PDF::Reader.new(StringIO.new(bytes)).pages.map(&:text).join("\n").gsub(/\s+/, " ")
  end

  describe Timekeeping::WorkSummary::CsvExport do
    it "neutralizes a formula behind leading spaces, newlines, tabs, returns and control characters" do
      names = [ " =HYPERLINK(\"http://x\")", "\n+1+1", "\t=1+1", "\r@SUM(1,1)", "\v-2+3", "\u0000=1", "=1+1", "  \t @x", "-1" ]
      csv = CSV.parse(described_class.new(payload(clients: names.map { |name| client_row(name) }, total: 90 * names.size)).generate)
      cells = csv.drop_while { |row| row.first != "Client" }.drop(1).take(names.size).map(&:first)

      expect(cells).to eq(names.map { |name| "'#{name}" })
      csv.flatten.compact.each { |cell| expect(cell.sub(/\A[\s\p{Cntrl}]+/, "")).not_to start_with("=", "+", "-", "@") unless cell.start_with?("'") }
    end

    it "leaves ordinary names alone" do
      cells = CSV.parse(described_class.new(payload(clients: [ client_row("Alpha Co") ], total: 90)).generate)
      expect(cells.find { |row| row.first == "Alpha Co" }.first(3)).to eq([ "Alpha Co", "Bookkeeping", "Reconciliation" ])
    end

    it "writes a header, a zero total and the notes for an empty period" do
      csv = CSV.parse(described_class.new(payload).generate)
      expect(csv.find { |row| row.first == "Total" }[3..]).to eq([ "0", "0.00", "0.00", "0.00", "0.00", "0.00" ])
      expect(csv.index { |row| row.first == "Client" }).to be_present
      expect(csv.flatten.compact).to include("A note")
    end
  end

  describe Timekeeping::WorkSummary::Pdf do
    it "prints names in other scripts and very long names without losing the totals" do
      long = "Extraordinarily#{'Long' * 40} Client Name"
      rows = [ client_row("Ñandú café 田中 Ångström", category: "Dépenses", task: "Révision"), client_row(long, category: "C#{'ategory' * 20}", task: "T#{'ask' * 40}") ]
      text = pdf_text(described_class.new(payload(clients: rows, total: 180)).generate)

      expect(text).to include("Work summary", "Harbor Summary Demo", "Total hours 3.00")
      expect(text).to match(/Total 3\.00 0\.00 3\.00 0\.00 0\.00/)
      expect(text).to include("Extraordinarily")
    end

    it "says nothing was recorded for an empty period" do
      bytes = described_class.new(payload).generate
      expect(bytes).to start_with("%PDF")
      expect(pdf_text(bytes)).to include("No hours recorded in this period.", "Total hours 0.00")
    end
  end
end
