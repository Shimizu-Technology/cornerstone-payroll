# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261231133700_add_tax_bill_payments_and_share_requests")

# p2.57's rollback. Runs inside one transaction that is rolled back.
RSpec.describe AddTaxBillPaymentsAndShareRequests, :ddl do
  self.use_transactional_tests = false

  let(:connection) { ApplicationRecord.connection }
  let(:migration) { described_class.new.tap { |m| m.verbose = false } }

  def rolled_back
    ApplicationRecord.transaction do
      yield
      raise ActiveRecord::Rollback
    end
  ensure
    DdlStatementCache.reset!
  end

  def statements
    seen = []
    record = ->(*, payload) { seen << payload[:sql].squish }
    ActiveSupport::Notifications.subscribed(record, "sql.active_record") { yield }
    seen
  end

  it "locks the tables it checks before it looks for rows, so none can be added in between" do
    rolled_back do
      seen = statements { migration.down }
      tables = [ *TaxBillSharingGuards::TABLES, TaxReturnConsentGuards::TABLE, "invoice_payments" ]
      lock = seen.index { |sql| sql.start_with?("LOCK TABLE") && sql.end_with?("IN ACCESS EXCLUSIVE MODE") }
      expect(lock).not_to be_nil
      expect(seen[lock]).to include(*tables)
      expect(lock).to be < seen.index { |sql| sql.include?("SELECT EXISTS (SELECT 1 FROM") }
      expect(connection.column_exists?(:invoice_payments, :request_key)).to be(false)

      migration.up
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
      expect(RlsDatabase.isolated_runtime_failures(connection)).to eq([])
      expect(connection.index_exists?(:invoice_payments, %i[invoice_id request_key], unique: true)).to be(true)
    end
  end
end
