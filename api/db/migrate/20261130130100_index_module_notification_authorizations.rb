# frozen_string_literal: true

class IndexModuleNotificationAuthorizations < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  INDEXES = {
    portal_notification_deliveries: [ :module_send_authorization_key, "idx_portal_notification_module_send", true ],
    portal_notification_events: [ :module_switch_id, "idx_portal_notification_events_module_switch", false ]
  }.freeze

  def up
    execute "SET lock_timeout = '5s'"
    INDEXES.each do |table, (column, name, unique)|
      if connection.indexes(table).any? { |index| index.name == name && !index.valid? }
        remove_index table, name: name, algorithm: :concurrently
      end
      predicate = "#{column} IS NOT NULL"
      predicate += " AND status = 'pending'" if table == :portal_notification_deliveries
      add_index table, column, unique: unique, where: predicate,
        name: name, algorithm: :concurrently, if_not_exists: true
    end
    validate_foreign_key :portal_notification_events, name: "fk_portal_notification_events_module_switch"
  ensure
    execute "RESET lock_timeout"
  end

  def down
    execute "SET lock_timeout = '5s'"
    INDEXES.each do |table, (_column, name, _unique)|
      remove_index table, name: name, algorithm: :concurrently, if_exists: true
    end
  ensure
    execute "RESET lock_timeout"
  end
end
