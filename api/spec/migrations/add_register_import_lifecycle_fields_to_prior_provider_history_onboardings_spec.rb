# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261209140100_add_register_import_lifecycle_fields_to_prior_provider_history_onboardings")
require Rails.root.join("db/migrate/20261209140150_validate_register_import_lifecycle_constraints")

RSpec.describe AddRegisterImportLifecycleFieldsToPriorProviderHistoryOnboardings do
  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company, organization: company.organization, role: "admin") }
  let(:migration) { described_class.new }
  let(:validation_migration) { ValidateRegisterImportLifecycleConstraints.new }
  let(:connection) { ApplicationRecord.connection }

  def onboarding!(owner: company, **attributes)
    batch = HistoricalImportBatch.create!(company: owner, created_by: actor, applied_by: actor, applied_at: Time.current,
      status: "applied", source_system: "prior_provider", source_label: "Previous Payroll Provider",
      bundle_digest: SecureRandom.hex(32), importer_version: PriorProviderHistory::SourceAdapter::VERSION)
    PriorProviderHistoryOnboarding.create!(company: owner, historical_import_batch: batch, created_by: actor, tax_year: 2027,
      takeover_on: Date.new(2027, 2, 1), preview_digest: SecureRandom.hex(32), idempotency_key: "history-#{SecureRandom.hex(6)}",
      evidence: { "payload" => {}, "source_run_ids" => [] }, **attributes)
  end

  def in_rolled_back_savepoint
    ApplicationRecord.transaction(requires_new: true) do
      yield
      raise ActiveRecord::Rollback
    end
  end

  def columns = connection.columns(:prior_provider_history_onboardings).map(&:name)

  after { PriorProviderHistoryOnboarding.reset_column_information }

  it "rolls back and reapplies around unbound single-year rows, which keep the false default" do
    record = onboarding!
    in_rolled_back_savepoint do
      migration.suppress_messages { migration.down }
      expect(columns).not_to include("requires_admin_activation", "takeover_quarter_confirmed_by_id")
      migration.suppress_messages { migration.up }
      PriorProviderHistoryOnboarding.reset_column_information
      expect(record.reload).to have_attributes(requires_admin_activation: false, takeover_quarter_confirmed_at: nil)
      expect(connection.foreign_keys(:prior_provider_history_onboardings).map(&:column)).to include("takeover_quarter_confirmed_by_id")
      # 140100 adds both constraints NOT VALID so existing rows aren't scanned under ACCESS EXCLUSIVE; 140150 validates them.
      expect(constraint_validated?("prior_provider_takeover_quarter_confirmation")).to be(false)
      expect(fk_validated?("takeover_quarter_confirmed_by_id")).to be(false)
      validation_migration.suppress_messages { validation_migration.up }
      expect(constraint_validated?("prior_provider_takeover_quarter_confirmation")).to be(true)
      expect(fk_validated?("takeover_quarter_confirmed_by_id")).to be(true)
    end
  end

  def constraint_validated?(name)
    connection.select_value(<<~SQL.squish)
      SELECT convalidated FROM pg_constraint
      WHERE conrelid = 'prior_provider_history_onboardings'::regclass AND conname = #{connection.quote(name)}
    SQL
  end

  def fk_validated?(column)
    fk = connection.foreign_keys(:prior_provider_history_onboardings).find { |entry| entry.column == column }
    constraint_validated?(fk.name)
  end

  it "binds existing converted history whose client already has payroll or history in another tax year" do
    cross_year = create(:company, organization: company.organization)
    create(:pay_period, company: cross_year, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 14), pay_date: Date.new(2026, 12, 18))
    imported = create(:company, organization: company.organization)
    create(:historical_paycheck, company: imported, employee: create(:employee, company: imported),
      pay_date: Date.new(2026, 6, 30), period_start: Date.new(2026, 6, 16), period_end: Date.new(2026, 6, 29))
    already_active = create(:company, organization: company.organization)
    create(:pay_period, company: already_active, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 14), pay_date: Date.new(2026, 12, 18))
    same_year = create(:company, organization: company.organization)
    create(:pay_period, company: same_year, start_date: Date.new(2027, 3, 1), end_date: Date.new(2027, 3, 14), pay_date: Date.new(2027, 3, 18))
    records = {
      cross_year: onboarding!(owner: cross_year), imported: onboarding!(owner: imported),
      already_active: onboarding!(owner: already_active, status: "active", activated_at: Time.current, activated_by: actor),
      same_year: onboarding!(owner: same_year), single_year: onboarding!
    }

    in_rolled_back_savepoint do
      migration.suppress_messages { migration.down }
      migration.suppress_messages { migration.up }
      PriorProviderHistoryOnboarding.reset_column_information
      expect(records.transform_values { |record| record.reload.requires_admin_activation })
        .to eq(cross_year: true, imported: true, already_active: false, same_year: false, single_year: false)
    end
  end

  it "refuses to roll back, and drops nothing, while bound history or a takeover-quarter confirmation exists" do
    onboarding!(requires_admin_activation: true)
    expect do
      in_rolled_back_savepoint { migration.suppress_messages { migration.down } }
    end.to raise_error(ActiveRecord::IrreversibleMigration, /retained evidence/)
    expect(columns).to include("requires_admin_activation", "takeover_quarter_receipt_notes")
  end

  it "accepts a takeover-quarter confirmation only when complete" do
    record = onboarding!
    complete = {
      takeover_quarter_filing_party: "external_provider",
      takeover_quarter_deposit_custody: "prior_provider",
      takeover_quarter_receipt_notes: "Receipts on file",
      takeover_quarter_confirmed_at: Time.current,
      takeover_quarter_confirmed_by_id: actor.id
    }
    expect do
      in_rolled_back_savepoint { record.update_columns(takeover_quarter_filing_party: "cornerstone") }
    end.to raise_error(ActiveRecord::StatementInvalid, /prior_provider_takeover_quarter_confirmation/)
    complete.each_key do |missing_column|
      expect do
        in_rolled_back_savepoint { record.update_columns(complete.merge(missing_column => nil)) }
      end.to raise_error(ActiveRecord::StatementInvalid, /prior_provider_takeover_quarter_confirmation/)
    end
    expect do
      in_rolled_back_savepoint do
        record.update_columns(complete.merge(takeover_quarter_filing_party: "cornerstone", takeover_quarter_deposit_custody: "cornerstone"))
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /prior_provider_takeover_quarter_confirmation/)
    record.update_columns(complete)
    expect(record.reload.takeover_quarter_deposit_custody).to eq("prior_provider")
  end

  it "keeps the binding and confirmation immutable once recorded" do
    record = onboarding!(requires_admin_activation: true)
    expect(record.update(requires_admin_activation: false)).to be(false)
    expect(record.errors[:base]).to include(/immutable/)
    expect(record.reload.requires_admin_activation).to be(true)
  end
end
