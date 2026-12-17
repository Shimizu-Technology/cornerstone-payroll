# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261217130000_create_employee_app_invite_groups")

RSpec.describe CreateEmployeeAppInviteGroups do
  let(:tables) { %w[employee_app_invite_groups employee_app_invite_group_results] }

  def migrate(direction)
    migration = described_class.new
    migration.suppress_messages { migration.public_send(direction) }
  end

  [ false, true ].each do |enforced|
    it "reverses and reinstalls both tables and their tenant policies with enforcement #{enforced}" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE non_employee_checks ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE non_employee_checks FORCE ROW LEVEL SECURITY")
        end

        migrate(:down)
        tables.each { |table| expect(connection.table_exists?(table)).to be(false) }
        migrate(:up)
        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        status = RlsDatabase.table_status(connection).index_by { |row| row.fetch("table") }
        tables.each { |table| expect(status.fetch(table)).to include("policy" => true, "enabled" => enforced, "forced" => enforced) }
      end
    end
  end

  describe "what the database refuses" do
    let(:company) { create(:company) }
    let(:group) { create_group! }

    def create_group!(**overrides)
      EmployeeAppInviteGroup.create!({ company: company, queued_audit_log_id: rand(1..2**40), operation: "invite",
        request_key: SecureRandom.uuid, employee_ids: [ 1 ], started_at: Time.current }.merge(overrides))
    end

    def refused(error)
      expect { ApplicationRecord.transaction(requires_new: true) { yield } }.to raise_error(error)
    end

    it "keeps one open group per company and one row per request key" do
      group
      refused(ActiveRecord::RecordNotUnique) { create_group! }
      group.update!(superseded_at: Time.current)
      create_group!
      refused(ActiveRecord::RecordNotUnique) { create_group!(request_key: group.request_key, finished_at: Time.current) }
    end

    it "keeps one result per person and refuses a result under another company" do
      result = { company: company, employee_app_invite_group: group, employee_id: 1, employee_name: "Sample", outcome: "sent" }
      EmployeeAppInviteGroupResult.create!(result)
      refused(ActiveRecord::RecordNotUnique) { EmployeeAppInviteGroupResult.create!(result) }
      refused(ActiveRecord::InvalidForeignKey) { EmployeeAppInviteGroupResult.create!(result.merge(company: create(:company), employee_id: 2)) }
    end
  end
end
