# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261220160000_create_timekeeping_lock_grants")

RSpec.describe CreateTimekeepingLockGrants do
  let(:company) { create(:company) }

  def migrate(direction)
    migration = described_class.new
    migration.suppress_messages { migration.public_send(direction) }
  end

  it "reverses while empty and comes back with its guards and policy" do
    ApplicationRecord.with_connection do |connection|
      migrate(:down)
      expect(connection.table_exists?(described_class::TABLE)).to be(false)
      expect(connection.select_value("SELECT count(*) FROM pg_proc WHERE proname = 'protect_timekeeping_lock_grant_lifecycle'").to_i).to eq(0)

      migrate(:up)
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
      expect(RlsDatabase.table_status(connection).map { |row| row.fetch("table") }).to include(described_class::TABLE)
    end
  end

  it "refuses to roll back once a grant exists" do
    grantee = create(:user, role: :accountant, organization: company.organization, company: company)
    create(:timekeeping_lock_grant, company: company, user: grantee)
    expect { migrate(:down) }.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
  end

  it "allows one open grant per person and company, and never one a person gave themselves" do
    grantee = create(:user, role: :accountant, organization: company.organization, company: company)
    create(:timekeeping_lock_grant, company: company, user: grantee)
    expect { ApplicationRecord.transaction(requires_new: true) { create(:timekeeping_lock_grant, company: company, user: grantee) } }
      .to raise_error(ActiveRecord::RecordNotUnique)
    expect { ApplicationRecord.transaction(requires_new: true) { create(:timekeeping_lock_grant, company: company, user: grantee, granted_by_user: grantee) } }
      .to raise_error(ActiveRecord::StatementInvalid, /tk_lock_grants_not_self_check|one_open_per_user/)
  end
end
