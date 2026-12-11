# frozen_string_literal: true

# The written confirmation owed to an employee who withdraws an electronic
# delivery consent (26 CFR 31.6051-1(j)(3)(v)(B); the final W-2GU consent
# promises it by email). Tracked on the consent row itself: the withdrawal
# sets status "pending" in its own transaction, so a queue outage can't lose
# the email, and a consent is withdrawn only once, so one row is one email.
# A consent replaced by a newer disclosure keeps status NULL (no email).
class AddWithdrawalConfirmationToDeliveryConsents < ActiveRecord::Migration[8.1]
  STATUSES = %w[pending sent skipped failed].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    change_table :delivery_consents, bulk: true do |t|
      t.string :withdrawal_confirmation_status, limit: 20
      t.string :withdrawal_confirmation_skip_reason, limit: 40
      t.string :withdrawal_confirmation_recipient_email
      t.integer :withdrawal_confirmation_attempts, null: false, default: 0
      t.datetime :withdrawal_confirmation_sent_at
    end
    add_check_constraint :delivery_consents,
      "withdrawal_confirmation_status IS NULL OR withdrawal_confirmation_status IN (#{STATUSES.map { |status| "'#{status}'" }.join(', ')})",
      name: "delivery_consents_withdrawal_confirmation_status_check"
    add_check_constraint :delivery_consents, "withdrawal_confirmation_attempts >= 0",
      name: "delivery_consents_withdrawal_confirmation_attempts_check"
    add_index :delivery_consents, %i[withdrawal_confirmation_status updated_at],
      where: "withdrawal_confirmation_status IN ('pending', 'failed')", name: "idx_delivery_consents_withdrawal_confirmation_unsent"
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    remove_index :delivery_consents, name: "idx_delivery_consents_withdrawal_confirmation_unsent"
    remove_check_constraint :delivery_consents, name: "delivery_consents_withdrawal_confirmation_attempts_check"
    remove_check_constraint :delivery_consents, name: "delivery_consents_withdrawal_confirmation_status_check"
    change_table :delivery_consents, bulk: true do |t|
      t.remove :withdrawal_confirmation_status, :withdrawal_confirmation_skip_reason, :withdrawal_confirmation_recipient_email,
        :withdrawal_confirmation_attempts, :withdrawal_confirmation_sent_at
    end
  end
end
