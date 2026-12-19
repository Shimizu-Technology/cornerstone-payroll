# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261219010000_add_lock_version_to_check_payees_and_payment_templates")

RSpec.describe AddLockVersionToCheckPayeesAndPaymentTemplates, :ddl do
  def migrate(direction)
    migration = described_class.new
    migration.suppress_messages { migration.public_send(direction) }
  end

  it "reverses and reapplies lock_version on both tables without changing RLS" do
    ApplicationRecord.with_connection do |connection|
      migrate(:down)
      expect(connection.column_exists?(:check_payees, :lock_version)).to be(false)
      expect(connection.column_exists?(:check_payment_templates, :lock_version)).to be(false)

      migrate(:up)
      %i[check_payees check_payment_templates].each do |table|
        column = connection.columns(table).find { |c| c.name == "lock_version" }
        expect(column).to have_attributes(type: :integer, default: "0", null: false)
      end
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  end
end
