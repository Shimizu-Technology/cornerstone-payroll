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
    remove_check_constraint :portal_notification_deliveries, name: CONSTRAINT_NAME, if_exists: true
    remove_column :portal_notification_deliveries, :recipient_source, if_exists: true
  end
end
