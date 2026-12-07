# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261207210000_create_accounting_handoff_measurements")

RSpec.describe CreateAccountingHandoffMeasurements do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }

  def migrate!(direction)
    ActiveRecord::Migration.suppress_messages do
      ActiveRecord::Base.transaction { described_class.new.migrate(direction) }
    end
    DdlStatementCache.reset!
  end

  def table_exists?
    connection.table_exists?(:accounting_handoff_measurements)
  end

  it "rolls back cleanly while empty and re-creates the table, policy and integrity guards" do
    expect(connection.select_value("SELECT COUNT(*) FROM accounting_handoff_measurements").to_i).to eq(0)

    begin
      migrate!(:down)
      expect(table_exists?).to be(false)

      migrate!(:up)
      expect(table_exists?).to be(true)
      expect(connection.select_value(
        "SELECT COUNT(*) FROM pg_policies WHERE tablename = 'accounting_handoff_measurements'"
      ).to_i).to eq(1)
      expect(DatabaseIntegrity.verify!).to eq(true)
    ensure
      migrate!(:up) unless table_exists?
    end
  end

  it "refuses to roll back while logged sessions exist" do
    organization = create(:organization, slug: "rekeying-mig-#{SecureRandom.hex(6)}")
    company = create(:company, organization: organization)
    staff = create(:user, role: :org_admin, organization: organization, company: company)
    measurement = AccountingHandoffMeasurement.create!(company: company, minutes_spent: 30, recorded_by: staff,
      recorded_at: Time.current)

    begin
      expect { migrate!(:down) }.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
      expect(table_exists?).to be(true)
      expect(AccountingHandoffMeasurement.exists?(measurement.id)).to be(true)
    ensure
      AccountingHandoffMeasurement.where(id: measurement.id).delete_all
      User.where(id: staff.id).delete_all
      Company.where(id: company.id).delete_all
      Organization.where(id: organization.id).delete_all
      DdlStatementCache.reset!
    end
  end
end
