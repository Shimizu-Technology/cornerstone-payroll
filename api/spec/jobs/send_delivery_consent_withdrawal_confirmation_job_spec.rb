# frozen_string_literal: true

require "rails_helper"

RSpec.describe SendDeliveryConsentWithdrawalConfirmationJob, :portal_notifications do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, name: "Harbor Finch Bistro") }

  before { DeliveryDisclosures::DraftSeeds.seed! }

  def withdrawn_consent(target_company = company, email: "jordan.reyes@example.test", kind: "pay_statements")
    employee = create(:employee, company: target_company, email: email, email_verified_at: 1.day.ago)
    # A demo login needs an allow-listed address of its own.
    login_email = "login.#{SecureRandom.hex(3)}@example.test"
    ENV[DemoOutbound::ENV_KEY] = [ ENV[DemoOutbound::ENV_KEY], login_email ].compact.join(",") if target_company.demo?
    user = create(:user, company: target_company, role: "portal_employee", email: login_email)
    link = EmployeeAccountLink.create!(user: user, company: target_company, employee: employee, status: "active", activated_at: 1.hour.ago)
    disclosure = DeliveryDisclosure.current_for(kind)
    DeliveryConsent.create!(
      company: target_company, user: user, employee: employee, employee_account_link: link, delivery_disclosure: disclosure,
      kind: kind, disclosure_version: disclosure.version, disclosure_digest: disclosure.digest, given_at: 1.hour.ago,
      method: kind == "w2gu" ? "employee_portal_pdf_verified" : "employee_portal_checkbox",
      access_proof_verified_at: (1.hour.ago if kind == "w2gu"),
      withdrawn_at: 1.minute.ago, withdrawn_by_user: user, withdrawal_confirmation_status: "pending"
    )
  end

  def audits(outcome)
    AuditLog.where(action: "employee_delivery_consents#withdrawal_confirmation_#{outcome}")
  end

  it "retries a transport failure with the same idempotency key and sends once" do
    consent = withdrawn_consent
    with_portal_email do
      calls = 0
      allow(PortalNotifications::Transport).to receive(:deliver).and_wrap_original do |original, payload, idempotency_key:|
        calls += 1
        raise Timeout::Error, "provider timeout" if calls == 1

        original.call(payload, idempotency_key: idempotency_key)
      end

      expect { DeliveryConsents::WithdrawalConfirmation.deliver_pending!(consent.id) }
        .to raise_error(DeliveryConsents::WithdrawalConfirmation::DeliveryError) { |error| expect(error.message).not_to include("@") }
      expect(consent.reload).to have_attributes(withdrawal_confirmation_status: "failed", withdrawal_confirmation_attempts: 1)
      expect(audits("failed").sole.metadata).to include("attempt" => 1, "error_class" => "Timeout::Error")
      expect(DeliveryConsents::WithdrawalConfirmation.state_for(consent)).to eq(status: "sending")

      expect(described_class.perform_now(consent.id)).to eq(:captured)
      expect(captured_portal_emails.sole).to include(idempotency_key: "delivery-consent-withdrawn-#{consent.id}")
      expect(consent.reload).to have_attributes(withdrawal_confirmation_status: "sent", withdrawal_confirmation_attempts: 2)
      expect(audits("sent").count).to eq(1)

      described_class.perform_now(consent.id)
      expect(captured_portal_emails.size).to eq(1)
    end
  end

  it "re-enqueues itself on a transport failure" do
    consent = withdrawn_consent
    with_portal_email do
      allow(PortalNotifications::Transport).to receive(:deliver).and_raise(Timeout::Error)
      expect { described_class.perform_now(consent.id) }.to have_enqueued_job(described_class).with(consent.id)
    end
  end

  it "has the sweep send a confirmation whose job was lost, and give up after the last attempt" do
    lost = withdrawn_consent
    exhausted = withdrawn_consent(email: "casey.cruz@example.test")
    exhausted.update_columns(withdrawal_confirmation_status: "failed", withdrawal_confirmation_attempts: 5, updated_at: 1.hour.ago)

    with_portal_email do
      described_class.perform_now
      expect(captured_portal_emails.pluck(:to)).to eq([ "jordan.reyes@example.test" ])
    end
    expect(lost.reload.withdrawal_confirmation_status).to eq("sent")
    expect(DeliveryConsents::WithdrawalConfirmation.state_for(exhausted.reload)).to eq(status: "not_sent", reason: "delivery_failed")
  end

  it "skips a pending confirmation when email is turned off before it sends" do
    consent = withdrawn_consent
    with_portal_email(enabled: false) { described_class.perform_now(consent.id) }

    expect(captured_portal_emails).to be_empty
    expect(consent.reload).to have_attributes(withdrawal_confirmation_status: "skipped",
      withdrawal_confirmation_skip_reason: "email_delivery_disabled")
    expect(audits("skipped").sole).to have_attributes(actor_type: "system_job")
  end

  describe "a demo company's confirmation" do
    let(:demo) { create_demo_company(organization: organization) }

    around do |example|
      previous = ENV[DemoOutbound::ENV_KEY]
      example.run
    ensure
      ENV[DemoOutbound::ENV_KEY] = previous
    end

    before do
      # The demo's employee app is otherwise off; open it to exercise the allow-list itself.
      allow_any_instance_of(CompanyFeatures).to receive(:employee_portal_enabled?).and_return(true)
    end

    it "goes only to an allow-listed address" do
      ENV[DemoOutbound::ENV_KEY] = "someone.else@example.net"
      refused = TenantScope.with_company(demo.id) { withdrawn_consent(demo, email: "demo.worker@example.test") }
      with_portal_email { described_class.perform_now(refused.id) }
      expect(captured_portal_emails).to be_empty
      expect(refused.reload).to have_attributes(withdrawal_confirmation_status: "skipped",
        withdrawal_confirmation_skip_reason: "recipient_not_allowed")

      ENV[DemoOutbound::ENV_KEY] = "Demo.Listed@example.test"
      listed = TenantScope.with_company(demo.id) { withdrawn_consent(demo, email: "demo.listed@example.test", kind: "w2gu") }
      with_portal_email do
        described_class.perform_now(listed.id)
        expect(captured_portal_emails.sole).to include(to: [ "demo.listed@example.test" ],
          subject: "[Demo] Confirmation: you turned off electronic Form W-2GU")
      end
      expect(listed.reload.withdrawal_confirmation_status).to eq("sent")
    end
  end

  it "can't be scheduled from a view-only support session" do
    consent = withdrawn_consent
    consent.update_columns(withdrawal_confirmation_status: nil)
    Current.set(view_as_grant: instance_double(ViewAsGrant)) do
      expect { DeliveryConsents::WithdrawalConfirmation.schedule!(consent, employee: consent.employee) }
        .to raise_error(ActiveRecord::ReadOnlyError)
    end
    expect(consent.reload.withdrawal_confirmation_status).to be_nil
  end
end
