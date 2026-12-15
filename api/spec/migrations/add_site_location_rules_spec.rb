# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261208000000_add_site_location_rules")
require Rails.root.join("db/migrate/20261208000100_add_location_blocked_recovery_source")

RSpec.describe AddSiteLocationRules do
  def migrate(migration_class, direction)
    migration = migration_class.new
    migration.suppress_messages { migration.public_send(direction) }
  end

  [ false, true ].each do |enforced|
    it "reverses and reinstalls the site pin columns, policy table and tenant policy with enforcement #{enforced}" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE non_employee_checks ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE non_employee_checks FORCE ROW LEVEL SECURITY")
        end

        migrate(AddLocationBlockedRecoverySource, :down)
        migrate(described_class, :down)
        expect(connection.table_exists?(:timekeeping_location_policies)).to be(false)
        expect(connection.column_exists?(:timekeeping_sites, :latitude)).to be(false)
        expect(connection.column_exists?(:timekeeping_sites, :location_set_by_user_id)).to be(false)

        migrate(described_class, :up)
        migrate(AddLocationBlockedRecoverySource, :up)
        expect(connection.check_constraints(:timekeeping_sites).map(&:name)).to include("timekeeping_sites_location_check")
        expect(connection.check_constraints(:timekeeping_recovery_events).find { |c| c.name == "timekeeping_recovery_events_source_check" }.expression)
          .to include("location_blocked")
        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        status = RlsDatabase.table_status(connection).index_by { |row| row.fetch("table") }
        expect(status.fetch("timekeeping_location_policies")).to include("policy" => true, "enabled" => enforced, "forced" => enforced)
      end
    end
  end

  it "rejects a half-set or out-of-range pin in the database" do
    company = create(:company)
    user = create(:user, company: company, organization: company.organization, role: "admin")
    TenantScope.with_company(company.id) do
      site = TimekeepingSite.create!(company: company, name: "Yard", created_by_user: user)
      expect do
        ApplicationRecord.transaction(requires_new: true) { site.update_columns(latitude: 13.47) }
      end.to raise_error(ActiveRecord::StatementInvalid, /timekeeping_sites_location_check/)
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          site.update_columns(latitude: 13.47, longitude: 144.75, geofence_radius_meters: 5, location_set_at: Time.current,
            location_set_by_user_id: user.id)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /timekeeping_sites_location_check/)
    end
  end
end
