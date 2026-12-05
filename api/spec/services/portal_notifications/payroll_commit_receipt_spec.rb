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
end
