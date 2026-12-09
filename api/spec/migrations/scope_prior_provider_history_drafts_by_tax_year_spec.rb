# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261209130000_scope_prior_provider_history_drafts_by_tax_year")

RSpec.describe ScopePriorProviderHistoryDraftsByTaxYear do
  let(:company) { create(:company) }
  let(:other_company) { create(:company) }
  let(:actor) { create(:user, company: company, organization: company.organization, role: "admin") }
  let(:migration) { described_class.new }
  let(:connection) { ApplicationRecord.connection }

  def insert_draft!(company, tax_year:, payload:, updated_at: Time.current)
    PriorProviderHistoryDraft.insert_all!([ { company_id: company.id, updated_by_id: actor.id, tax_year: tax_year, payload: payload,
      step: 0, created_at: updated_at, updated_at: updated_at } ])
  end

  def in_rolled_back_savepoint
    ApplicationRecord.transaction(requires_new: true) do
      yield
      raise ActiveRecord::Rollback
    end
  end

  def company_index
    connection.indexes(:prior_provider_history_drafts).find { |index| index.name == described_class::COMPANY_INDEX }
  end

  def tax_year_index
    connection.indexes(:prior_provider_history_drafts).find { |index| index.name == described_class::TAX_YEAR_INDEX }
  end

  it "rolls back a single draft per client and backfills tax years again on the way up" do
    insert_draft!(company, tax_year: 2026, payload: { "tax_year" => 2025 })
    insert_draft!(other_company, tax_year: 2026, payload: { "tax_year" => "not a year" }, updated_at: Time.utc(2026, 12, 31, 15))

    in_rolled_back_savepoint do
      migration.suppress_messages { migration.down }
      expect(connection.column_exists?(:prior_provider_history_drafts, :tax_year)).to be(false)
      expect(company_index).to have_attributes(columns: [ "company_id" ], unique: true)
      expect(tax_year_index).to be_nil
      PriorProviderHistoryDraft.reset_column_information

      migration.suppress_messages { migration.up }
      PriorProviderHistoryDraft.reset_column_information
      expect(tax_year_index).to have_attributes(columns: %w[company_id tax_year], unique: true)
      expect(company_index).to be_nil
      expect(connection.columns(:prior_provider_history_drafts).find { |column| column.name == "tax_year" }.null).to be(false)
      # The payload's year wins; otherwise the Guam year it was last saved in
      # (15:00 UTC on Dec 31 is already Jan 1 in Guam).
      expect(PriorProviderHistoryDraft.where(company: company).pluck(:tax_year)).to eq([ 2025 ])
      expect(PriorProviderHistoryDraft.where(company: other_company).pluck(:tax_year)).to eq([ 2027 ])
      expect { insert_draft!(company, tax_year: 2201, payload: {}) }.to raise_error(ActiveRecord::StatementInvalid, /prior_provider_draft_tax_year/)
    end
    PriorProviderHistoryDraft.reset_column_information
    expect(tax_year_index).to be_present
  end

  it "falls back to the Guam save year when the payload year is outside 2000–2200 and preserves normalized string years" do
    third_company = create(:company)
    padded_company = create(:company)
    zero_padded_company = create(:company)
    insert_draft!(company, tax_year: 2026, payload: { "tax_year" => "1999" }, updated_at: Time.utc(2026, 6, 1))
    insert_draft!(other_company, tax_year: 2026, payload: { "tax_year" => "2300" }, updated_at: Time.utc(2026, 12, 31, 15))
    insert_draft!(third_company, tax_year: 2026, payload: { "tax_year" => 2200 }, updated_at: Time.utc(2026, 6, 1))
    insert_draft!(padded_company, tax_year: 2026, payload: { "tax_year" => " 2025 " }, updated_at: Time.utc(2026, 6, 1))
    insert_draft!(zero_padded_company, tax_year: 2026, payload: { "tax_year" => "02025" }, updated_at: Time.utc(2026, 6, 1))

    in_rolled_back_savepoint do
      migration.suppress_messages { migration.down }
      migration.suppress_messages { migration.up }
      PriorProviderHistoryDraft.reset_column_information
      expect(PriorProviderHistoryDraft.where(company: company).pluck(:tax_year)).to eq([ 2026 ])
      expect(PriorProviderHistoryDraft.where(company: other_company).pluck(:tax_year)).to eq([ 2027 ])
      expect(PriorProviderHistoryDraft.where(company: third_company).pluck(:tax_year)).to eq([ 2200 ])
      expect(PriorProviderHistoryDraft.where(company: padded_company).pluck(:tax_year)).to eq([ 2025 ])
      expect(PriorProviderHistoryDraft.where(company: zero_padded_company).pluck(:tax_year)).to eq([ 2025 ])
    end
    PriorProviderHistoryDraft.reset_column_information
  end

  it "rolls back an empty table" do
    in_rolled_back_savepoint do
      migration.suppress_messages { migration.down }
      expect(company_index).to be_present
      migration.suppress_messages { migration.up }
      expect(tax_year_index).to be_present
    end
    PriorProviderHistoryDraft.reset_column_information
  end

  it "refuses to roll back, and drops nothing, while a client has drafts for more than one tax year" do
    insert_draft!(company, tax_year: 2026, payload: { "tax_year" => 2026 })
    insert_draft!(company, tax_year: 2027, payload: { "tax_year" => 2027 })

    expect do
      in_rolled_back_savepoint { migration.suppress_messages { migration.down } }
    end.to raise_error(ActiveRecord::IrreversibleMigration, /more than one tax year/)

    PriorProviderHistoryDraft.reset_column_information
    expect(tax_year_index).to be_present
    expect(PriorProviderHistoryDraft.where(company: company).order(:tax_year).pluck(:tax_year)).to eq([ 2026, 2027 ])
  end
end
