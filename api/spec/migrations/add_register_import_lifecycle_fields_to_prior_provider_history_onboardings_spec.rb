# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261207200100_add_register_import_lifecycle_fields_to_prior_provider_history_onboardings")

RSpec.describe AddRegisterImportLifecycleFieldsToPriorProviderHistoryOnboardings do
  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company, organization: company.organization, role: "admin") }
  let(:migration) { described_class.new }
  let(:connection) { ApplicationRecord.connection }

  def onboarding!(**attributes)
    batch = HistoricalImportBatch.create!(company: company, created_by: actor, applied_by: actor, applied_at: Time.current,
      status: "applied", source_system: "prior_provider", source_label: "Previous Payroll Provider",
      bundle_digest: SecureRandom.hex(32), importer_version: PriorProviderHistory::SourceAdapter::VERSION)
    PriorProviderHistoryOnboarding.create!(company: company, historical_import_batch: batch, created_by: actor, tax_year: 2027,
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
    expect do
      in_rolled_back_savepoint { record.update_columns(takeover_quarter_filing_party: "cornerstone") }
    end.to raise_error(ActiveRecord::StatementInvalid, /prior_provider_takeover_quarter_confirmation/)
    expect do
      in_rolled_back_savepoint do
        record.update_columns(takeover_quarter_filing_party: "cornerstone", takeover_quarter_deposit_custody: "cornerstone",
          takeover_quarter_receipt_notes: "Receipts on file", takeover_quarter_confirmed_at: Time.current, takeover_quarter_confirmed_by_id: actor.id)
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /prior_provider_takeover_quarter_confirmation/)
    record.update_columns(takeover_quarter_filing_party: "external_provider", takeover_quarter_deposit_custody: "prior_provider",
      takeover_quarter_receipt_notes: "Receipts on file", takeover_quarter_confirmed_at: Time.current, takeover_quarter_confirmed_by_id: actor.id)
    expect(record.reload.takeover_quarter_deposit_custody).to eq("prior_provider")
  end

  it "keeps the binding and confirmation immutable once recorded" do
    record = onboarding!(requires_admin_activation: true)
    expect(record.update(requires_admin_activation: false)).to be(false)
    expect(record.errors[:base]).to include(/immutable/)
    expect(record.reload.requires_admin_activation).to be(true)
  end
end
