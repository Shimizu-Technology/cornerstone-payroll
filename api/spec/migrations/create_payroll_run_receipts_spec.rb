# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261205140000_create_payroll_run_receipts")
require Rails.root.join("db/migrate/20261205140100_add_recipient_source_to_portal_notification_deliveries")
require Rails.root.join("db/migrate/20261205140200_validate_portal_notification_deliveries_recipient_source")

RSpec.describe "Payroll run receipts & recipient_source migrations" do
  self.use_transactional_tests = false

  def clear_caches!
    DdlStatementCache.reset!
  end

  def constraint_exists?(table, name)
    ActiveRecord::Base.connection.select_value(<<~SQL).present?
      SELECT 1
      FROM pg_constraint c
      JOIN pg_class t ON t.oid = c.conrelid
      WHERE t.relname = #{ActiveRecord::Base.connection.quote(table.to_s)}
        AND c.conname = #{ActiveRecord::Base.connection.quote(name.to_s)}
    SQL
  end

  def reverse_all_three!
    [
      ValidatePortalNotificationDeliveriesRecipientSource.new,
      AddRecipientSourceToPortalNotificationDeliveries.new,
      CreatePayrollRunReceipts.new
    ].each do |migration|
      ActiveRecord::Base.transaction { migration.migrate(:down) }
      clear_caches!
    end
  end

  def migrate_all_three_up!
    [
      CreatePayrollRunReceipts.new,
      AddRecipientSourceToPortalNotificationDeliveries.new,
      ValidatePortalNotificationDeliveriesRecipientSource.new
    ].each do |migration|
      ActiveRecord::Base.transaction { migration.migrate(:up) }
      clear_caches!
    end
  end

  it "reverses all three migrations cleanly when empty and re-migrates up with integrity verified" do
    expect(ActiveRecord::Base.connection.select_value("SELECT COUNT(*) FROM payroll_run_receipts").to_i).to eq(0)
    expect(ActiveRecord::Base.connection.select_value("SELECT COUNT(*) FROM portal_notification_deliveries WHERE recipient_source IS NOT NULL").to_i).to eq(0)

    begin
      reverse_all_three!

      expect(ActiveRecord::Base.connection.table_exists?(:payroll_run_receipts)).to be(false)
      expect(ActiveRecord::Base.connection.column_exists?(:portal_notification_deliveries, :recipient_source)).to be(false)
      expect(constraint_exists?(:portal_notification_deliveries, AddRecipientSourceToPortalNotificationDeliveries::CONSTRAINT_NAME)).to be(false)

      migrate_all_three_up!

      expect(ActiveRecord::Base.connection.table_exists?(:payroll_run_receipts)).to be(true)
      expect(ActiveRecord::Base.connection.column_exists?(:payroll_run_receipts, :enqueue_staff_notification)).to be(true)
      expect(ActiveRecord::Base.connection.column_exists?(:payroll_run_receipts, :staff_notification_plan)).to be(true)
      expect(constraint_exists?(:payroll_run_receipts, :payroll_run_receipts_staff_notification_plan_object)).to be(true)
      expect(ActiveRecord::Base.connection.column_exists?(:portal_notification_deliveries, :recipient_source)).to be(true)
      expect(constraint_exists?(:portal_notification_deliveries, AddRecipientSourceToPortalNotificationDeliveries::CONSTRAINT_NAME)).to be(true)
      expect(DatabaseIntegrity.verify!).to eq(true)
    ensure
      unless ActiveRecord::Base.connection.table_exists?(:payroll_run_receipts)
        ActiveRecord::Base.transaction { CreatePayrollRunReceipts.new.migrate(:up) }
      end
      unless ActiveRecord::Base.connection.column_exists?(:portal_notification_deliveries, :recipient_source)
        ActiveRecord::Base.transaction { AddRecipientSourceToPortalNotificationDeliveries.new.migrate(:up) }
        ActiveRecord::Base.transaction { ValidatePortalNotificationDeliveriesRecipientSource.new.migrate(:up) }
      end
      clear_caches!
    end
  end

  it "refuses full 3-migration rollback BEFORE dropping recipient_source when payroll_run_receipts rows exist" do
    org = create(:organization, slug: "mig-receipt-#{SecureRandom.hex(6)}")
    company = create(:company, organization: org, demo: true)
    period = create(:pay_period, :committed, company: company, committed_at: Time.current)
    PayrollRunReceipts::Generator.create!(pay_period: period, run_kind: "regular")

    begin
      expect { reverse_all_three! }.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)

      expect(ActiveRecord::Base.connection.table_exists?(:payroll_run_receipts)).to be(true)
      expect(ActiveRecord::Base.connection.column_exists?(:portal_notification_deliveries, :recipient_source)).to be(true)
      expect(constraint_exists?(:portal_notification_deliveries, AddRecipientSourceToPortalNotificationDeliveries::CONSTRAINT_NAME)).to be(true)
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
      clear_caches!
    end
  end

  it "refuses full 3-migration rollback BEFORE dropping recipient_source when deliveries have recipient_source set" do
    org = create(:organization, slug: "mig-delivery-src-#{SecureRandom.hex(6)}")
    company = create(:company, organization: org)
    event = PortalNotificationEvent.create!(
      organization_id: company.organization_id,
      company: company,
      event_type: "payroll_committed",
      category: "payroll_finalized",
      subject: company,
      dedupe_key: "migration-retain-#{SecureRandom.hex(6)}",
      recipient_status: "recipients",
      occurred_at: Time.current
    )
    PortalNotificationDelivery.create!(
      portal_notification_event: event,
      company: company,
      recipient_key: "user:1002",
      channel: "receipt_email",
      delivery_mode: "immediate",
      status: "skipped",
      skip_reason: "no_recipients",
      deliver_after: Time.current,
      recipient_source: "explicit_list"
    )

    begin
      expect { reverse_all_three! }.to raise_error(ActiveRecord::IrreversibleMigration, /recipient_source.*must be retained/)

      expect(ActiveRecord::Base.connection.table_exists?(:payroll_run_receipts)).to be(true)
      expect(ActiveRecord::Base.connection.column_exists?(:portal_notification_deliveries, :recipient_source)).to be(true)
      expect(constraint_exists?(:portal_notification_deliveries, AddRecipientSourceToPortalNotificationDeliveries::CONSTRAINT_NAME)).to be(true)
    ensure
      PortalNotificationDelivery.where(portal_notification_event_id: event.id).delete_all
      PortalNotificationEvent.where(id: event.id).delete_all
      Company.where(id: company.id).delete_all
      Organization.where(id: org.id).delete_all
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
        channel: "receipt_email",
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
