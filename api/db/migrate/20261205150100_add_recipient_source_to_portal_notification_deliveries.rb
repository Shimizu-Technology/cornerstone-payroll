# frozen_string_literal: true

class AddRecipientSourceToPortalNotificationDeliveries < ActiveRecord::Migration[8.1]
  CONSTRAINT_NAME = "portal_notification_deliveries_recipient_source_check"

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column :portal_notification_deliveries, :recipient_source, :string
    add_check_constraint :portal_notification_deliveries,
      "recipient_source IS NULL OR recipient_source IN ('explicit_list', 'fallback_staff')",
      name: CONSTRAINT_NAME,
      validate: false
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    if table_exists?(:payroll_run_receipts)
      execute "LOCK TABLE payroll_run_receipts IN ACCESS EXCLUSIVE MODE"
      if connection.select_value("SELECT EXISTS (SELECT 1 FROM payroll_run_receipts)")
        raise ActiveRecord::IrreversibleMigration,
          "Committed payroll run receipts exist and must be retained."
      end
    end
    if column_exists?(:portal_notification_deliveries, :recipient_source)
      execute "LOCK TABLE portal_notification_deliveries IN ACCESS EXCLUSIVE MODE"
      if connection.select_value("SELECT EXISTS (SELECT 1 FROM portal_notification_deliveries WHERE recipient_source IS NOT NULL)")
        raise ActiveRecord::IrreversibleMigration,
          "Portal notification deliveries with recipient_source exist and must be retained."
      end
    end
    remove_check_constraint :portal_notification_deliveries, name: CONSTRAINT_NAME, if_exists: true
    remove_column :portal_notification_deliveries, :recipient_source, if_exists: true
  end
end
