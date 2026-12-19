# frozen_string_literal: true

module PayrollRunReceipts
  # Durable outbox recovery for payroll_commit_receipt staff notifications.
  # Receipts committed with enqueue_staff_notification=true are normally enqueued
  # immediately after financial locks release; if the process crashed or an
  # enqueue error rolled back the atomic event+deliveries transaction, this pass
  # creates the missing PortalNotificationEvent and deliveries before dispatch.
  class NotificationEnqueuer
    BATCH_LIMIT = 200

    def self.enqueue_pending!(company_id: nil)
      new(company_id: company_id).enqueue_pending!
    end

    def initialize(company_id: nil)
      @company_id = company_id
    end

    def enqueue_pending!
      scope = PayrollRunReceipt.where(enqueue_staff_notification: true)
      scope = scope.where(company_id: @company_id) if @company_id
      receipts = scope
        .where(<<~SQL.squish)
          NOT EXISTS (
            SELECT 1
            FROM portal_notification_events e
            WHERE e.company_id = payroll_run_receipts.company_id
              AND e.dedupe_key = 'payroll_commit_receipt:' || payroll_run_receipts.id::text
          )
        SQL
        .order(:id)
        .limit(BATCH_LIMIT)
        .includes(:company, :pay_period)
        .to_a

      enqueued = 0
      receipts.each do |receipt|
        next if receipt.company.nil? || receipt.company.practice_copy?

        actor = receipt.pay_period&.committed_by_id ? User.find_by(id: receipt.pay_period.committed_by_id) : nil
        enqueued += 1 if PortalNotifications.payroll_commit_receipt!(receipt, actor: actor)
      end
      enqueued
    end
  end
end
