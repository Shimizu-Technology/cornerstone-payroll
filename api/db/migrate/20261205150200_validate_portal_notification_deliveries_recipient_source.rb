# frozen_string_literal: true

class ValidatePortalNotificationDeliveriesRecipientSource < ActiveRecord::Migration[8.1]
  def up
    TenantScope.as_system(reason: "Validate portal_notification_deliveries recipient_source constraint") do
      execute "SET LOCAL lock_timeout = '5s'"
      validate_check_constraint :portal_notification_deliveries,
        name: "portal_notification_deliveries_recipient_source_check"
    end
  end

  def down
    # The preceding migration owns the column and constraint.
  end
end
