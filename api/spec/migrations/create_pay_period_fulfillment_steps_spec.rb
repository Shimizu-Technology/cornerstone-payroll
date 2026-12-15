# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261207060000_create_pay_period_fulfillment_steps")
require Rails.root.join("db/migrate/20261207060100_protect_fulfillment_step_proof_documents")

RSpec.describe "Fulfillment step migrations" do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:tables) { %w[company_fulfillment_step_defaults pay_period_fulfillment_steps pay_period_fulfillment_step_events] }

  def run!(migration, direction)
    ActiveRecord::Base.transaction { migration.migrate(direction) }
    DdlStatementCache.reset!
  end

  def down_both!
    run!(ProtectFulfillmentStepProofDocuments.new, :down)
    run!(CreatePayPeriodFulfillmentSteps.new, :down)
  end

  def up_both!
    run!(CreatePayPeriodFulfillmentSteps.new, :up) unless connection.table_exists?(:pay_period_fulfillment_steps)
    run!(ProtectFulfillmentStepProofDocuments.new, :up)
  end

  def retention_function_source
    connection.select_value("SELECT prosrc FROM pg_proc WHERE proname = 'protect_retained_client_documents'")
  end

  it "rolls both migrations back when empty and re-applies them with integrity verified" do
    expect(DatabaseIntegrity.verify!).to be(true)

    begin
      down_both!

      tables.each { |table| expect(connection.table_exists?(table)).to be(false) }
      expect(retention_function_source).not_to include("pay_period_fulfillment_steps")

      up_both!

      tables.each { |table| expect(connection.table_exists?(table)).to be(true) }
      expect(retention_function_source).to include("pay_period_fulfillment_steps", "pay_period_fulfillment_step_events")
      expect(DatabaseIntegrity.verify!).to be(true)
    ensure
      up_both! unless connection.table_exists?(:pay_period_fulfillment_steps) && retention_function_source.include?("pay_period_fulfillment_steps")
    end
  end

  it "refuses TRUNCATE of step history" do
    expect do
      ActiveRecord::Base.transaction { connection.execute("TRUNCATE pay_period_fulfillment_step_events") }
    end.to raise_error(ActiveRecord::StatementInvalid, /pay_period_fulfillment_step_events are append-only/)
  end

  it "refuses to roll back while a run step exists, even without history" do
    ActiveRecord::Base.transaction do
      TenantScope.as_system(reason: "Spec: fulfillment step rollback guard") do
        company = create(:company)
        period = create(:pay_period, :committed, company: company)
        PayPeriodFulfillmentStep.create!(company: company, pay_period: period, step_key: "prep_tax_checks", position: 1)
      end

      expect { CreatePayPeriodFulfillmentSteps.new.migrate(:down) }.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
      raise ActiveRecord::Rollback
    end

    expect(TenantScope.as_system(reason: "Spec: verify rollback") { PayPeriodFulfillmentStep.count }).to eq(0)
    expect(connection.table_exists?(:pay_period_fulfillment_steps)).to be(true)
  end
end
