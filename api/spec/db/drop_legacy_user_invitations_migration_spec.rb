# frozen_string_literal: true

require "rails_helper"

require Rails.root.join("db/migrate/20261206130000_drop_legacy_user_invitations")

RSpec.describe DropLegacyUserInvitations do
  let(:connection) { ActiveRecord::Base.connection }

  it "uses a bounded lock_timeout and removes user_invitations from the schema and RLS registry" do
    source = File.read(Rails.root.join("db/migrate/20261206130000_drop_legacy_user_invitations.rb"))
    expect(source).to include("SET LOCAL lock_timeout = '5s'")
    expect(connection.table_exists?(:user_invitations)).to be(false)
    expect(defined?(UserInvitation)).to be_nil
    expect(RlsTables::RLS_EXEMPT_TABLES).not_to include("user_invitations")
    expect(RlsTables::RLS_PROTECTED_TABLES).not_to include("user_invitations")
    expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key("user_invitations")
    expect(RlsTables::RLS_GLOBAL_TABLES).not_to include("user_invitations")
  end

  it "reversibly recreates and drops user_invitations including any legacy plaintext token rows" do
    company = create(:company)
    inviter = create(:user, company: company)
    migration = described_class.new

    ActiveRecord::Migration.suppress_messages { migration.down }

    expect(connection.table_exists?(:user_invitations)).to be(true)
    columns = connection.columns(:user_invitations).index_by(&:name)
    expect(columns.keys).to match_array(%w[
      id company_id invited_by_id email name role token invited_at accepted_at expires_at created_at updated_at
    ])
    expect(columns.fetch("invited_by_id").null).to be(true)
    expect(columns.fetch("company_id").null).to be(false)
    expect(connection.indexes(:user_invitations).map(&:name)).to include(
      "index_user_invitations_on_token",
      "idx_user_invitations_company_email"
    )
    expect(connection.foreign_keys(:user_invitations).map(&:to_table)).to match_array(%w[companies users])

    connection.execute(ActiveRecord::Base.sanitize_sql_array([
      <<~SQL,
        INSERT INTO user_invitations (company_id, invited_by_id, email, role, token, invited_at, expires_at, created_at, updated_at)
        VALUES (?, ?, ?, 4, ?, NOW(), NOW() + INTERVAL '7 days', NOW(), NOW())
      SQL
      company.id, inviter.id, "legacy@example.test", "plaintext-legacy-token"
    ]))
    expect(connection.select_value("SELECT COUNT(*) FROM user_invitations")).to eq(1)

    ActiveRecord::Migration.suppress_messages { migration.up }
    expect(connection.table_exists?(:user_invitations)).to be(false)

    # Idempotent when rerun against a schema where the table is already dropped.
    expect { ActiveRecord::Migration.suppress_messages { migration.up } }.not_to raise_error
  end
end
