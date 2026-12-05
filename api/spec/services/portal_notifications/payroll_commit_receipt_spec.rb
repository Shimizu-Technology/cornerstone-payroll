# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Staff-only payroll_commit_receipt notifications", :portal_notifications do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, name: "Harbor Logistics", demo: false, auto_create_fit_check: false) }
  let(:committing_staff) { create(:user, organization: company.organization, company: company, role: "org_admin", email: "committer@example.test", name: "Commit Staff") }
  let(:second_staff) { create(:user, organization: company.organization, company: company, role: "accountant", email: "second@example.test", name: "Second Staff") }
  let(:client_manager) { create(:user, :with_client_assignment, organization: company.organization, company: company, role: "client", client_access_level: "manager", email: "client.mgr@example.test") }
  let(:client_viewer) { create(:user, :with_client_assignment, organization: company.organization, company: company, role: "client", client_access_level: "viewer", email: "client.view@example.test") }

  before do
    create(:company_assignment, user: second_staff, company: company)
    client_manager
    client_viewer
  end

  def create_receipt(target_company: company, issued_at: Time.current, run_kind: "regular")
    period = create(
      :pay_period,
      :committed,
      company: target_company,
      committed_at: issued_at,
      committed_by_id: committing_staff.id
    )
    employee = create(:employee, company: target_company, first_name: "PrivateWorker", last_name: "Secret", ssn_encrypted: "900-44-1234")
    create(:payroll_item, company: target_company, pay_period: period, employee: employee, gross_pay: 1000, net_pay: 800, withholding_tax: 120, social_security_tax: 62, medicare_tax: 14.5, total_deductions: 200)
    PayrollRunReceipts::Generator.create!(pay_period: period, run_kind: run_kind, issued_at: issued_at)
  end

  it "uses dedicated staff category, includes committing staff, excludes raw extra emails and client users, and sends one deduplicated email per receipt" do
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 11, 27, 10, 0, 0)) do
      list_portal_recipient!(company, user: committing_staff)
      list_portal_recipient!(company, user: second_staff)
      list_portal_recipient!(company, email: "raw.extra@example.test")
      # Duplicate-email staff account in same org to prove normalized-email deduplication
      dup_staff = create(:user, organization: company.organization, company: company, role: "manager", email: "SECOND@example.test")
      create(:company_assignment, user: dup_staff, company: company)
      list_portal_recipient!(company, user: dup_staff)

      receipt = create_receipt

      with_portal_email do
        2.times { PortalNotifications.payroll_commit_receipt!(receipt, actor: committing_staff) }

        event = PortalNotificationEvent.find_by!(event_type: "payroll_commit_receipt", subject: receipt)
        expect(event.category).to eq("payroll_commit_receipts")
        expect(event.module_switch_id).to be_nil
        expect(event.exclude_actor_address?).to be(false)

        deliveries = event.deliveries.order(:id)
        expect(deliveries.pluck(:user_id)).to contain_exactly(committing_staff.id, second_staff.id)
        expect(deliveries.pluck(:recipient_source).uniq).to eq([ "explicit_list" ])
        expect(deliveries.pluck(:recipient_email).compact).to be_empty

        PortalNotifications::Dispatcher.run!(now: Time.current + 3.minutes)

        sent_to = captured_portal_emails.pluck(:to)
        expect(sent_to).to contain_exactly("committer@example.test", "second@example.test")
        expect(sent_to).not_to include("raw.extra@example.test", "client.mgr@example.test", "client.view@example.test")

        payload = captured_portal_emails.first
        expect(payload[:subject]).to include(receipt.receipt_number, "Harbor Logistics")
        expect(payload[:text]).to include("$1,000.00", "$800.00", "ChST", "/companies/#{company.id}/pay-runs/#{receipt.pay_period_id}/work#commit-receipt")
        expect(payload[:text]).not_to include("PrivateWorker", "900-44-1234")
      end
    end
  end

  it "suppresses delivery without falling back to all staff when even the last explicit staff recipient is removed before dispatch" do
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 11, 27, 10, 0, 0)) do
      explicit_row = list_portal_recipient!(company, user: committing_staff)
      receipt = create_receipt

      with_portal_email do
        PortalNotifications.payroll_commit_receipt!(receipt, actor: committing_staff)
        event = PortalNotificationEvent.find_by!(event_type: "payroll_commit_receipt", subject: receipt)
        expect(event.deliveries.sole).to have_attributes(user_id: committing_staff.id, recipient_source: "explicit_list", status: "pending")

        # Remove the LAST explicit staff user before dispatch
        explicit_row.destroy!

        PortalNotifications::Dispatcher.run!(now: Time.current + 3.minutes)

        expect(event.deliveries.sole.reload).to have_attributes(status: "skipped", skip_reason: "recipient_removed")
        expect(captured_portal_emails).to be_empty
      end
    end
  end

  it "falls back to eligible staff only when identifiable staff rows are empty, ignores raw extra emails, and suppresses fallback if explicit staff is added before dispatch" do
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 11, 27, 10, 0, 0)) do
      # Only raw unlinked extra email exists — identifiable_staff_recipient_rows is empty
      list_portal_recipient!(company, email: "unlinked.extra@example.test")
      receipt1 = create_receipt

      with_portal_email do
        PortalNotifications.payroll_commit_receipt!(receipt1, actor: committing_staff)
        event1 = PortalNotificationEvent.find_by!(event_type: "payroll_commit_receipt", subject: receipt1)
        expect(event1.deliveries.pluck(:user_id)).to contain_exactly(committing_staff.id, second_staff.id)
        expect(event1.deliveries.pluck(:recipient_source).uniq).to eq([ "fallback_staff" ])
        expect(event1.deliveries.pluck(:recipient_email).compact).to be_empty

        # Now add an explicit staff user before dispatch — pending fallback rows must be suppressed
        list_portal_recipient!(company, user: second_staff)

        PortalNotifications::Dispatcher.run!(now: Time.current + 3.minutes)

        expect(event1.deliveries.reload.pluck(:status, :skip_reason).uniq).to eq([ [ "skipped", "recipient_removed" ] ])
        expect(captured_portal_emails).to be_empty
      end
    end
  end

  it "does not coalesce two receipts within BATCH_WINDOW and finishes delivering already-queued receipts after switch-off" do
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 11, 27, 10, 0, 0)) do
      switch = ModuleSwitch.turn_on!(company, ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, actor: committing_staff, expected_id: nil, checks: {})
      list_portal_recipient!(company, user: committing_staff)

      receipt1 = create_receipt
      receipt2 = create_receipt(run_kind: "off_cycle")

      with_portal_email do
        PortalNotifications.payroll_commit_receipt!(receipt1, actor: committing_staff)
        PortalNotifications.payroll_commit_receipt!(receipt2, actor: committing_staff)

        # Turn switch OFF right after commit
        ModuleSwitch.turn_off!(company, ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, actor: committing_staff, expected_id: switch.id, reason: "Turn off after commit")

        PortalNotifications::Dispatcher.run!(now: Time.current + 3.minutes)

        expect(captured_portal_emails.size).to eq(2)
        expect(captured_portal_emails.pluck(:subject)).to contain_exactly(
          include(receipt1.receipt_number),
          include(receipt2.receipt_number)
        )
      end
    end
  end

  it "honors user opt-outs, access revocation, and demo outbound allowlist rules" do
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 11, 27, 10, 0, 0)) do
      list_portal_recipient!(company, user: committing_staff)
      list_portal_recipient!(company, user: second_staff)
      receipt = create_receipt

      with_portal_email do
        PortalNotifications.payroll_commit_receipt!(receipt, actor: committing_staff)
        event = PortalNotificationEvent.find_by!(event_type: "payroll_commit_receipt", subject: receipt)

        # Opt out committing_staff, revoke second_staff company assignment
        PortalNotifications::Preferences.update!(committing_staff, "payroll_commit_receipts" => "off")
        second_staff.update!(explicit_company_assignments: true)
        CompanyAssignment.where(user: second_staff, company: company).delete_all

        PortalNotifications::Dispatcher.run!(now: Time.current + 3.minutes)

        expect(event.deliveries.find_by!(user: committing_staff).reload).to have_attributes(status: "skipped", skip_reason: "preference_off")
        expect(event.deliveries.find_by!(user: second_staff).reload).to have_attributes(status: "skipped", skip_reason: "access_revoked")
        expect(captured_portal_emails).to be_empty
      end

      # Demo outbound allowlist check
      demo = create(:company, name: "Demo Harbor", demo: true, organization: company.organization)
      demo_staff = create(:user, organization: company.organization, company: demo, role: "org_admin", email: "blocked.demo@example.test")
      list_portal_recipient!(demo, user: demo_staff)
      demo_receipt = create_receipt(target_company: demo)

      with_portal_email do
        PortalNotifications.payroll_commit_receipt!(demo_receipt, actor: demo_staff)
        demo_event = PortalNotificationEvent.find_by!(event_type: "payroll_commit_receipt", subject: demo_receipt)
        expect(demo_event.deliveries.sole).to have_attributes(status: "skipped", skip_reason: "recipient_not_allowed")
        expect(captured_portal_emails).to be_empty
      end
    end
  end

  it "honors last-explicit-recipient removal on retry after a transient provider error" do
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 11, 27, 10, 0, 0)) do
      explicit_row = list_portal_recipient!(company, user: committing_staff)
      receipt = create_receipt

      with_portal_email do
        PortalNotifications.payroll_commit_receipt!(receipt, actor: committing_staff)
        event = PortalNotificationEvent.find_by!(event_type: "payroll_commit_receipt", subject: receipt)

        allow(PortalNotifications::Transport).to receive(:deliver).and_raise(StandardError, "transient provider outage")
        PortalNotifications::Dispatcher.run!(now: Time.current + 3.minutes)
        delivery = event.deliveries.sole.reload
        expect(delivery.status).to eq("pending")
        expect(delivery.attempts).to eq(1)

        # Remove the last explicit staff user before the retry fires
        explicit_row.destroy!
        allow(PortalNotifications::Transport).to receive(:deliver).and_call_original

        PortalNotifications::Dispatcher.run!(now: delivery.next_attempt_at + 5.seconds)
        expect(delivery.reload).to have_attributes(status: "skipped", skip_reason: "recipient_removed")
        expect(captured_portal_emails).to be_empty
      end
    end
  end

  it "uses receipt_email channel hidden from previous-release email queries and skips unknown future events safely" do
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 11, 27, 10, 0, 0)) do
      list_portal_recipient!(company, user: committing_staff)
      receipt = create_receipt

      with_portal_email do
        PortalNotifications.payroll_commit_receipt!(receipt, actor: committing_staff)
        receipt_event = PortalNotificationEvent.find_by!(event_type: "payroll_commit_receipt", subject: receipt)
        receipt_delivery = receipt_event.deliveries.sole
        expect(receipt_delivery.channel).to eq("receipt_email")

        # Previous-release worker query ignores receipt_email rows completely
        legacy_due = PortalNotificationDelivery.pending.where(channel: "email", module_send_authorization_key: nil)
        expect(legacy_due.pluck(:id)).not_to include(receipt_delivery.id)

        # Also create a normal "email" delivery for the same staff user
        normal_event = PortalNotifications.record!(
          event_type: "admin_override",
          company: company,
          actor: second_staff,
          subject: company,
          dedupe_key: "admin_override:compat:#{SecureRandom.hex(4)}",
          metadata: { recipient_scope: "account_team" }
        )
        normal_delivery = normal_event.deliveries.pending.first!
        expect(normal_delivery.channel).to eq("email")

        # Insert an unknown future event/category/subject_type row via raw SQL
        now_sql = ActiveRecord::Base.connection.quote(Time.current)
        future_event_id = ActiveRecord::Base.connection.select_value(<<~SQL).to_i
          INSERT INTO portal_notification_events
            (organization_id, company_id, event_type, category, subject_type, subject_id, dedupe_key, recipient_status, occurred_at, metadata, created_at, updated_at)
          VALUES
            (#{company.organization_id}, #{company.id}, 'future_unknown_event_v99', 'future_unknown_category_v99', 'FutureUnknownModelV99', 999999,
             'future:v99:#{SecureRandom.hex(6)}', 'recipients', #{now_sql}, '{}'::jsonb, #{now_sql}, #{now_sql})
          RETURNING id
        SQL
        future_delivery_id = ActiveRecord::Base.connection.select_value(<<~SQL).to_i
          INSERT INTO portal_notification_deliveries
            (portal_notification_event_id, company_id, user_id, recipient_key, channel, delivery_mode, status, deliver_after, created_at, updated_at)
          VALUES
            (#{future_event_id}, #{company.id}, #{committing_staff.id}, 'user:#{committing_staff.id}', 'email', 'immediate', 'pending', #{now_sql}, #{now_sql}, #{now_sql})
          RETURNING id
        SQL

        expect do
          PortalNotifications::Dispatcher.run!(now: Time.current + 3.minutes)
        end.not_to raise_error

        expect(receipt_delivery.reload.status).to eq("sent")
        expect(normal_delivery.reload.status).to eq("sent")
        # Future unknown delivery was skipped safely without raising
        expect(PortalNotificationDelivery.find(future_delivery_id).status).to eq("pending")
        expect(captured_portal_emails.size).to eq(2)
      end
    end
  end

  it "renders frozen receipt snapshot pay_date in queued email even if live pay_period.pay_date changes before dispatch" do
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 11, 27, 10, 0, 0)) do
      list_portal_recipient!(company, user: committing_staff)
      period = create(
        :pay_period,
        :committed,
        company: company,
        start_date: Date.new(2026, 11, 1),
        end_date: Date.new(2026, 11, 14),
        pay_date: Date.new(2026, 11, 20),
        committed_at: Time.current,
        committed_by_id: committing_staff.id
      )
      employee = create(:employee, company: company)
      create(:payroll_item, company: company, pay_period: period, employee: employee, gross_pay: 1000, net_pay: 800, total_deductions: 200)
      receipt = PayrollRunReceipts::Generator.create!(pay_period: period, run_kind: "regular", issued_at: Time.current)

      with_portal_email do
        PortalNotifications.payroll_commit_receipt!(receipt, actor: committing_staff)

        # Mutate live pay_period pay_date after receipt snapshot was frozen and before dispatch
        period.update_columns(pay_date: Date.new(2026, 12, 5))

        PortalNotifications::Dispatcher.run!(now: Time.current + 3.minutes)

        payload = captured_portal_emails.sole
        expect(payload[:text]).to include("Nov 20, 2026")
        expect(payload[:text]).not_to include("Dec 5, 2026")
      end
    end
  end

  it "rolls back partial delivery ledgers atomically on enqueue failure and recovers durably via NotificationEnqueuer in Dispatcher#run!" do
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 11, 27, 10, 0, 0)) do
      create(:tax_table, tax_year: 2026)
      switch = ModuleSwitch.turn_on!(company, ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, actor: committing_staff, expected_id: nil, checks: {})
      list_portal_recipient!(company, user: committing_staff)
      list_portal_recipient!(company, user: second_staff)

      employee = create(:employee, company: company, department: nil, pay_rate: 25, pay_frequency: "biweekly", allowances: 0)
      period = create(
        :pay_period,
        :calculated,
        company: company,
        start_date: Date.new(2026, 11, 1),
        end_date: Date.new(2026, 11, 14),
        pay_date: Date.new(2026, 11, 20),
        calculated_by_id: committing_staff.id,
        calculated_at: Time.current - 1.hour
      )
      item = period.payroll_items.build(employee: employee, employment_type: "hourly", pay_rate: 25, hours_worked: 40)
      PayrollCalculator.for(employee, item).calculate
      item.save!
      PayPeriodLifecycleService.new(pay_period: period, actor: committing_staff).approve!

      with_portal_email do
        create_calls = 0
        allow(PortalNotificationDelivery).to receive(:create!).and_wrap_original do |method, *args, **kwargs|
          attrs = args.first || kwargs
          if attrs[:channel] == "receipt_email"
            create_calls += 1
            raise ActiveRecord::StatementInvalid, "simulated delivery #2 write failure" if create_calls == 2
          end
          method.call(*args, **kwargs)
        end

        PayPeriodLifecycleService.new(pay_period: period, actor: committing_staff).commit!

        receipt = period.reload.payroll_run_receipt
        expect(receipt).to be_present
        expect(receipt.enqueue_staff_notification).to be(true)
        # Zero partial ledger rows left behind!
        expect(PortalNotificationEvent.where(event_type: "payroll_commit_receipt", subject: receipt)).to be_empty
        expect(PortalNotificationDelivery.where(channel: "receipt_email")).to be_empty

        # Even if switch is turned OFF before recovery, Dispatcher#run! recovers and sends to ALL recipients
        ModuleSwitch.turn_off!(company, ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, actor: committing_staff, expected_id: switch.id, reason: "Turn off after commit")
        allow(PortalNotificationDelivery).to receive(:create!).and_call_original

        PortalNotifications::Dispatcher.run!(now: Time.current + 3.minutes)

        event = PortalNotificationEvent.find_by!(event_type: "payroll_commit_receipt", subject: receipt)
        expect(event.deliveries.order(:id).pluck(:user_id)).to contain_exactly(committing_staff.id, second_staff.id)
        expect(event.deliveries.pluck(:status).uniq).to eq([ "sent" ])
        expect(captured_portal_emails.pluck(:to)).to contain_exactly("committer@example.test", "second@example.test")
      end
    end
  end

  it "never widens explicit_list to fallback_staff during enqueue recovery after the last explicit recipient is removed" do
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 11, 27, 10, 0, 0)) do
      create(:tax_table, tax_year: 2026)
      ModuleSwitch.turn_on!(company, ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, actor: committing_staff, expected_id: nil, checks: {})
      # Explicit list has ONLY committing_staff (Alice), while second_staff (Bob) is also eligible fallback staff
      alice_row = list_portal_recipient!(company, user: committing_staff)

      employee = create(:employee, company: company, department: nil, pay_rate: 25, pay_frequency: "biweekly", allowances: 0)
      period = create(
        :pay_period,
        :calculated,
        company: company,
        start_date: Date.new(2026, 11, 1),
        end_date: Date.new(2026, 11, 14),
        pay_date: Date.new(2026, 11, 20),
        calculated_by_id: committing_staff.id,
        calculated_at: Time.current - 1.hour
      )
      item = period.payroll_items.build(employee: employee, employment_type: "hourly", pay_rate: 25, hours_worked: 40)
      PayrollCalculator.for(employee, item).calculate
      item.save!
      PayPeriodLifecycleService.new(pay_period: period, actor: committing_staff).approve!

      with_portal_email do
        # Simulate immediate enqueue failure leaving 0 events/deliveries behind
        allow(PortalNotifications).to receive(:record!).and_raise(ActiveRecord::StatementInvalid, "simulated immediate enqueue outage")
        PayPeriodLifecycleService.new(pay_period: period, actor: committing_staff).commit!

        receipt = period.reload.payroll_run_receipt
        expect(receipt).to be_present
        expect(receipt.enqueue_staff_notification).to be(true)
        expect(receipt.staff_notification_plan).to eq(
          "source" => "explicit_list",
          "user_ids" => [ committing_staff.id ]
        )
        expect(PortalNotificationEvent.where(event_type: "payroll_commit_receipt", subject: receipt)).to be_empty

        # Remove the last explicit recipient BEFORE recovery runs
        alice_row.destroy!
        allow(PortalNotifications).to receive(:record!).and_call_original

        PortalNotifications::Dispatcher.run!(now: Time.current + 3.minutes)

        event = PortalNotificationEvent.find_by!(event_type: "payroll_commit_receipt", subject: receipt)
        expect(event.recipient_status).to eq("no_recipients")
        expect(event.deliveries.sole).to have_attributes(
          recipient_key: "none",
          status: "skipped",
          skip_reason: "no_recipients"
        )
        expect(captured_portal_emails).to be_empty
      end
    end
  end

  it "never sends fallback_staff emails during enqueue recovery if an explicit recipient is added before recovery" do
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 11, 27, 10, 0, 0)) do
      create(:tax_table, tax_year: 2026)
      ModuleSwitch.turn_on!(company, ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, actor: committing_staff, expected_id: nil, checks: {})
      third_staff = create(:user, organization: company.organization, company: company, role: "manager", email: "third@example.test", name: "Third Staff")
      create(:company_assignment, user: third_staff, company: company)

      # No explicit staff rows at commit time -> fallback_staff plan
      employee = create(:employee, company: company, department: nil, pay_rate: 25, pay_frequency: "biweekly", allowances: 0)
      period = create(
        :pay_period,
        :calculated,
        company: company,
        start_date: Date.new(2026, 11, 1),
        end_date: Date.new(2026, 11, 14),
        pay_date: Date.new(2026, 11, 20),
        calculated_by_id: committing_staff.id,
        calculated_at: Time.current - 1.hour
      )
      item = period.payroll_items.build(employee: employee, employment_type: "hourly", pay_rate: 25, hours_worked: 40)
      PayrollCalculator.for(employee, item).calculate
      item.save!
      PayPeriodLifecycleService.new(pay_period: period, actor: committing_staff).approve!

      with_portal_email do
        allow(PortalNotifications).to receive(:record!).and_raise(ActiveRecord::StatementInvalid, "simulated immediate enqueue outage")
        PayPeriodLifecycleService.new(pay_period: period, actor: committing_staff).commit!

        receipt = period.reload.payroll_run_receipt
        expect(receipt.staff_notification_plan["source"]).to eq("fallback_staff")
        expect(receipt.staff_notification_plan["user_ids"]).to contain_exactly(committing_staff.id, second_staff.id, third_staff.id)

        # Configure explicit recipient BEFORE recovery runs
        list_portal_recipient!(company, user: third_staff)
        allow(PortalNotifications).to receive(:record!).and_call_original

        PortalNotifications::Dispatcher.run!(now: Time.current + 3.minutes)

        event = PortalNotificationEvent.find_by!(event_type: "payroll_commit_receipt", subject: receipt)
        expect(event.recipient_status).to eq("no_recipients")
        expect(event.deliveries.sole).to have_attributes(
          recipient_key: "none",
          status: "skipped",
          skip_reason: "no_recipients"
        )
        expect(captured_portal_emails).to be_empty
      end
    end
  end

  it "defers an entire mixed-version batch containing an unknown sibling without raising while dispatching unrelated due deliveries" do
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 11, 27, 10, 0, 0)) do
      list_portal_recipient!(company, user: committing_staff)
      receipt = create_receipt

      with_portal_email do
        # Unrelated due delivery that must still dispatch
        PortalNotifications.payroll_commit_receipt!(receipt, actor: committing_staff)
        unrelated_delivery = PortalNotificationEvent.find_by!(event_type: "payroll_commit_receipt", subject: receipt).deliveries.sole

        # Known delivery placed into a mixed-version batch
        known_event = PortalNotifications.record!(
          event_type: "admin_override",
          company: company,
          actor: second_staff,
          subject: company,
          dedupe_key: "admin_override:mixed:#{SecureRandom.hex(4)}",
          metadata: { recipient_scope: "account_team" }
        )
        known_mixed_delivery = known_event.deliveries.find_by!(user: committing_staff)
        known_mixed_delivery.update!(batch_key: "mixed-v2-test", attempts: 1, deliver_after: Time.current - 5.minutes)

        # Unknown future sibling sharing the same batch_key
        now_sql = ActiveRecord::Base.connection.quote(Time.current - 5.minutes)
        future_event_id = ActiveRecord::Base.connection.select_value(<<~SQL).to_i
          INSERT INTO portal_notification_events
            (organization_id, company_id, event_type, category, subject_type, subject_id, dedupe_key, recipient_status, occurred_at, metadata, created_at, updated_at)
          VALUES
            (#{company.organization_id}, #{company.id}, 'future_unknown_event_v99', 'future_unknown_category_v99', 'FutureUnknownModelV99', 888888,
             'future:mixed:v99:#{SecureRandom.hex(6)}', 'recipients', #{now_sql}, '{}'::jsonb, #{now_sql}, #{now_sql})
          RETURNING id
        SQL
        future_mixed_delivery_id = ActiveRecord::Base.connection.select_value(<<~SQL).to_i
          INSERT INTO portal_notification_deliveries
            (portal_notification_event_id, company_id, user_id, recipient_key, channel, delivery_mode, status, batch_key, attempts, deliver_after, created_at, updated_at)
          VALUES
            (#{future_event_id}, #{company.id}, #{committing_staff.id}, 'user:#{committing_staff.id}', 'email', 'immediate', 'pending', 'mixed-v2-test', 1, #{now_sql}, #{now_sql}, #{now_sql})
          RETURNING id
        SQL

        expect do
          PortalNotifications::Dispatcher.run!(now: Time.current + 3.minutes)
        end.not_to raise_error

        # Mixed batch stays pending as a unit
        expect(known_mixed_delivery.reload.status).to eq("pending")
        expect(PortalNotificationDelivery.find(future_mixed_delivery_id).status).to eq("pending")
        # Unrelated due delivery still dispatched cleanly
        expect(unrelated_delivery.reload.status).to eq("sent")
        expect(captured_portal_emails.size).to eq(1)
        expect(captured_portal_emails.sole[:subject]).to include(receipt.receipt_number)
      end
    end
  end
end

RSpec.describe "PortalNotifications.enqueue_commit_receipt_after_commit! outer-transaction deferral", :portal_notifications do
  self.use_transactional_tests = false

  it "defers payroll_commit_receipt! until an outer transaction commits and skips it if the outer transaction rolls back" do
    org = nil
    company = nil
    staff = nil
    tax_table = nil
    created_tax_table = false

    begin
      tax_table = TaxTable.find_by(tax_year: 2026)
      unless tax_table
        tax_table = create(:tax_table, tax_year: 2026)
        created_tax_table = true
      end
      org = create(:organization, slug: "outer-tx-#{SecureRandom.hex(6)}")
      company = create(:company, organization: org, name: "Outer Tx Co", demo: false, auto_create_fit_check: false)
      staff = create(:user, organization: org, company: company, role: "org_admin", email: "outer.tx.#{SecureRandom.hex(4)}@example.test", name: "Outer Tx Staff")
      list_portal_recipient!(company, user: staff)
      ModuleSwitch.turn_on!(company, ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, actor: staff, expected_id: nil, checks: {})

      employee = create(:employee, company: company, department: nil, pay_rate: 25, pay_frequency: "biweekly", allowances: 0)

      build_approved_period = lambda do |start_date:, end_date:, pay_date:|
        period = create(
          :pay_period,
          :calculated,
          company: company,
          start_date: start_date,
          end_date: end_date,
          pay_date: pay_date,
          calculated_by_id: staff.id,
          calculated_at: Time.current - 1.hour
        )
        item = period.payroll_items.build(employee: employee, employment_type: "hourly", pay_rate: 25, hours_worked: 40)
        PayrollCalculator.for(employee, item).calculate
        item.save!
        PayPeriodLifecycleService.new(pay_period: period, actor: staff).approve!
        period
      end

      with_portal_email do
        # 1. Outer transaction commits -> notification fires ONLY after outer commit
        period_committed = build_approved_period.call(
          start_date: Date.new(2026, 11, 1),
          end_date: Date.new(2026, 11, 14),
          pay_date: Date.new(2026, 11, 20)
        )
        events_during_outer_tx = nil
        ApplicationRecord.transaction(joinable: true) do
          PayPeriodLifecycleService.new(pay_period: period_committed, actor: staff).commit!
          events_during_outer_tx = PortalNotificationEvent.where(event_type: "payroll_commit_receipt", company: company).count
        end

        expect(events_during_outer_tx).to eq(0)
        committed_receipt = period_committed.reload.payroll_run_receipt
        expect(committed_receipt).to be_present
        expect(PortalNotificationEvent.where(event_type: "payroll_commit_receipt", subject: committed_receipt).count).to eq(1)

        # 2. Outer transaction rolls back -> notification never executes
        period_rolled_back = build_approved_period.call(
          start_date: Date.new(2026, 11, 15),
          end_date: Date.new(2026, 11, 28),
          pay_date: Date.new(2026, 12, 4)
        )
        expect(PortalNotifications).not_to receive(:payroll_commit_receipt!)
        ApplicationRecord.transaction(joinable: true) do
          PayPeriodLifecycleService.new(pay_period: period_rolled_back, actor: staff).commit!
          raise ActiveRecord::Rollback
        end
        expect(period_rolled_back.reload).not_to be_committed
        expect(PortalNotificationEvent.where(event_type: "payroll_commit_receipt", company: company).count).to eq(1)
      end
    ensure
      if company
        ActiveRecord::Base.connection.transaction do
          ActiveRecord::Base.connection.execute("ALTER TABLE payroll_run_receipts DISABLE TRIGGER payroll_run_receipts_append_only")
          PayrollRunReceipt.where(company_id: company.id).delete_all
          ActiveRecord::Base.connection.execute("ALTER TABLE payroll_run_receipts ENABLE TRIGGER payroll_run_receipts_append_only")

          ActiveRecord::Base.connection.execute("ALTER TABLE check_events DISABLE TRIGGER USER")
          CheckEvent.where(company_id: company.id).delete_all
          ActiveRecord::Base.connection.execute("ALTER TABLE check_events ENABLE TRIGGER USER")

          PayrollLiabilityEntry.where(company_id: company.id).delete_all if defined?(PayrollLiabilityEntry)
          PayrollLiabilityPosting.where(company_id: company.id).delete_all if defined?(PayrollLiabilityPosting)
          item_ids = PayrollItem.where(company_id: company.id).select(:id)
          PayrollItemEarning.where(payroll_item_id: item_ids).delete_all
          PayrollItemDeduction.where(payroll_item_id: item_ids).delete_all
          PayrollItemFieldEntry.where(payroll_item_id: item_ids).delete_all
          PayrollItem.where(company_id: company.id).delete_all
          CompanyYtdTotal.where(company_id: company.id).delete_all
          emp_ids = Employee.where(company_id: company.id).select(:id)
          EmployeeYtdTotal.where(employee_id: emp_ids).delete_all
          PayPeriod.where(company_id: company.id).delete_all
          EmployeeWageRateVersion.where(employee_id: emp_ids).delete_all
          EmployeeWageRate.where(employee_id: emp_ids).delete_all
          EmployeeCompensationChange.where(employee_id: emp_ids).delete_all
          EmployeeStatusEvent.where(company_id: company.id).delete_all
          Employee.where(company_id: company.id).delete_all
          PortalNotificationDelivery.where(company_id: company.id).delete_all
          PortalNotificationEvent.where(company_id: company.id).delete_all
          PortalNotificationRecipient.where(company_id: company.id).delete_all
          ActiveRecord::Base.connection.execute("ALTER TABLE company_module_switches DISABLE TRIGGER company_module_switches_close_once")
          CompanyModuleSwitch.where(company_id: company.id).delete_all
          ActiveRecord::Base.connection.execute("ALTER TABLE company_module_switches ENABLE TRIGGER company_module_switches_close_once")
          AuditLog.where(company_id: company.id).delete_all
          CompanyAssignment.where(company_id: company.id).delete_all
          User.where(id: staff.id).delete_all if staff
          Company.where(id: company.id).delete_all
          Organization.where(id: org.id).delete_all if org
        end
      end
      TaxTable.where(id: tax_table.id).delete_all if created_tax_table && tax_table
    end
  end
end
