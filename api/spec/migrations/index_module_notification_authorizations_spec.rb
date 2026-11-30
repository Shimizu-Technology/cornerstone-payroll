# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261130130100_index_module_notification_authorizations")

RSpec.describe IndexModuleNotificationAuthorizations do
  self.use_transactional_tests = false

  it "builds and removes the indexes concurrently and enforces uniqueness only for pending sends" do
    ApplicationRecord.with_connection do |connection|
      original_search_path = connection.schema_search_path
      schema = "module_notification_indexes_#{SecureRandom.hex(6)}"
      connection.execute("CREATE SCHEMA #{schema}")
      connection.schema_search_path = schema
      connection.execute(<<~SQL)
        CREATE TABLE company_module_switches (id bigint PRIMARY KEY);
        CREATE TABLE portal_notification_events (module_switch_id bigint);
        ALTER TABLE portal_notification_events ADD CONSTRAINT fk_portal_notification_events_module_switch
          FOREIGN KEY (module_switch_id) REFERENCES company_module_switches(id) NOT VALID;
        CREATE TABLE portal_notification_deliveries (module_send_authorization_key varchar, status varchar NOT NULL);
      SQL

      described_class.new.up

      expect(connection.indexes(:portal_notification_events).sole).to have_attributes(
        name: "idx_portal_notification_events_module_switch", valid?: true
      )
      expect(connection.foreign_keys(:portal_notification_events).sole).to be_validated
      connection.execute(<<~SQL)
        INSERT INTO portal_notification_deliveries VALUES ('shared-key', 'sent'), ('shared-key', 'pending');
      SQL
      expect do
        connection.execute("INSERT INTO portal_notification_deliveries VALUES ('shared-key', 'pending')")
      end.to raise_error(ActiveRecord::RecordNotUnique)

      original_timeout = connection.select_value("SHOW lock_timeout")
      described_class.new.down

      expect(connection.indexes(:portal_notification_deliveries)).to be_empty
      expect(connection.indexes(:portal_notification_events)).to be_empty
      expect(connection.select_value("SHOW lock_timeout")).to eq(original_timeout)
      connection.execute("INSERT INTO portal_notification_deliveries VALUES ('shared-key', 'pending')")
    ensure
      connection.schema_search_path = original_search_path
      connection.execute("DROP SCHEMA IF EXISTS #{schema} CASCADE")
    end
  end
end
