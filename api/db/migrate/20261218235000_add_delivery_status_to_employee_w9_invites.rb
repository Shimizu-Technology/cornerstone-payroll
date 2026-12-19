# frozen_string_literal: true

# Onboarding slice 6 (W-9 only): track Resend provider message IDs and delivery
# outcomes (sent, delivered, delayed, bounced, complained, failed) on contractor
# W-9 invites so delivery status shows for staff and client managers and bounced
# or spam-reported addresses stop further W-9 sends until the email changes.
class AddDeliveryStatusToEmployeeW9Invites < ActiveRecord::Migration[8.1]
  TABLE = :employee_w9_invites
  DELIVERY_STATUS_CHECK = :w9_invites_delivery_status_check
  PROVIDER_MESSAGE_INDEX = :idx_employee_w9_invites_provider_message

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_column TABLE, :provider_message_id, :string
    add_column TABLE, :delivery_status, :string, null: false, default: "unknown"
    add_column TABLE, :delivery_status_at, :datetime
    add_column TABLE, :bounce_type, :string

    add_index TABLE, :provider_message_id,
      unique: true,
      where: "provider_message_id IS NOT NULL",
      name: PROVIDER_MESSAGE_INDEX

    add_check_constraint TABLE,
      "delivery_status IN ('unknown', 'sent', 'captured', 'skipped', 'failed', 'delivered', 'delayed', 'bounced', 'complained')",
      name: DELIVERY_STATUS_CHECK,
      validate: false
    validate_check_constraint TABLE, name: DELIVERY_STATUS_CHECK
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"

    remove_check_constraint TABLE, name: DELIVERY_STATUS_CHECK
    remove_index TABLE, name: PROVIDER_MESSAGE_INDEX
    remove_column TABLE, :bounce_type
    remove_column TABLE, :delivery_status_at
    remove_column TABLE, :delivery_status
    remove_column TABLE, :provider_message_id
  end
end
