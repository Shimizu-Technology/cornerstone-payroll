# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Portal notification catalog", :portal_notifications do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers

  let(:company) { create(:company, name: "Synthetic Client") }
  let(:staff) { create(:user, role: "admin", company: company) }
  let(:manager) { create(:user, role: "client", company: company, client_access_level: "manager") }
  let(:viewer) { create(:user, role: "client", company: company, client_access_level: "viewer") }
  let(:employee) { create(:employee, company: company, first_name: "PrivateEmployee", email: "synthetic@example.test") }
  let(:foreign_staff) { create(:user, role: "super_admin") }
  let(:period) { create(:pay_period, company: company, status: "committed", committed_at: 1.minute.ago) }

  around do |example|
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 11, 27, 6))
    example.run
  ensure
    travel_back
  end

  before do
    create(:company_assignment, user: manager, company: company)
    create(:company_assignment, user: viewer, company: company)
    list_portal_recipient!(company, user: staff)
    list_portal_recipient!(company, email: foreign_staff.email)
  end

  def assert_delivery(event, user, mode)
    expect(event.deliveries.find_by!(user: user)).to have_attributes(delivery_mode: mode, status: "pending")
  end

  def assert_opt_out(event, user, mode)
    assert_delivery(event, user, mode)
    PortalNotifications::Preferences.update!(user, event.category => "off")
    travel_to(event.deliveries.find_by!(user: user).deliver_after + 1.second)
    PortalNotifications::Dispatcher.run!
    expect(event.deliveries.find_by!(user: user).reload.skip_reason).to eq("preference_off")
    expect(captured_portal_emails.pluck(:to)).not_to include(user.email, foreign_staff.email)
  end

  def assert_copy(event, path)
    email = PortalNotifications::Email.new(audience: event.audience, delivery_mode: "digest", events: [ event ])
    payload = email.payload(from: "alerts@example.test", to: staff.email)
    expect(payload[:subject]).to include(company.name)
    expect(payload[:text]).to include("/companies/#{company.id}/#{path}")
    expect(payload[:html]).to include('role="presentation"')
    expect([ payload, event.metadata ].to_json).not_to include("PrivateEmployee", "PrivateReason", "1234.56")
  end

  it "records one final-payroll digest per eligible client audience and honors opt-out" do
    with_portal_email do
      2.times { PortalNotifications.payroll_committed!(period, actor: staff) }
      events = PortalNotificationEvent.where(event_type: "payroll_committed")
      expect(events.count).to eq(2)
      expect(events.flat_map { |event| event.deliveries.pluck(:user_id) }).to contain_exactly(manager.id, viewer.id)
      manager_event = events.detect(&:client_managers_only?)
      viewer_event = events.detect(&:client_viewers_only?)
      assert_copy(manager_event, "pay-runs/#{period.id}/overview")
      assert_delivery(viewer_event, viewer, "digest")
      assert_opt_out(manager_event, manager, "digest")
      expect(captured_portal_emails.pluck(:to)).to eq([ viewer.email ])
    end
  end

  it "records an idempotent rollback alert with a mandatory in-org super-admin audience" do
    supervisor = create(:user, role: "super_admin", company: company)
    actor = create(:user, role: "super_admin", company: company)
    period.update_columns(correction_status: "voided")
    expect { PortalNotifications.payroll_reopened!(period, actor: actor, action_id: nil) }.to raise_error(ArgumentError)
    with_portal_email do
      2.times { PortalNotifications.payroll_reopened!(period, actor: actor, action_id: 15) }
      events = PortalNotificationEvent.where(event_type: "payroll_reopened")
      expect(events.count).to eq(4)
      oversight = events.detect(&:super_admin_alert?)
      expect(oversight.deliveries.pluck(:user_id)).to eq([ supervisor.id ])
      assert_delivery(oversight, supervisor, "immediate")
      assert_delivery(events.detect(&:client_managers_only?), manager, "immediate")
      assert_delivery(events.detect(&:client_viewers_only?), viewer, "digest")
      account_team = events.find { |event| event.metadata["recipient_scope"] == "account_team" }
      assert_delivery(account_team, staff, "immediate")
      expect(events.flat_map { |event| event.deliveries.pluck(:user_id).compact }).to contain_exactly(manager.id, viewer.id, staff.id, supervisor.id)
      assert_copy(oversight, "pay-runs/#{period.id}/work")
      expect { PortalNotifications::Preferences.update!(supervisor, oversight.category => "off") }.to raise_error(ArgumentError)
      travel(3.minutes) { PortalNotifications::Dispatcher.run! }
      expect(captured_portal_emails.pluck(:to)).to contain_exactly(manager.email, staff.email, supervisor.email)
    end
  end

  it "routes administrative alerts to pay runs and delivers only one copy to a listed super admin" do
    supervisor = create(:user, role: "super_admin", company: company)
    actor = create(:user, role: "org_admin", company: company)
    list_portal_recipient!(company, user: supervisor)
    entry = AdminOverride.create!(company: company, subject: company, actor: actor, action: "retry_stub_posting",
      reason: "PrivateReason for synthetic testing", before_snapshot: {}, after_snapshot: {}, preflight_result: {})
    with_portal_email do
      PortalNotifications.admin_override!(entry, client_managers: true)
      events = PortalNotificationEvent.where(event_type: "admin_override")
      expect(events.map { |event| PortalNotifications::Email.destination_group(event) }.uniq)
        .to contain_exactly([ :admin_override, company.id, "staff" ], [ :admin_override, company.id, "client" ])
      events.each { |event| assert_copy(event, "pay-runs") }

      travel(3.minutes) { PortalNotifications::Dispatcher.run! }
      expect(captured_portal_emails.pluck(:to)).to contain_exactly(manager.email, staff.email, supervisor.email)
    end
  end

  it "sends contact confirmations by digest to managers other than the actor and to the account team" do
    enable_employee_app!(company)
    company.client_operating_profiles.last.update!(options: { employee_portal: { features: { profile_requests: true } } })
    actor = create(:user, :with_client_assignment, company: company)
    entry = EmployeeContactChangeToConfirm.create!(company: company, employee: employee, changed_by: actor, change_kind: "contact",
      before_values: {}, after_values: { phone: "1234.56" })
    with_portal_email do
      PortalNotifications.employee_contact_changed!(entry, actor: actor)
      client_event = PortalNotificationEvent.find_by!(event_type: "employee_contact_changed")
      staff_event = PortalNotificationEvent.find_by!(event_type: "employee_contact_confirmation_requested")
      expect(client_event.deliveries.pluck(:user_id)).to eq([ manager.id ])
      assert_copy(client_event, "change-requests?view=contact")
      assert_copy(staff_event, "contact-changes-to-confirm")
      assert_delivery(staff_event, staff, "digest")
      assert_opt_out(client_event, manager, "digest")
    end
  end

  it "keeps the demo marker and footer on branded portal mail" do
    demo = create_demo_company(organization: company.organization)
    event = PortalNotificationEvent.new(company: demo, event_type: "payroll_committed",
      category: "payroll_finalized", subject: create(:pay_period, company: demo))
    email = PortalNotifications::Email.new(audience: "client", delivery_mode: "digest", events: [ event ])
    expect(email.subject).to start_with("[Demo] Payroll committed")
    expect(email.text).to include("Demo company. Not a real payroll record.")
    expect(email.html).to include("Demo company. Not a real payroll record.")
  end

  it "shows the client logo in client portal emails when public logo is live and falls back for staff or disabled subdomains" do
    company.organization.update!(name: "Tasa Bookkeeping")
    company.update!(
      subdomain_slug: "synthetic-client",
      branding: { "display_name" => "Synthetic Cafe" },
      brand_logo_storage_key: "tenant-brand/company-#{company.id}/abc.png",
      brand_logo_content_type: "image/png",
      brand_logo_sha256: "a" * 64,
      brand_logo_byte_size: 512
    )
    enable_employee_app!(company)
    profile = company.client_operating_profiles.last
    profile.update!(options: profile.options.merge("subdomain_enabled" => true))
    TenantSubdomainRegistry.invalidate!
    event = PortalNotificationEvent.new(company: company, event_type: "payroll_committed",
      category: "payroll_finalized", subject: period)
    review_event = PortalNotificationEvent.new(company: company, event_type: "payroll_review_published",
      category: "payroll_updates", subject: period)

    origin_keys = %w[PUBLIC_API_URL EMPLOYEE_API_URL RENDER_EXTERNAL_URL]
    previous_origins = ENV.to_h.slice(*origin_keys)
    origin_keys.each { |k| ENV.delete(k) }
    begin
      # Without any configured public API origin, client emails fall back to the firm name.
      unconfigured_email = PortalNotifications::Email.new(audience: "client", delivery_mode: "digest", events: [ event ])
      expect(unconfigured_email.html).not_to include("/tenant_branding/logo/")
      expect(unconfigured_email.html).to include("Tasa Bookkeeping")

      # An API URL with a path (e.g. /api/v1) also falls back cleanly instead of producing broken URLs.
      ENV["EMPLOYEE_API_URL"] = "https://employee-api.example.com/api/v1"
      invalid_origin_email = PortalNotifications::Email.new(audience: "client", delivery_mode: "digest", events: [ event ])
      expect(invalid_origin_email.html).not_to include("/tenant_branding/logo/")
      expect(invalid_origin_email.html).to include("Tasa Bookkeeping")

      # Uses EMPLOYEE_API_URL (already configured on production web/worker) without requiring PUBLIC_API_URL.
      ENV["EMPLOYEE_API_URL"] = "https://employee-api.example.com"
      client_email = PortalNotifications::Email.new(audience: "client", delivery_mode: "digest", events: [ event ])
      expect(client_email.html).to include(%(src="https://employee-api.example.com/api/v1/public/tenant_branding/logo/synthetic-client/#{'a' * 16}.png"))
      expect(client_email.html).to include('alt="Synthetic Cafe"')
      expect(client_email.html).to include("Tasa Bookkeeping")

      review_email = PortalNotifications::Email.new(audience: "client", delivery_mode: "immediate", events: [ review_event ])
      expect(review_email.html).to include(%(src="https://employee-api.example.com/api/v1/public/tenant_branding/logo/synthetic-client/#{'a' * 16}.png"))
      # The header, above the first heading, names the firm; the body does on its own.
      expect(review_email.html.split("<h1").first).to include("Tasa Bookkeeping")

      # Staff emails never switch to the client's logo.
      staff_email = PortalNotifications::Email.new(audience: "staff", delivery_mode: "digest", events: [ event ])
      expect(staff_email.html).not_to include("/tenant_branding/logo/")
      expect(staff_email.html).to include("Cornerstone Payroll")

      # Disabled subdomain falls back to the firm name.
      profile.update!(options: { subdomain_enabled: false })
      disabled_email = PortalNotifications::Email.new(audience: "client", delivery_mode: "digest", events: [ event ])
      expect(disabled_email.html).not_to include("/tenant_branding/logo/")
      expect(disabled_email.html).to include("Tasa Bookkeeping")
    ensure
      origin_keys.each { |k| ENV[k] = previous_origins[k] }
    end
  end

  it "keeps separate client preference categories for managers and viewers" do
    enable_employee_app!(company)
    company.client_operating_profiles.last.update!(options: { employee_portal: { features: { profile_requests: true } } })
    expect(PortalNotifications::Preferences.categories_for(manager)).to include("address_approvals", "contact_changes", "payroll_corrections")
    expect(PortalNotifications::Preferences.categories_for(manager)).not_to include("payroll_viewer_updates")
    expect(PortalNotifications::Preferences.categories_for(viewer)).to include("payroll_viewer_updates", "payroll_finalized")
    expect(PortalNotifications::Preferences.categories_for(viewer)).not_to include("address_approvals", "contact_changes", "payroll_corrections")
  end

  it "does not flag a client with a configured account team whose only member acted" do
    PortalNotificationRecipient.where(company: company).extra_emails.delete_all
    thread = create(:client_portal_thread, company: company, created_by: manager)
    event = PortalNotifications.record!(event_type: "client_message", company: company, actor: staff,
      subject: thread, dedupe_key: "actor-only")
    expect(event.recipient_status).to eq("actor_only")
    expect(event.deliveries.sole.skip_reason).to eq("actor_only")
    expect(PortalNotificationEvent.without_staff_recipients).not_to include(event)
  end

  it "includes both the address request and a generic update in a mixed digest" do
    address = PortalNotificationEvent.new(company: company, event_type: "address_approval_requested", category: "address_approvals")
    decision = PortalNotificationEvent.new(company: company, event_type: "employee_change_decided", category: "employee_change_decisions")
    email = PortalNotifications::Email.new(audience: "client", delivery_mode: "digest", events: [ address, decision ])
    expect(email.subject).to start_with("Daily portal digest")
    expect(email.text).to include("An employee address request is pending.", PortalNotifications::Email::UPDATE_LINE)
  end

  it "delivers the lock generation after the automatic lock window ends" do
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 11, 27, 7))
    enable_employee_app!(company)
    link = invite!(employee, actor: staff, delivery: "code").link
    link.update!(activation_locked_at: Time.current, activation_locked_until: 24.hours.from_now)
    with_portal_email do
      event = PortalNotifications.employee_link_event!("employee_signup_locked", link, generation: link.activation_locked_at)
      row = event.deliveries.find_by!(user: staff)
      travel_to(row.deliver_after + 1.second)
      expect(link.reload).not_to be_activation_locked
      PortalNotifications::Dispatcher.run!
      expect(row.reload.status).to eq("sent")
    end
  end

  it "waits to record the expiring-invite reminder until a locked link becomes eligible" do
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 11, 27, 7))
    enable_employee_app!(company)
    link = invite!(employee, actor: staff, delivery: "code").link
    link.update!(invite_expires_at: 2.days.from_now, activation_locked_at: Time.current, activation_locked_until: 24.hours.from_now)
    events = PortalNotificationEvent.where(event_type: "employee_invite_expiring", subject: link)
    ExpireEmployeeLinksJob.perform_now
    expect(events).to be_empty

    travel_to(25.hours.from_now)
    ExpireEmployeeLinksJob.perform_now
    expect(events.sole.recipient_status).to eq("recipients")
  end

  %w[employee_signup_locked employee_invite_expiring].each do |event_type|
    it "sends #{event_type} only to the account team by digest and honors opt-out" do
      enable_employee_app!(company)
      link = invite!(employee, actor: staff, delivery: "code").link
      now = Time.current
      if event_type == "employee_signup_locked"
        link.update!(activation_locked_at: now, activation_locked_until: now + 24.hours)
        generation = link.activation_locked_at
      else
        link.update!(invite_expires_at: now + 2.days)
      end
      with_portal_email do
        2.times do
        if event_type == "employee_invite_expiring"
          ExpireEmployeeLinksJob.perform_now(now: now)
        else
          PortalNotifications.employee_link_event!(event_type, link, generation: generation)
        end
      end
        event = PortalNotificationEvent.find_by!(event_type: event_type)
        expect(event.deliveries.where.not(user_id: nil).pluck(:user_id)).to eq([ staff.id ])
        assert_copy(event, "employee-app/rollout")
        assert_opt_out(event, staff, "digest")
      end
    end
  end

  it "alerts only the account team when current W-2s are ready to post" do
    filing = W2FilingReadiness.create!(company: company, year: 2025, status: "filing_ready",
      notes: "PrivateReason", attestation_history: [ { "notes" => "PrivateReason" } ])
    allow(EmployeeDocuments::PostW2GuCopies).to receive(:new).and_return(instance_double(EmployeeDocuments::PostW2GuCopies, posting_pending?: true))
    with_portal_email do
      2.times { PortalNotifications.w2_ready_to_post!(filing, actor: nil) }
      event = PortalNotificationEvent.find_by!(event_type: "w2_ready_to_post")
      expect(event.deliveries.where.not(user_id: nil).pluck(:user_id)).to eq([ staff.id ])
      assert_copy(event, "year-end?year=2025")
      assert_opt_out(event, staff, "immediate")
    end
  end
end
