# frozen_string_literal: true

require "rails_helper"

# p4.07 (#999): the legacy enum values the migration maps, and the read-only
# audit that counts every one it can't, by table.column, never by value.
RSpec.describe TaxMigration::EnumAudit do
  def snapshot(**changes)
    base = TaxMigrationFixture.build(large_documents: false)
    rows = TaxMigration::Source::TABLES.to_h { |table| [ table, base.source.rows(table) ] }
    changes.each { |table, change| rows[table.to_s] = change.call(rows[table.to_s].map(&:dup)) }
    TaxMigration::MemorySource.new(rows)
  end

  def set(rows, id, values)
    rows.map { |row| row["id"] == id ? row.merge(values) : row }
  end

  it "maps every client filing status the legacy forms stored, padded or mixed-case" do
    {
      "married" => "married_filing_jointly", " Married " => "married_filing_jointly", "married_joint" => "married_filing_jointly",
      "married_separate" => "married_filing_separately", "hoh" => "head_of_household", "HOH" => "head_of_household",
      "widow" => "qualifying_surviving_spouse", "qualifying_widow" => "qualifying_surviving_spouse",
      "qualifying_widower" => "qualifying_surviving_spouse", "single" => "single", "Single" => "single",
      "head_of_household" => "head_of_household", "married_filing_separately" => "married_filing_separately",
      "qualifying_surviving_spouse" => "qualifying_surviving_spouse", "other" => nil, " Other " => nil, "" => nil, nil => nil
    }.each do |legacy, payroll|
      expect(described_class.map("clients", "filing_status", legacy)).to eq(payroll), legacy.inspect
    end
    expect(described_class.map("clients", "filing_status", "separated")).to equal(described_class::UNMAPPED)
    expect(described_class.map("clients", "filing_status", "married_filing_jointly_x")).to equal(described_class::UNMAPPED)
  end

  it "gives a blank value the column's default, and refuses a blank a required column has none for" do
    expect(described_class.map("clients", "client_type", " ")).to eq("individual")
    expect(described_class.map("clients", "notification_preference", nil)).to eq("email")
    expect(described_class.map("operation_templates", "recurrence_type", "")).to eq("monthly")
    expect(described_class.map("tax_returns", "signature_status", nil)).to eq("not_needed")
    expect(described_class.map("tax_returns", "return_type", nil)).to equal(described_class::UNMAPPED)
    expect(described_class.map("intake_submissions", "status", "Needs_Review")).to eq("kept_separate")
    # Payroll statuses that need timestamps or a review the legacy app never had.
    expect(described_class.map("notifications", "status", "read")).to equal(described_class::UNMAPPED)
    expect(described_class.map("intake_submissions", "status", "pending_review")).to equal(described_class::UNMAPPED)
  end

  it "passes the synthetic snapshot, whose legacy values all map" do
    result = described_class.new(source: snapshot).call

    expect(result).to be_ok
    expect(result.to_h).to eq("ok" => true, "columns_checked" => 29, "unmapped" => {})
  end

  it "reports every unmapped column across tables together, as counts only" do
    source = snapshot(
      clients: ->(rows) { set(set(rows, 2, "filing_status" => "Separated"), 4, "filing_status" => "widowed (2019)") },
      tax_returns: ->(rows) { set(rows, 3, "priority" => "ASAP 555-0100") },
      income_sources: ->(rows) { set(set(rows, 1, "source_type" => "k1"), 2, "source_type" => " K1 ") },
      intake_submissions: ->(rows) { set(rows, 1, "status" => "spam") },
      operation_templates: ->(rows) { set(rows, 1, "recurrence_type" => "custom", "recurrence_interval" => nil) },
      notifications: ->(rows) { set(rows, 1, "status" => "queued") },
      workflow_stages: ->(rows) { set(rows, 8, "slug" => "2nd_review") },
      documents: ->(rows) { set(rows, 1, "content_type" => "application/x-msdownload", "filename" => "taxpayer-one.exe") }
    )

    result = described_class.new(source: source).call

    expect(result).not_to be_ok
    expect(result.unmapped).to eq(
      "clients.filing_status" => { "affected_rows" => 2, "distinct_unrecognized_values" => 2 },
      "documents.content_type" => { "affected_rows" => 1, "distinct_unrecognized_values" => 1 },
      "income_sources.source_type" => { "affected_rows" => 2, "distinct_unrecognized_values" => 1 },
      "intake_submissions.status" => { "affected_rows" => 1, "distinct_unrecognized_values" => 1 },
      "notifications.status" => { "affected_rows" => 1, "distinct_unrecognized_values" => 1 },
      "operation_templates.recurrence_interval" => { "affected_rows" => 1, "distinct_unrecognized_values" => 1 },
      "tax_returns.priority" => { "affected_rows" => 1, "distinct_unrecognized_values" => 1 },
      "workflow_stages.slug" => { "affected_rows" => 1, "distinct_unrecognized_values" => 1 }
    )
    json = result.to_h.to_json
    [ "Separated", "widowed", "2019", "ASAP", "555-0100", "k1", "K1", "spam", "queued", "2nd_review", "x-msdownload",
      "taxpayer-one" ].each { |value| expect(json).not_to include(value) }
  end

  it "leaves the internal client to Payroll's own and never reads its legacy enums" do
    source = snapshot(clients: ->(rows) { set(rows, 5, "client_type" => "firm", "notification_preference" => "never") })

    expect(described_class.new(source: source).call).to be_ok
  end
end
