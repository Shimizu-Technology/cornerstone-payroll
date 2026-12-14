# frozen_string_literal: true

require "rails_helper"

# p2.03b: a demo company moves into an existing, active demo organization.
# The destination keeps its own entitlements, primary company, default book
# and firm defaults; the company's logins, demo access lists, employee app
# links and kiosk pairing keep working; and anything that isn't demo on both
# sides is refused before any row changes.
RSpec.describe OrganizationCompanyTransfer do
  let!(:source) { create(:organization, demo: true, name: "Demo Source Firm", slug: "demo-source-firm") }
  let!(:source_primary) { create_live_demo_company(organization: source, name: "Source Demo HQ", fixture_key: "source-demo-hq") }
  let!(:bakery) { create_live_demo_company(organization: source, name: "Demo Bakery", fixture_key: "demo-bakery") }
  let!(:garage) { create_live_demo_company(organization: source, name: "Demo Garage", fixture_key: "demo-garage") }
  let!(:destination) { create(:organization, demo: true, name: "Demo Destination Firm", slug: "demo-destination-firm") }
  let!(:destination_primary) do
    create_live_demo_company(organization: destination, name: "Destination Demo HQ", fixture_key: "destination-demo-hq")
  end
  let!(:super_admin) { create(:user, organization: source, company: source_primary, role: :super_admin, name: "Platform Admin") }
  let!(:source_staff) { create(:user, organization: source, company: bakery, role: :org_admin, name: "Source Staffer") }
  let!(:destination_admin) do
    create(:user, organization: destination, company: destination_primary, role: :org_admin, name: "Destination Admin")
  end
  let!(:client_user) { demo_login!(bakery, :client, "Bakery Client") }
  let(:assigner) { PlatformEntitlements::InitialAssigner.new(actor: super_admin, reason: "Synthetic plan setup") }
  let(:destination_book) { destination.finance_books.find_by!(is_default: true) }

  before do
    source.update!(primary_company: source_primary)
    destination.update!(primary_company: destination_primary)
    assigner.assign_organization!(organization: destination, enforcement_mode: "enforced",
      enabled_module_keys: %w[org.firm_ops org.tax_practice])
  end

  # A demo company's logins must use an address on its approved list.
  def demo_login!(company, role, name)
    email = "#{name.parameterize}-#{SecureRandom.hex(3)}@example.org"
    DemoEmailApproval.create!(company: company, email: email, source: "admin_added")
    create(:user, organization: company.organization, company: company, role: role, name: name, email: email)
  end

  def transfer_for(company, into: destination, billing_profile: nil)
    described_class.new(company: company.reload, billing_profile: billing_profile, destination_organization: into)
  end

  def preview(company, **options)
    TenantScope.as_system(reason: "Spec: demo transfer preview") { transfer_for(company, **options).preview }
  end

  # The audit rehome function runs only in system mode, as the operator task does.
  def transfer!(company, into: destination, expected_source: source, **options)
    TenantScope.as_system(reason: "Spec: demo transfer") do
      transfer_for(company, into: into).transfer!(expected_source_organization_id: expected_source.id, actor: super_admin, **options)
    end
  end

  def open_switch!(company, key)
    CompanyModuleSwitch.create!(company: company, key: key, turned_on_at: Time.current, turned_on_by: source_staff)
  end

  describe "moving demo companies into one existing demo organization" do
    let!(:employee) { create(:employee, company: bakery, department: nil) }
    let!(:employee_user) { demo_login!(bakery, :portal_employee, "Bakery Worker") }
    let!(:account_link) do
      EmployeeAccountLink.create!(company: bakery, employee: employee, user: employee_user, status: "active",
        invited_by: source_staff)
    end
    let!(:second_client) { demo_login!(bakery, :client, "Bakery Owner") }
    let!(:client_grant) { CompanyAssignment.create!(user: client_user, company: bakery, granted_by: source_staff) }
    let!(:owner_grant) { CompanyAssignment.create!(user: second_client, company: bakery, granted_by: super_admin) }
    let!(:staff_grant) { CompanyAssignment.create!(user: source_staff, company: bakery) }
    let!(:firm_ops_switch) { open_switch!(bakery, "payroll.filing_corrections_and_notices") }
    let!(:approval) { DemoEmailApproval.create!(company: bakery, email: "tester@example.org", source: "admin_added", created_by: source_staff) }
    let!(:access_setting) { DemoAccessSetting.create!(company: bakery, only_listed_addresses: true, updated_by: source_staff) }
    let(:device_token) { "kiosk-device-token-#{SecureRandom.hex(8)}" }
    let!(:kiosk) do
      TenantScope.with_company(bakery.id) do
        site = TimekeepingSite.create!(company: bakery, name: "Front counter", created_by_user: source_staff)
        phone_clock = open_switch!(bakery, Timekeeping::Kiosk::SWITCH_KEY)
        TimekeepingKioskDevice.create!(company: bakery, site: site, module_switch: phone_clock, name: "Counter tablet",
          status: "paired", device_token_digest: Timekeeping::KioskPinVerifier.digest_token(device_token),
          paired_at: 1.hour.ago, expires_at: 30.days.from_now, created_by_user: source_staff)
      end
    end
    # A time supervisor's assignment needs the phone clock on.
    let!(:supervisor) { demo_login!(bakery, :time_supervisor, "Bakery Supervisor") }
    let!(:supervisor_grant) { CompanyAssignment.create!(user: supervisor, company: bakery, granted_by: source_staff) }
    let!(:notification) do
      PortalNotificationEvent.create!(organization_id: source.id, company: bakery, event_type: "payroll_committed",
        category: "payroll_finalized", subject: bakery, dedupe_key: "spec-demo-transfer-#{SecureRandom.hex(4)}",
        recipient_status: "recipients", occurred_at: Time.current)
    end
    # Invoices refuse a demo company today; a row from before the guard could
    # still point at one.
    let!(:source_invoice) do
      recipient = create(:invoice_recipient, organization: source, company: nil)
      create(:invoice, :with_line_item, organization: source, company: nil, invoice_recipient: recipient).tap do |invoice|
        invoice.update_columns(company_id: bakery.id)
        recipient.update_columns(company_id: bakery.id)
      end
    end

    before do
      assigner.assign_company!(company: bakery, plan_key: "base", enforcement_mode: "advisory")
      assigner.assign_company!(company: bakery, plan_key: "portals_hr", enforcement_mode: "enforced")
    end

    it "previews what moves and what the destination keeps" do
      summary = preview(bakery)

      expect(summary.fetch(:blockers)).to be_empty
      expect(summary).to include(
        destination_mode: "existing_demo_organization",
        destination_enforcement_mode: "enforced",
        destination_primary_company: "kept",
        firm_defaults: "none",
        switches_kept_open: [ "payroll.filing_corrections_and_notices" ],
        portal_notification_events_to_move: 1,
        home_users_to_move: 4,
        staff_home_users_to_rehome: 1,
        company_entitlement_versions_to_move: 2,
        firm_default_versions_to_copy: 0
      )
      expect(summary.fetch(:destination_organization)).to include(id: destination.id, demo: true, status: "active")
      expect(summary.fetch(:destination_client_capacity)).to include(count: 0)
      expect(summary.fetch(:destination_module_keys)).to include("org.firm_ops", "org.tax_practice")
    end

    it "moves two demo companies in turn and keeps the destination's own setup" do
      entitlement = OrganizationEntitlement.current.find_by!(organization_id: destination.id)
      original_audit = AuditLog.record!(user: super_admin, organization_id: source.id, company_id: bakery.id,
        action: "payroll#reviewed", record_type: "companies", record_id: bakery.id)

      expect(transfer!(bakery)).to eq(destination)
      expect(preview(garage).fetch(:blockers)).to be_empty
      transfer!(garage)

      expect([ bakery, garage ].map { |company| company.reload.organization_id }).to all(eq(destination.id))
      expect(destination.reload.primary_company_id).to eq(destination_primary.id)
      expect(destination_book.reload.company_id).to be_nil
      expect(destination.finance_books.where(is_default: true).count).to eq(1)
      expect(FinanceBook.where(company_id: [ bakery.id, garage.id ])).to be_empty

      # The destination's plan is untouched; the company's history moved.
      expect(OrganizationEntitlement.current.find_by!(organization_id: destination.id)).to eq(entitlement)
      expect(OrganizationEntitlement.where(organization_id: destination.id).count).to eq(1)
      expect(CompanyEntitlement.where(company_id: bakery.id).pluck(:organization_id)).to eq([ destination.id, destination.id ])
      expect(PlatformEntitlements.for_company(bakery.reload)).to have_attributes(plan_key: "portals_hr", enforcement_mode: "enforced")
      expect(firm_ops_switch.reload.turned_off_at).to be_nil
      expect(PlatformEntitlements.for_company(bakery).permits_switch?("payroll.filing_corrections_and_notices")).to be(true)

      # Logins and their access.
      expect([ client_user, second_client, employee_user, supervisor ].map { |user| user.reload.organization_id })
        .to all(eq(destination.id))
      expect(source_staff.reload).to have_attributes(organization_id: source.id, company_id: source_primary.id)
      expect(CompanyAssignment.where(company_id: bakery.id).pluck(:user_id)).to contain_exactly(client_user.id, second_client.id, supervisor.id)
      expect(client_grant.reload.granted_by_id).to eq(super_admin.id)
      expect(owner_grant.reload.granted_by_id).to eq(super_admin.id)
      expect(supervisor_grant.reload.granted_by_id).to eq(super_admin.id)
      expect(CompanyAssignment.where(company_id: bakery.id).map(&:valid?)).to all(be(true))
      expect(CompanyAssignment.where(id: staff_grant.id)).to be_empty
      expect(destination_admin.reload.accessible_company_ids).to include(bakery.id, garage.id, destination_primary.id)
      expect(User.find(source_staff.id).accessible_company_ids).not_to include(bakery.id)
      expect(User.find(client_user.id).accessible_company_ids).to eq([ bakery.id ])
      expect(User.find(supervisor.id).supervisor_company_ids).to eq([ bakery.id ])

      # Demo access lists, employee app link and kiosk pairing.
      expect(approval.reload).to have_attributes(company_id: bakery.id, email: "tester@example.org", created_by_id: nil)
      expect(access_setting.reload).to have_attributes(only_listed_addresses: true, updated_by_id: nil)
      expect(account_link.reload).to have_attributes(company_id: bakery.id, user_id: employee_user.id, status: "active")
      expect(kiosk.reload).to have_attributes(company_id: bakery.id, status: "paired")
      expect(Timekeeping::Kiosk.resolve_company_for_device_token(device_token)).to eq([ kiosk.id, bakery.id ])

      # Notification history follows the company; source invoices stay behind unlinked.
      expect(notification.reload.organization_id).to eq(destination.id)
      expect(source_invoice.reload).to have_attributes(organization_id: source.id, company_id: nil)
      expect(InvoiceRecipient.where(organization_id: source.id, company_id: bakery.id)).to be_empty

      # Audit trail.
      expect(original_audit.reload.organization_id).to eq(destination.id)
      transferred_in = AuditLog.where(organization_id: destination.id, action: "organizations#company_transferred_in")
      transferred_out = AuditLog.where(organization_id: source.id, action: "organizations#company_transferred_out")
      expect(transferred_in.pluck(:record_id)).to contain_exactly(bakery.id, garage.id)
      expect(transferred_out.pluck(:record_id)).to contain_exactly(bakery.id, garage.id)
      expect(transferred_in.find_by!(record_id: bakery.id).metadata).to include(
        "destination_mode" => "existing_demo_organization", "destination_organization_id" => destination.id,
        "became_primary_company" => false, "moved_portal_notification_events" => 1, "invoice_count" => 0
      )
      expect(AuditLog.where(action: "audit_logs#rehomed", company_id: [ bakery.id, garage.id ]).count).to eq(2)
    end
  end

  it "makes the company the primary company only when the destination has none, and never links a book to it" do
    empty_destination = create(:organization, demo: true, name: "Empty Demo Firm", slug: "empty-demo-firm")
    book = empty_destination.finance_books.find_by!(is_default: true)
    expect(preview(bakery, into: empty_destination)).to include(destination_primary_company: "set_to_company")

    transfer!(bakery, into: empty_destination)

    expect(empty_destination.reload.primary_company_id).to eq(bakery.id)
    expect(book.reload.company_id).to be_nil
    transfer!(garage, into: empty_destination)
    expect(empty_destination.reload.primary_company_id).to eq(bakery.id)
  end

  describe "firm defaults" do
    def firm_default!(organization, options)
      version = OrganizationConfigDefault.where(organization_id: organization.id).maximum(:version).to_i + 1
      OrganizationConfigDefault.create!(organization: organization, effective_on: PayrollBusinessClock.today - 30, version: version,
        options: options, reason: "Synthetic firm default", allow_historical_effective_on: true)
    end

    def unpinned_profile!(company)
      base = ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: PayrollBusinessClock.today - 60)
      ClientOperatingProfile.create!(base.merge(version: 1, legacy_pinned: false))
    end

    before do
      firm_default!(source, "tips.default" => "paid_in_check")
      unpinned_profile!(bakery)
    end

    it "copies the source timeline into a destination with no firm defaults and no company reading them" do
      expect(preview(bakery)).to include(firm_defaults: "copy", firm_default_versions_to_copy: 1)

      transfer!(bakery)

      expect(OrganizationConfigDefault.where(organization_id: destination.id).pluck(:version, :options))
        .to eq([ [ 1, { "tips.default" => "paid_in_check" } ] ])
    end

    it "keeps the destination's own firm defaults without a version collision" do
      firm_default!(destination, "tips.default" => "already_paid_out")
      summary = preview(bakery)
      expect(summary).to include(firm_defaults: "destination", firm_default_versions_to_copy: 0)
      expect(summary.fetch(:warnings)).to include(a_string_matching(/destination organization's firm defaults/))

      transfer!(bakery)

      expect(OrganizationConfigDefault.where(organization_id: destination.id).pluck(:options))
        .to eq([ { "tips.default" => "already_paid_out" } ])
      expect(AuditLog.find_by!(organization_id: destination.id, action: "organizations#company_transferred_in").metadata)
        .to include("firm_defaults" => "destination", "copied_firm_default_versions" => 0)
    end

    it "copies nothing when another destination company already reads firm defaults" do
      unpinned_profile!(destination_primary)

      expect(preview(bakery)).to include(firm_defaults: "destination")
      transfer!(bakery)
      expect(OrganizationConfigDefault.where(organization_id: destination.id)).to be_empty
    end
  end

  describe "fail-closed refusals" do
    def expect_refused(company, pattern, into: destination)
      expect(preview(company, into: into).fetch(:blockers)).to include(a_string_matching(pattern))
      expect { transfer!(company, into: into) }.to raise_error(described_class::Conflict, pattern)
      expect(company.reload.organization_id).to eq(source.id)
    end

    it "refuses a live company" do
      live = create(:company, organization: source, name: "Live Client")
      expect_refused(live, /Only a demo company/)
    end

    it "refuses a practice copy" do
      live = create(:company, organization: source, name: "Live Client")
      practice = create(:company, organization: source, name: "Practice Copy", payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox", migration_rehearsal_status: "ready", migration_source_company: live,
        test_workspace_expires_at: 1.day.from_now)
      expect(practice.practice_copy?).to be(true)
      expect_refused(practice, /Only a demo company/)
    end

    it "refuses an existing live organization" do
      live_org = create(:organization, name: "Live Firm")
      expect_refused(bakery, /Destination must be an active demo organization/, into: live_org)
    end

    it "refuses an inactive demo organization" do
      destination.update!(status: "inactive")
      expect_refused(bakery, /Destination must be an active demo organization/)
    end

    it "refuses the company's own organization" do
      expect_refused(bakery, /Destination is the company's current organization/, into: source)
    end

    it "keeps the switch guard when the destination lacks the owning organization module" do
      bare = create(:organization, demo: true, name: "Bare Demo Firm", slug: "bare-demo-firm")
      open_switch!(bakery, "payroll.filing_corrections_and_notices")
      expect(preview(bakery, into: bare)).to include(switches_kept_open: [])
      expect_refused(bakery, /Turn off switches that need Firm Operations before transfer \(the destination organization doesn't include it\)/,
        into: bare)
    end

    it "keeps the Tax Practice and Website link guard" do
      allow_any_instance_of(described_class).to receive(:company_has_tax_or_website_links?).and_return(true)
      expect_refused(bakery, /linked from Tax Practice clients or a Website site/)
    end

    it "refuses to move invoices into an existing organization" do
      profile = create(:invoice_billing_profile, organization: source, name: "Bakery Billing", is_default: false)
      expect(preview(bakery, billing_profile: profile).fetch(:blockers)).to include(a_string_matching(/Invoices don't move/))
    end

    it "refuses home logins that are neither demo logins nor staff" do
      # Validations refuse this shape today; an older row could still hold it.
      create(:user, organization: source, company: source_primary, role: :accountant, name: "Bakery Tax Login")
        .update_columns(company_id: bakery.id, role: User.roles.fetch("tax_only"))
      expect_refused(bakery, /Reassign tax_only home logins/)
    end

    it "refuses an employee app link to a login that stays in the source" do
      employee = create(:employee, company: bakery, department: nil)
      EmployeeAccountLink.create!(company: bakery, employee: employee, user: source_staff, status: "active")
      expect_refused(bakery, /Employee app links belong to logins that stay/)
    end

    it "refuses while a demo sign-in revocation is pending" do
      EmployeeAppClerkRevocation.create!(organization: source, company: bakery, kind: "sessions", target: "user_spec_pending",
        source: EmployeeAppClerkRevocation::SOURCE_DEMO_STOP, requested_at: Time.current)
      expect_refused(bakery, /pending employee app sign-in revocations/)
    end

    it "refuses an invoice held in another organization" do
      other = create(:organization, name: "Other Firm")
      other_company = create(:company, organization: other, name: "Other Client")
      invoice = create(:invoice, :with_line_item, organization: other, company: other_company)
      Invoice.where(id: invoice.id).update_all(company_id: bakery.id)
      expect_refused(bakery, /Company has an invoice in another organization/)
    end

    it "refuses new-organization options and a stale source" do
      expect { transfer!(bakery, name: "Renamed") }.to raise_error(described_class::Conflict, /apply only to a new organization/)
      expect { transfer!(bakery, enforcement_mode: "advisory") }.to raise_error(described_class::Conflict, /apply only to a new organization/)
      expect { transfer!(bakery, expected_source: destination) }.to raise_error(described_class::Conflict, /Source organization changed/)
      expect(bakery.reload.organization_id).to eq(source.id)
    end

    it "re-checks the destination under the lock" do
      transfer = transfer_for(bakery)
      Organization.where(id: destination.id).update_all(status: "inactive")
      expect do
        TenantScope.as_system(reason: "Spec") { transfer.transfer!(expected_source_organization_id: source.id, actor: super_admin) }
      end.to raise_error(described_class::Conflict, /active demo organization/)
    end
  end

  describe "employee app links and time-only grants across the move" do
    let!(:worker_login) { demo_login!(bakery, :portal_employee, "Bakery Linked Worker") }

    def link!(company, status:, user: nil, claim_user: nil)
      attributes = { company: company, employee: create(:employee, company: company, department: nil), user: user,
                     claim_user: claim_user, status: status }
      attributes[:former_access_until] = 30.days.from_now if status == "former"
      EmployeeAccountLink.create!(attributes)
    end

    def grant!(company, user, status: "active")
      revoked = status == "revoked" ? { revoked_at: Time.current, revoked_by_user: super_admin, revocation_reason: "Done" } : {}
      TenantScope.with_company(company.id) do
        TimekeepingTimeOnlyGrant.create!(company: company, user: user, status: status, grant_reason: "Costing",
          granted_by_user: super_admin, granted_at: Time.current, **revoked)
      end
    end

    def expect_refused(company, pattern)
      expect(preview(company).fetch(:blockers)).to include(a_string_matching(pattern))
      expect { transfer!(company) }.to raise_error(described_class::Conflict, pattern)
      expect(company.reload.organization_id).to eq(source.id)
    end

    %w[invited active former].each do |status|
      it "refuses a #{status} link on the company for a login that stays (#{status == 'invited' ? 'claim_user_id' : 'user_id'})" do
        if status == "invited"
          link!(bakery, status: status, claim_user: source_staff)
        else
          link!(bakery, status: status, user: source_staff)
        end
        expect_refused(bakery, /Employee app links belong to logins that stay/)
      end

      it "refuses a moving login's #{status} link to another source company" do
        if status == "invited"
          link!(garage, status: status, claim_user: worker_login)
        else
          link!(garage, status: status, user: worker_login)
        end
        expect_refused(bakery, /Moving logins have employee app links to other companies/)
      end
    end

    it "refuses a pending invitation on another source company routed by user_id to a moving login" do
      link!(garage, status: "invited", user: worker_login)
      expect_refused(bakery, /Moving logins have employee app links to other companies/)
    end

    it "ignores revoked links either way and moves the company's own links with their logins" do
      revoked_staying = link!(bakery, status: "active", user: source_staff)
      revoked_staying.update_columns(status: "revoked")
      revoked_elsewhere = link!(garage, status: "active", user: worker_login)
      revoked_elsewhere.update_columns(status: "revoked")
      own_active = link!(bakery, status: "active", user: worker_login)
      own_pending = link!(bakery, status: "invited", claim_user: worker_login)
      expect(preview(bakery).fetch(:blockers)).to be_empty

      transfer!(bakery)

      expect(worker_login.reload.organization_id).to eq(destination.id)
      expect(own_active.reload).to have_attributes(user_id: worker_login.id, status: "active")
      expect(own_pending.reload).to have_attributes(claim_user_id: worker_login.id, status: "invited")
      expect(revoked_staying.reload).to have_attributes(user_id: source_staff.id, status: "revoked")
      expect(revoked_elsewhere.reload).to have_attributes(company_id: garage.id, status: "revoked")
    end

    it "refuses an active time-only grant on the company for a login that stays" do
      grant!(bakery, source_staff)
      expect_refused(bakery, /Time-only grants for the company belong to logins that stay/)
    end

    it "refuses a moving login's active time-only grant for another source company" do
      grant!(garage, worker_login)
      expect_refused(bakery, /Moving logins have time-only grants for other companies/)
    end

    it "moves a moving login's own grant and ignores revoked grants" do
      own = grant!(bakery, worker_login)
      grant!(bakery, source_staff, status: "revoked")
      grant!(garage, worker_login, status: "revoked")
      expect(preview(bakery).fetch(:blockers)).to be_empty

      transfer!(bakery)

      expect(own.reload).to have_attributes(company_id: bakery.id, user_id: worker_login.id, status: "active")
      expect(worker_login.reload.organization_id).to eq(bakery.reload.organization_id)
    end
  end

  it "moves today's activity rollups for moving logins and keeps earlier days and staff with the source" do
    UserDailyActivity.record_hit!(user: client_user, area: "client_portal")
    UserDailyActivity.record_hit!(user: client_user, area: "client_portal", occurred_at: 2.days.ago)
    UserDailyActivity.record_hit!(user: source_staff, area: "payroll")

    transfer!(bakery)
    UserDailyActivity.record_hit!(user: client_user.reload, area: "client_portal")

    today = PayrollBusinessClock.today
    rows = UserDailyActivity.where(user_id: client_user.id).order(:activity_date)
    expect(rows.map { |row| [ row.activity_date, row.organization_id, row.hit_count ] })
      .to eq([ [ today - 2, source.id, 1 ], [ today, destination.id, 2 ] ])
    expect(UserDailyActivity.find_by!(user_id: source_staff.id).organization_id).to eq(source.id)
    expect(AuditLog.find_by!(organization_id: destination.id, action: "organizations#company_transferred_in").metadata)
      .to include("moved_daily_activity_rows" => 1)
  end

  it "reports whether the move can be reversed with this tool" do
    expect(preview(bakery)).to include(reverse_transfer_possible: true)

    empty_destination = create(:organization, demo: true, name: "Primaryless Demo Firm", slug: "primaryless-demo-firm")
    summary = preview(bakery, into: empty_destination)
    expect(summary).to include(reverse_transfer_possible: false)
    expect(summary.fetch(:warnings)).to include(a_string_matching(/can't be reversed/))

    live_source_company = create_live_demo_company(organization: create(:organization, name: "Live Host Firm"),
      name: "Hosted Demo", fixture_key: "hosted-demo")
    expect(preview(live_source_company)).to include(reverse_transfer_possible: false)
  end

  it "maps every blocker and warning it can raise to a stable issue code" do
    messages = [
      "Only a demo company (not a practice copy) can move into an existing organization",
      "Employee app links belong to logins that stay in the source organization",
      "Moving logins have employee app links to other companies in the source organization",
      "Time-only grants for the company belong to logins that stay in the source organization",
      "Moving logins have time-only grants for other companies in the source organization",
      "Turn off switches that need Firm Operations before transfer (the destination organization doesn't include it): X",
      "This transfer can't be reversed with this tool; confirm a recovery plan first"
    ]
    expect(described_class.issue_codes(messages.join("; "))).not_to include("unclassified")
    expect(described_class.issue_codes("Something new")).to eq([ "unclassified" ])
  end

  describe "lock order" do
    def lock_order_for
      ids = []
      allow(OrganizationLock).to receive(:acquire!).and_wrap_original do |original, organization, **options|
        ids << (organization.respond_to?(:id) ? organization.id : organization)
        original.call(organization, **options)
      end
      yield
      ids
    end

    it "locks both organizations in ascending id order whichever way the company moves" do
      expect(source.id).to be < destination.id
      expect(lock_order_for { transfer!(bakery) }).to eq([ source.id, destination.id ])

      back = lock_order_for { transfer!(bakery, into: source, expected_source: destination) }
      expect(back).to eq([ source.id, destination.id ])
      expect(bakery.reload.organization_id).to eq(source.id)
    end
  end

  it "leaves the new-organization path unchanged when no destination is given" do
    TenantScope.as_system(reason: "Spec") do
      moved = described_class.new(company: create(:company, organization: source, name: "Live Mover"))
        .transfer!(name: "Live Mover LLC", slug: "live-mover", expected_source_organization_id: source.id, actor: super_admin)
      expect(moved).to have_attributes(demo: false, client_limit: 1)
      expect(AuditLog.find_by!(organization_id: moved.id, action: "organizations#company_transferred_in").metadata)
        .not_to have_key("destination_mode")
    end
  end
end

# Transfers on separate connections. A gated thread pauses right after its
# first organization lock; the test then waits until the other backend is
# blocked on a lock in PostgreSQL before releasing it, so the contention is
# real on every run.
RSpec.describe OrganizationCompanyTransfer, "concurrent transfers between existing demo organizations", :postgres_concurrency do
  self.use_transactional_tests = false

  let(:pool) { ActiveRecord::Base.connection_pool }

  before do
    token = SecureRandom.hex(4)
    TenantScope.as_system(reason: "Create demo transfer concurrency fixtures") do
      @first_org = create(:organization, demo: true, name: "Demo Lock Firm A #{token}", slug: "demo-lock-a-#{token}")
      @second_org = create(:organization, demo: true, name: "Demo Lock Firm B #{token}", slug: "demo-lock-b-#{token}")
      @companies = [ @first_org, @second_org ].each_with_index.flat_map do |org, index|
        primary = create_live_demo_company(organization: org, name: "Demo Lock HQ #{index} #{token}", fixture_key: "lock-hq-#{index}-#{token}")
        org.update!(primary_company: primary)
        mover = create_live_demo_company(organization: org, name: "Demo Lock Mover #{index} #{token}",
          fixture_key: "lock-mover-#{index}-#{token}")
        [ primary, mover ]
      end
      @actor = create(:user, organization: @first_org, company: @companies.first, role: :super_admin, name: "Lock Admin",
        email: "lock-admin-#{token}@example.test")
    end
    @workers = []
    @gates = []

    allow(OrganizationLock).to receive(:acquire!).and_wrap_original do |original, organization, **options|
      result = original.call(organization, **options)
      gate = Thread.current[:organization_lock_gate]
      if gate && !gate[:paused]
        gate[:paused] = true
        gate[:held] << true
        gate[:release].pop
      end
      result
    end
  end

  after do
    @gates.each { |gate| gate[:release] << true }
    @workers.each { |thread| thread.join(10) }
    @workers.each do |thread|
      next unless thread.alive?

      thread.kill
      thread.join(5)
    end
    TenantScope.as_system(reason: "Remove demo transfer concurrency fixtures") do
      org_ids = [ @first_org, @second_org ].compact.map(&:id)
      company_ids = Array(@companies).map(&:id)
      ActiveRecord::Base.transaction do
        with_audit_log_owner_escape_hatch { AuditLog.where(organization_id: org_ids).delete_all }
        with_audit_log_owner_escape_hatch { AuditLog.where(company_id: company_ids).delete_all }
        User.where(id: @actor&.id).delete_all
        Organization.where(id: org_ids).update_all(primary_company_id: nil)
        FinanceBook.where(organization_id: org_ids).delete_all
        Company.where(id: company_ids).delete_all
        Organization.where(id: org_ids).delete_all
      end
    end
  end

  def new_gate
    { held: Queue.new, release: Queue.new, paused: false }.tap { |gate| @gates << gate }
  end

  # Starts a transfer on its own connection and returns [thread, backend pid].
  def start_transfer(company, from:, to:, gate: nil, commit: false)
    pids = Queue.new
    thread = Thread.new do
      Thread.current[:organization_lock_gate] = gate
      pool.with_connection do |connection|
        pids << connection.select_value("SELECT pg_backend_pid()").to_i
        TenantScope.as_system(reason: "Spec: concurrent demo transfer") do
          ActiveRecord::Base.transaction do
            described_class.new(company: Company.find(company.id), destination_organization: Organization.find(to.id))
              .transfer!(expected_source_organization_id: from.id, actor: User.find(@actor.id))
            raise ActiveRecord::Rollback unless commit
          end
        end
        :ok
      rescue StandardError => e
        e
      end
    end
    @workers << thread
    [ thread, Timeout.timeout(10) { pids.pop } ]
  end

  def wait_for_lock_wait(pid)
    Timeout.timeout(10) do
      until pool.with_connection { |connection| connection.select_value("SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(pid)}") } == "Lock"
        Thread.pass
      end
    end
  end

  it "queues opposite-direction transfers instead of deadlocking" do
    gate = new_gate
    forward, = start_transfer(@companies[1], from: @first_org, to: @second_org, gate: gate)
    begin
      Timeout.timeout(10) { gate[:held].pop }
      backward, backward_pid = start_transfer(@companies[3], from: @second_org, to: @first_org)

      wait_for_lock_wait(backward_pid)
    ensure
      gate[:release] << true
    end
    results = [ forward, backward ].map { |thread| Timeout.timeout(20) { thread.value } }

    expect(results).to eq([ :ok, :ok ])
    expect(Company.where(id: [ @companies[1].id, @companies[3].id ]).pluck(:organization_id))
      .to contain_exactly(@first_org.id, @second_org.id)
  end

  it "refuses a transfer that waited on the locks while another moved the same company" do
    mover = @companies[1]
    gate = new_gate
    first, = start_transfer(mover, from: @first_org, to: @second_org, gate: gate, commit: true)
    begin
      Timeout.timeout(10) { gate[:held].pop }
      second, second_pid = start_transfer(mover, from: @first_org, to: @second_org)

      wait_for_lock_wait(second_pid)
    ensure
      gate[:release] << true
    end

    expect(Timeout.timeout(20) { first.value }).to eq(:ok)
    stale = Timeout.timeout(20) { second.value }
    expect(stale).to be_a(described_class::Conflict)
    expect(stale.message).to eq("Company moved; preview again")
    expect(mover.reload.organization_id).to eq(@second_org.id)
    expect(AuditLog.where(action: "organizations#company_transferred_in", record_id: mover.id).count).to eq(1)
  end
end
