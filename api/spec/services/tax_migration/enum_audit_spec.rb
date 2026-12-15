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

  it "checks every enum and refused value across the migrated tables, and passes the synthetic snapshot" do
    expect(described_class.columns).to eq(%w[
      client_operation_assignments.assignment_status client_operation_assignments.cadence_interval
      client_operation_assignments.cadence_type clients.bank_account_number clients.bank_account_type
      clients.bank_routing_number clients.business_name clients.client_type clients.filing_status
      clients.notification_preference daily_tasks.priority documents.content_type income_sources.source_type
      intake_submissions.status notifications.status operation_cycles.generation_mode operation_cycles.status
      operation_tasks.status operation_template_tasks.due_offset_value operation_templates.category
      operation_templates.recurrence_interval operation_templates.recurrence_type tax_returns.filing_status
      tax_returns.jurisdiction tax_returns.payment_status tax_returns.priority tax_returns.return_type tax_returns.signature_status
      tax_returns.source tax_returns.tax_outcome_amount_cents tax_returns.tax_outcome_status transmittals.status
      users.employment_status users.role workflow_events.event_type workflow_stages.slug
    ])
    result = described_class.new(source: snapshot).call

    expect(result).to be_ok
    expect(result.to_h).to eq("ok" => true, "columns_checked" => 36, "unmapped" => {})
  end

  def offset(value, unit, from)
    described_class.due_offset("due_offset_value" => value, "due_offset_unit" => unit, "due_offset_from" => from)
  end

  it "turns a legacy offset in hours into the Guam calendar days its UTC due time lands on" do
    expected = { 1 => 0, 13 => 0, 14 => 1, 23 => 1, 24 => 1, 38 => 2, 60 => 2 }
    { "cycle_start" => "period_start", "cycle_end" => "period_end" }.each do |legacy, payroll|
      expected.each do |hours, days|
        expect(offset(hours, "hours", legacy)).to eq([ days, "days", payroll ]), "#{hours} hours from #{legacy}"
        # The legacy app's own arithmetic (Date + hours in its UTC zone), read as a Guam date.
        [ Date.new(2026, 1, 31), Date.new(2026, 7, 1), Date.new(2026, 12, 31) ].each do |anchor|
          legacy_due = Time.use_zone("UTC") { anchor + hours.hours }
          expect(PayrollBusinessClock.date_for(legacy_due) - anchor).to eq(days)
        end
      end
    end
    expect(offset(5, " Days", "Cycle_End")).to eq([ 5, "days", "period_end" ])
  end

  it "refuses a complete due offset Payroll can't hold, and leaves an incomplete one to be dropped" do
    expect(offset(0, "days", "cycle_start")).to eq([ 0, "days", "period_start" ])
    expect(offset(0, "hours", "cycle_end")).to eq([ 0, "days", "period_end" ])
    expect(offset(366, "days", "cycle_start")).to eq([ 366, "days", "period_start" ])
    expect(offset(8_797, "hours", "cycle_end")).to eq([ 366, "days", "period_end" ])
    [ [ 367, "days", "cycle_start" ], [ 8_808, "hours", "cycle_end" ], [ -1, "days", "cycle_start" ],
      [ -1, "hours", "cycle_end" ], [ -367, "days", "cycle_end" ], [ 3, "weeks", "cycle_end" ],
      [ 3, "days", "pay_date" ] ].each do |value, unit, from|
      expect(offset(value, unit, from)).to equal(described_class::UNMAPPED), [ value, unit, from ].inspect
    end
    expect(offset(nil, "days", "cycle_end")).to be_nil
    expect(offset(5, nil, nil)).to be_nil

    source = snapshot(operation_template_tasks: lambda do |rows|
      set(set(rows, 1, "due_offset_value" => 367), 2, "due_offset_value" => 8_808, "due_offset_unit" => "hours")
    end)
    expect(described_class.new(source: source).call.unmapped)
      .to eq("operation_template_tasks.due_offset_value" => { "affected_rows" => 2, "distinct_unrecognized_values" => 2 })
  end

  it "reports values Payroll refuses only together with another column, by count, never guessing one" do
    source = snapshot(
      # Direct deposit without its account type or numbers; a business without a business name.
      clients: lambda do |rows|
        rows = set(rows, 1, "bank_account_type" => " ", "bank_routing_number_encrypted" => nil)
        rows = set(rows, 2, "bank_account_number_encrypted" => "")
        set(rows, 3, "business_name" => "  ")
      end,
      # An amount on a return with no refund or tax due.
      tax_returns: ->(rows) { set(set(rows, 6, "tax_outcome_amount_cents" => 4_200), 3, "tax_outcome_status" => " Unknown", "tax_outcome_amount_cents" => 1) },
      # LegacyUsers binds staff only on exact legacy values.
      users: ->(rows) { set(set(rows, 1, "role" => " Admin"), 2, "employment_status" => "on_leave") }
    )

    expect(described_class.new(source: source).call.unmapped).to eq(
      "clients.bank_account_number" => { "affected_rows" => 1, "distinct_unrecognized_values" => 1 },
      "clients.bank_account_type" => { "affected_rows" => 1, "distinct_unrecognized_values" => 1 },
      "clients.bank_routing_number" => { "affected_rows" => 1, "distinct_unrecognized_values" => 1 },
      "clients.business_name" => { "affected_rows" => 1, "distinct_unrecognized_values" => 1 },
      "tax_returns.tax_outcome_amount_cents" => { "affected_rows" => 2, "distinct_unrecognized_values" => 2 },
      "users.employment_status" => { "affected_rows" => 1, "distinct_unrecognized_values" => 1 },
      "users.role" => { "affected_rows" => 1, "distinct_unrecognized_values" => 1 }
    )
  end

  it "reports a column a rule and a check share once, with both kinds of failure" do
    source = snapshot(clients: ->(rows) { set(set(rows, 1, "bank_account_type" => "brokerage"), 2, "bank_account_type" => nil) })

    expect(described_class.new(source: source).call.unmapped)
      .to eq("clients.bank_account_type" => { "affected_rows" => 2, "distinct_unrecognized_values" => 2 })
  end

  it "reads a stage slug as TaxWorkflowStage stores it, still refusing one Payroll can't hold" do
    ok = snapshot(workflow_stages: ->(rows) { set(rows, 8, "slug" => " Waiting_On_IRS ") })
    expect(described_class.new(source: ok).call).to be_ok

    [ "2nd_review", "review-queue", "a" * 61, " " ].each do |slug|
      source = snapshot(workflow_stages: ->(rows) { set(rows, 8, "slug" => slug) })
      expect(described_class.new(source: source).call.unmapped).to eq(
        "workflow_stages.slug" => { "affected_rows" => 1, "distinct_unrecognized_values" => 1 }), slug.inspect
    end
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
