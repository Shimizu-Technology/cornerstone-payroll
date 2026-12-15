# frozen_string_literal: true

require "rails_helper"

RSpec.describe TaxMigration::Parity, :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:organization) { create(:organization) }
  let!(:operator) { create(:user, organization: organization, company: nil, role: :tax_only) }
  let(:objects) { TaxMigration::MemoryObjectSource.new({}) }
  let(:source) { TaxMigration::MemorySource.new(tables) }
  let(:totals) do
    {
      "base_fee_cents" => 30_003, "fee_line_items_cents" => 1_526, "discount_amount_cents" => 719,
      "amount_paid_cents" => 24_416, "tax_outcome_amount_cents" => 53_087
    }
  end

  # The legacy source has no separate invoice or payment tables. Returns carry
  # the amounts paid, and transmittals can carry invoice documents and payments.
  let(:tables) do
    {
      clients: [
        TaxMigrationFixture.client(11, first_name: "Fixture", last_name: "A"),
        TaxMigrationFixture.client(12, first_name: "Fixture", last_name: "B")
      ],
      tax_returns: [
        TaxMigrationFixture.tax_return(21, 11, base_fee_cents: 10_001,
          fee_line_items: [ { label: "Schedule", amount_cents: 501 }, { label: "Filing", amount_cents: 203 } ],
          discount_amount_cents: 307, discount_reason: "Adjustment", amount_paid_cents: 4_004,
          payment_status: "partially_paid", tax_outcome_status: "refund", tax_outcome_amount_cents: 50_056),
        TaxMigrationFixture.tax_return(22, 12, base_fee_cents: 20_002,
          fee_line_items: [ { label: "Filing", amount_cents: 822 } ],
          discount_amount_cents: 412, discount_reason: "Adjustment", amount_paid_cents: 20_412,
          payment_status: "paid", paid_at: TaxMigrationFixture.at(-2), tax_outcome_status: "tax_due", tax_outcome_amount_cents: 3_031)
      ],
      transmittals: [
        transmittal(31, 11, 21, "sent", 10_398, 4_004),
        transmittal(32, 12, 22, "acknowledged", 20_412, 20_412)
      ],
      notifications: [
        { id: 41, client_id: 11, tax_return_id: 21, template: "status_changed", status: "pending" },
        { id: 42, client_id: 12, tax_return_id: 22, template: "ready_for_pickup", status: "sent", sent_at: TaxMigrationFixture.at(-1) }
      ]
    }
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    RlsDatabase.reset_isolated_runtime_cache!
    enforce_as_runtime_role!
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def transmittal(id, client_id, return_id, status, invoiced, paid)
    {
      id: id, client_id: client_id, tax_return_id: return_id, status: status,
      transmittal_number: format("TR-2026-%04d", id), date: Date.new(2026, 1, 13),
      sent_at: TaxMigrationFixture.at(-2), acknowledged_at: (TaxMigrationFixture.at(-1) if status == "acknowledged"),
      items: [
        { kind: "document", title: "Invoice #{id}", amount_cents: invoiced },
        { kind: "payment", title: "Payment #{id}", amount_cents: paid }
      ]
    }
  end

  def migrate(snapshot = source)
    TaxMigration::Runner.new(organization: organization, operator: operator, source: snapshot, objects: objects,
      bank_decryptor: TaxMigrationFixture.decryptor, enqueue_scans: false).run!
  end

  def tax_system(&)
    TenantScope.as_tax_system(reason: "Verify Tax rehearsal parity", actor: "spec", &)
  end

  def parity
    described_class.new(source: source, objects: objects, organization: organization, storage: TaxDocumentStorage.new).call
  end

  def expect_linked_records
    tax_system do
      clients = LegacyTaxIdMapping.native_ids(organization, "tax_client")
      returns = LegacyTaxIdMapping.native_ids(organization, "tax_return")
      { "notifications" => TaxPracticeNotification, "transmittals" => TaxTransmittal }.each do |table, model|
        records = model.for_organization(organization).order(:legacy_source_id).to_a
        expect(records.size).to eq(2)
        source.rows(table).zip(records).each do |row, record|
          expect(record).to have_attributes(legacy_source_id: row.fetch("id").to_s, status: row.fetch("status"),
            tax_client_id: clients.fetch(row.fetch("client_id")), tax_return_id: returns.fetch(row.fetch("tax_return_id")))
          next unless table == "transmittals"

          expect(record).to have_attributes(transmittal_number: row.fetch("transmittal_number"), items: row.fetch("items"))
        end
      end
    end
  end

  def transmittal_ids
    tax_system { TaxTransmittal.for_organization(organization).order(:legacy_source_id).ids }
  end

  it "imports every row and preserves the same transmittals and all five exact sums on pass two" do
    first = migrate
    expect(first).to be_ok
    expect(first.parity.cents).to eq(totals.transform_values { |sum| { "source" => sum, "migrated" => sum } })
    expect(first.parity.transmittal_numbers).to eq("source" => 2, "matched" => 2)
    tables.each_key do |table|
      expect(first.stats.fetch(table.to_s)).to include("created" => 2)
      expect(first.parity.tables.fetch(table.to_s)).to eq("source" => 2, "migrated" => 2, "excluded" => 0)
    end
    expect_linked_records
    original_ids = transmittal_ids

    second = migrate
    expect(second).to be_ok
    expect(second.parity.to_h).to eq(first.parity.to_h)
    tables.each_key do |table|
      expect(second.stats.fetch(table.to_s)).to eq("created" => 0, "updated" => 0, "unchanged" => 2, "skipped" => 0)
    end
    expect_linked_records
    expect(transmittal_ids).to eq(original_ids)
  end

  %w[base_fee_cents fee_line_items_cents discount_amount_cents amount_paid_cents tax_outcome_amount_cents].each do |field|
    it "rejects a one-cent discrepancy in #{field} alone" do
      first = migrate
      expect(first).to be_ok

      tax_system do
        record = TaxReturn.for_organization(organization).find_by!(legacy_source_id: "21")
        if field == "fee_line_items_cents"
          items = record.fee_line_items.deep_dup
          items.last["amount_cents"] += 1
          record.update_columns(fee_line_items: items)
        else
          record.update_columns(field => record[field] + 1)
        end

        result = parity
        sum = totals.fetch(field)
        expect(result.cents).to eq(first.parity.cents.merge(field => { "source" => sum, "migrated" => sum + 1 }))
        expect(result).not_to be_ok
      end
    end
  end

  it "rejects a single missing transmittal even with all financial totals intact" do
    partial = TaxMigration::MemorySource.new(tables.merge(transmittals: tables.fetch(:transmittals).take(1)))
    first = migrate(partial)
    expect(first).to be_ok

    result = tax_system { parity }
    expect(result.cents).to eq(first.parity.cents)
    expect(result.tables.fetch("transmittals")).to eq("source" => 2, "migrated" => 1, "excluded" => 0)
    expect(result.transmittal_numbers).to eq("source" => 2, "matched" => 1)
    expect(result).not_to be_ok

    # The missing row also fails the number check. Isolate the count gate.
    expect(result.with(transmittal_numbers: { "source" => 2, "matched" => 2 })).not_to be_ok
  end
end
