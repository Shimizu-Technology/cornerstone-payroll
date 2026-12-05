# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261205140000_create_payroll_run_receipts")
require Rails.root.join("db/migrate/20261205140100_add_recipient_source_to_portal_notification_deliveries")
require Rails.root.join("db/migrate/20261205140200_validate_portal_notification_deliveries_recipient_source")

RSpec.describe "Payroll run receipts & recipient_source migrations" do
  self.use_transactional_tests = false

  def clear_caches!
    ActiveRecord::Base.connection_pool.connections.each(&:clear_cache!)
    PayrollRunReceipt.reset_column_information
    PortalNotificationDelivery.reset_column_information
  end

  it "runs CreatePayrollRunReceipts down/up cleanly when empty and refuses down when receipts exist" do
    migration = CreatePayrollRunReceipts.new
    expect(ActiveRecord::Base.connection.select_value("SELECT COUNT(*) FROM payroll_run_receipts").to_i).to eq(0)

    begin
      ActiveRecord::Base.transaction { migration.migrate(:down) }
      clear_caches!
      expect(ActiveRecord::Base.connection.table_exists?(:payroll_run_receipts)).to be(false)

      ActiveRecord::Base.transaction { migration.migrate(:up) }
      clear_caches!
      expect(ActiveRecord::Base.connection.table_exists?(:payroll_run_receipts)).to be(true)
      expect(DatabaseIntegrity.verify!).to eq(true)

      org = create(:organization, slug: "mig-receipt-#{SecureRandom.hex(6)}")
      company = create(:company, organization: org, demo: true)
      period = create(:pay_period, :committed, company: company, committed_at: Time.current)
      PayrollRunReceipts::Generator.create!(pay_period: period, run_kind: "regular")

      expect do
        ActiveRecord::Base.transaction { migration.migrate(:down) }
      end.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
    ensure
      ActiveRecord::Base.connection.execute(<<~SQL)
        DO $$
        BEGIN
          IF to_regclass('public.payroll_run_receipts') IS NOT NULL THEN
            ALTER TABLE payroll_run_receipts DISABLE TRIGGER payroll_run_receipts_append_only;
            DELETE FROM payroll_run_receipts;
            ALTER TABLE payroll_run_receipts ENABLE TRIGGER payroll_run_receipts_append_only;
          END IF;
        END $$;
      SQL
      PayPeriod.where(id: period.id).delete_all if period
      Company.where(id: company.id).delete_all if company
      Organization.where(id: org.id).delete_all if org
      ActiveRecord::Base.transaction { migration.migrate(:up) } unless ActiveRecord::Base.connection.table_exists?(:payroll_run_receipts)
      clear_caches!
    end
  end

  it "enforces recipient_source check constraint on portal_notification_deliveries" do
    org = create(:organization, slug: "mig-delivery-#{SecureRandom.hex(6)}")
    company = create(:company, organization: org)
    event = PortalNotificationEvent.create!(
      organization_id: company.organization_id,
      company: company,
      event_type: "payroll_committed",
      category: "payroll_finalized",
      subject: company,
      dedupe_key: "migration-check-#{SecureRandom.hex(6)}",
      recipient_status: "no_recipients",
      occurred_at: Time.current
    )

    begin
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          ActiveRecord::Base.connection.execute(<<~SQL)
            INSERT INTO portal_notification_deliveries
              (portal_notification_event_id, company_id, recipient_key, channel, delivery_mode, status, deliver_after, recipient_source, created_at, updated_at)
            VALUES
              (#{event.id}, #{company.id}, 'user:999', 'email', 'immediate', 'skipped', NOW(), 'invalid_source', NOW(), NOW())
          SQL
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /portal_notification_deliveries_recipient_source_check/)

      delivery = PortalNotificationDelivery.create!(
        portal_notification_event: event,
        company: company,
        recipient_key: "user:1001",
        channel: "email",
        delivery_mode: "immediate",
        status: "skipped",
        skip_reason: "no_recipients",
        deliver_after: Time.current,
        recipient_source: "explicit_list"
      )
      expect(delivery.recipient_source).to eq("explicit_list")
    ensure
      PortalNotificationDelivery.where(portal_notification_event_id: event.id).delete_all
      PortalNotificationEvent.where(id: event.id).delete_all
      Company.where(id: company.id).delete_all
      Organization.where(id: org.id).delete_all
      clear_caches!
    end
  end
end
