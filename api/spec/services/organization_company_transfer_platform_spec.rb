# frozen_string_literal: true

require "rails_helper"

# p1.12: a company transfer carries the platform layers with it. The new
# organization gets its own entitlement row, the company's entitlement history
# moves, an unpinned company keeps resolving the source's firm defaults on
# every date, checklist rows keep no user from another organization, and a
# switch that relies on the source's Firm Operations must be turned off first.
RSpec.describe OrganizationCompanyTransfer do
  let!(:source) { create(:organization, name: "Source Firm") }
  let!(:primary_company) { create(:company, organization: source, name: "Source HQ") }
  let!(:company) { create(:company, organization: source, name: "Moving Client") }
  let!(:super_admin) { create(:user, organization: source, company: primary_company, role: :super_admin, name: "Platform Admin") }
  let!(:staff) { create(:user, organization: source, company: primary_company, role: :org_admin, name: "Source Staffer") }
  let!(:client_user) { create(:user, organization: source, company: company, role: :client, name: "Moving Client User") }
  let(:today) { PayrollBusinessClock.today }
  let(:assigner) { PlatformEntitlements::InitialAssigner.new(actor: super_admin, reason: "Synthetic plan setup") }

  before do
    source.update!(primary_company: primary_company)
    CompanyAssignment.create!(user: client_user, company: company)
    CompanyAssignment.create!(user: staff, company: company)
  end

  # The audit rehome function runs only in system mode, as the admin
  # controller does.
  def transfer!(billing_profile: nil, **options)
    TenantScope.as_system(reason: "Spec: company transfer") do
      described_class.new(company: company.reload, billing_profile: billing_profile).transfer!(
        name: "Moved Client LLC", slug: "moved-client", expected_source_organization_id: source.id, actor: super_admin,
        issuer_legal_name: ("Moved Client LLC" if billing_profile), **options
      )
    end
  end

  def preview(billing_profile: nil)
    described_class.new(company: company.reload, billing_profile: billing_profile).preview
  end

  def open_switch!(key)
    CompanyModuleSwitch.create!(company: company, key: key, turned_on_at: Time.current, turned_on_by: staff)
  end

  # payroll.register_import is mapped in the catalog before its registry
  # ships, so the table can't hold it yet; serve it from the open-switch query.
  def stub_open_switch_keys(keys)
    relation = double("open_switches")
    allow(relation).to receive(:where).with(company_id: company.id).and_return(relation)
    allow(relation).to receive_messages(order: relation, pluck: keys)
    allow(CompanyModuleSwitch).to receive(:open).and_return(relation)
  end

  describe "open Firm Operations switch guard" do
    let(:firm_ops_blocker) { /Turn off switches that need Firm Operations before transfer \(the new organization starts without it\)/ }

    it "refuses a company with an open switch Firm Operations owns until it is turned off" do
      switch = open_switch!("payroll.filing_corrections_and_notices")

      expect(preview.fetch(:blockers)).to include(a_string_matching(firm_ops_blocker))
      expect(preview.fetch(:blockers).join).to include("Corrected filings, notices & commit receipts")
      expect { transfer! }.to raise_error(described_class::Conflict, firm_ops_blocker)
      expect(company.reload.organization_id).to eq(source.id)

      switch.update!(turned_off_at: Time.current, turned_off_by: staff, off_reason: "Before transfer")
      expect(preview.fetch(:blockers)).to be_empty
      expect(transfer!.primary_company_id).to eq(company.id)
    end

    it "refuses Register Import entitled only through Firm Operations, and allows it once the company holds the add-on" do
      assigner.assign_organization!(organization: source, enforcement_mode: "enforced", enabled_module_keys: %w[org.firm_ops])
      stub_open_switch_keys(%w[payroll.register_import])

      expect(preview.fetch(:blockers)).to include(a_string_matching(/starts without it\): Register import across tax years\z/))
      expect { transfer! }.to raise_error(described_class::Conflict, firm_ops_blocker)

      assigner.assign_company!(company: company, plan_key: "base", addon_module_keys: %w[company.register_import],
        enforcement_mode: "enforced")
      expect(preview.fetch(:blockers)).to be_empty
      expect { transfer! }.to change(Organization, :count).by(1)
    end

    it "allows Register Import on an advisory company that holds the add-on" do
      assigner.assign_company!(company: company, plan_key: "base", addon_module_keys: %w[company.register_import],
        enforcement_mode: "advisory")
      stub_open_switch_keys(%w[payroll.register_import])

      expect(preview.fetch(:blockers)).to be_empty
      expect { transfer! }.to change(Organization, :count).by(1)
    end

    it "ignores switches owned by company modules" do
      open_switch!("payroll.remittance_estimates")

      expect(preview.fetch(:blockers)).to be_empty
    end
  end

  describe "destination entitlements" do
    let!(:profile) { create(:invoice_billing_profile, organization: source, name: "Moving Client", is_default: false) }

    before do
      create(:invoice_billing_profile, organization: source, name: "Source Firm", is_default: true)
      assigner.assign_organization!(organization: source, enforcement_mode: "enforced", enabled_module_keys: %w[org.firm_ops],
        limits: { "client_limit" => 5 })
    end

    it "starts the new organization advisory with one client and no modules when a billing profile moves" do
      expect(preview(billing_profile: profile)).to include(destination_enforcement_mode: "advisory")

      destination = transfer!(billing_profile: profile)

      record = OrganizationEntitlement.current.find_by!(organization_id: destination.id)
      expect(record).to have_attributes(enforcement_mode: "advisory", enabled_module_keys: [], version: 1,
        reason: described_class::ENTITLEMENT_REASON, changed_by_id: super_admin.id)
      expect(record.limits).to include("client_limit" => 1)
      expect(destination.reload.client_limit).to eq(1)
      expect(AuditLog.where(organization_id: destination.id, action: "organization_entitlements#assigned").count).to eq(1)
      expect(PlatformEntitlements.for_organization(source).enforcement_mode).to eq("enforced")
    end

    it "refuses an explicit enforced mode while invoices move" do
      expect { transfer!(billing_profile: profile, enforcement_mode: "enforced") }
        .to raise_error(described_class::Conflict, /starts advisory while invoices move/)
      expect(Organization.find_by(slug: "moved-client")).to be_nil
    end

    it "inherits the source mode when nothing billable moves, or takes an explicit mode" do
      expect(preview).to include(destination_enforcement_mode: "enforced")
      destination = transfer!

      expect(PlatformEntitlements.for_organization(destination)).to have_attributes(enforcement_mode: "enforced", module_keys: [])
      expect(OrganizationEntitlement.current.find_by!(organization_id: destination.id).limits).to include("client_limit" => 1)
    end

    it "takes an explicit advisory mode when nothing billable moves" do
      destination = transfer!(enforcement_mode: "advisory")

      expect(PlatformEntitlements.for_organization(destination).enforcement_mode).to eq("advisory")
    end

    it "takes an explicit enforced mode from an advisory source when nothing billable moves" do
      assigner.assign_organization!(organization: source, enforcement_mode: "advisory", enabled_module_keys: [])

      destination = transfer!(enforcement_mode: "enforced")

      expect(PlatformEntitlements.for_organization(destination).enforcement_mode).to eq("enforced")
      expect(PlatformEntitlements.for_organization(source).enforcement_mode).to eq("advisory")
    end

    it "refuses an unknown mode" do
      expect { transfer!(enforcement_mode: "strict") }.to raise_error(described_class::Conflict, /advisory or enforced/)
    end

    it "keeps client capacity counts accurate on both organizations" do
      expect(PlatformEntitlements::Capacity.active_live_payroll_client_count(source)).to eq(2)

      destination = transfer!

      expect(PlatformEntitlements::Capacity.active_live_payroll_client_count(source.reload)).to eq(1)
      expect(PlatformEntitlements::Capacity.active_live_payroll_client_count(destination)).to eq(1)
      expect(source.client_limit).to eq(5)
    end
  end

  it "re-parents the company's current and superseded entitlement versions" do
    assigner.assign_company!(company: company, plan_key: "base", enforcement_mode: "advisory")
    assigner.assign_company!(company: company, plan_key: "portals_hr", enforcement_mode: "enforced")
    expect(CompanyEntitlement.where(company_id: company.id).count).to eq(2)
    expect(preview).to include(company_entitlement_versions_to_move: 2)

    destination = transfer!

    rows = CompanyEntitlement.where(company_id: company.id).order(:version)
    expect(rows.pluck(:organization_id)).to eq([ destination.id, destination.id ])
    expect(rows.first.superseded_at).to be_present
    expect(rows.map(&:valid?)).to all(be(true))
    expect(PlatformEntitlements.for_company(company.reload)).to have_attributes(plan_key: "portals_hr", enforcement_mode: "enforced")
    expect(CompanyEntitlement.where(organization_id: source.id, company_id: company.id)).to be_empty
  end

  describe "firm-default timeline" do
    let(:keys) do
      %w[tips.default overtime.mode workweek.alignment employee_portal.former_access_years client_portal.sensitive_documents_visible]
    end
    let(:dates) { [ today - 180, today - 120, today - 61, today - 30, today, today + 29, today + 45 ] }

    def firm_default!(options, effective_on:, ends_on: nil, changed_by: nil)
      version = OrganizationConfigDefault.where(organization_id: source.id).maximum(:version).to_i + 1
      OrganizationConfigDefault.create!(organization: source, effective_on: effective_on, ends_on: ends_on, version: version,
        options: options, reason: "Synthetic firm default v#{version}", changed_by: changed_by, allow_historical_effective_on: true)
    end

    def profile!(effective_on:, version:, ends_on: nil, legacy_pinned: true, options: {})
      base = ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: effective_on)
      ClientOperatingProfile.create!(base.merge(version: version, ends_on: ends_on, legacy_pinned: legacy_pinned,
        options: base.fetch(:options).deep_merge(options)))
    end

    def build_timeline!
      firm_default!({ "tips.default" => "already_paid_out" }, effective_on: today - 400, ends_on: today - 300)
        .update!(superseded_at: Time.current)
      firm_default!({ "tips.default" => "paid_in_check", "employee_portal.former_access_years" => 5 },
        effective_on: today - 150, ends_on: today - 61, changed_by: staff)
      firm_default!({ "tips.default" => "already_paid_out", "overtime.mode" => "source_reports",
        "workweek.alignment" => "warn_if_offset" }, effective_on: today - 60, ends_on: today + 29, changed_by: client_user)
      firm_default!({ "client_portal.sensitive_documents_visible" => true, "employee_portal.former_access_years" => 7 },
        effective_on: today + 30)
    end

    def resolution
      reloaded = Company.find(company.id)
      dates.index_with do |date|
        features = CompanyFeatures.for(reloaded, on: date)
        settings = PayrollIntake::EffectiveSettings.for(company: reloaded, source_type: "spike_email", on: date)
        {
          features: [ features.tips_default, features.overtime_mode, features.workweek_alignment, features.former_access_years,
                      features.sensitive_documents_visible? ],
          layers: keys.map { |key| features.config_resolver.resolve(key).then { |r| [ r.value, r.provenance ] } },
          settings: settings.to_evidence, provenance: settings.provenance
        }
      end
    end

    before { company.update!(payroll_intake_source_types: %w[spike_email]) }

    it "copies the current timeline, past ranges included, so every date resolves the same after the move" do
      profile!(effective_on: today - 200, ends_on: today - 131, version: 1)
      profile!(effective_on: today - 130, version: 2, legacy_pinned: false,
        options: { "tips" => { "default" => "paid_in_check" }, "employee_portal" => { "former_access_years" => 3 } })
      build_timeline!
      before = resolution
      expect(before.values.flat_map { |row| row[:layers].map(&:last) }).to include(:firm)
      expect(preview).to include(firm_default_versions_to_copy: 3)

      destination = transfer!

      copied = OrganizationConfigDefault.where(organization_id: destination.id).order(:version)
      source_rows = OrganizationConfigDefault.current.where(organization_id: source.id).order(:version)
      expect(copied.map { |row| row.attributes.slice("effective_on", "ends_on", "version", "options", "superseded_at") })
        .to eq(source_rows.map { |row| row.attributes.slice("effective_on", "ends_on", "version", "options", "superseded_at") })
      # The source's own reasons stay private to the source firm.
      expect(copied.pluck(:reason)).to eq(source_rows.map do |row|
        "Copied from the previous organization's firm defaults on company transfer (v#{row.version})"
      end)
      expect(copied.pluck(:reason).join).not_to include("Synthetic firm default")
      expect(copied.first.effective_on).to be < today
      # Only a user who moved with the company stays as the author.
      expect(copied.pluck(:changed_by_id)).to eq([ nil, client_user.id, nil ])
      expect(OrganizationConfigDefault.where(organization_id: source.id).count).to eq(4)
      expect(resolution).to eq(before)
      transferred_in = AuditLog.find_by!(organization_id: destination.id, action: "organizations#company_transferred_in")
      expect(transferred_in.metadata).to include("copied_firm_default_versions" => 3)
    end

    it "copies nothing for a company whose versions are all legacy-pinned" do
      profile!(effective_on: today - 130, version: 1)
      build_timeline!
      before = resolution
      expect(preview).to include(firm_default_versions_to_copy: 0)

      destination = transfer!

      expect(OrganizationConfigDefault.where(organization_id: destination.id)).to be_empty
      expect(resolution).to eq(before)
    end
  end

  describe "checklist cleanup" do
    def template(key, **overrides)
      { "item_key" => key, "label" => key.humanize, "category" => "tax_remittance", "default_enabled" => true,
        "auto_check_signal" => "none", "proof_required" => false }.merge(overrides.stringify_keys)
    end

    let!(:firm_defaults) do
      OrganizationFulfillmentStepDefault.create!(organization: source, custom_item_templates: [ template("federal_deposit") ])
    end
    let!(:firm_override) do
      CompanyChecklistItemOverride.create!(company: company, organization: source, item_key: "federal_deposit",
        source: "firm_override", enabled: false, default_assignee: staff, updated_by: staff)
    end
    let!(:removed_template_override) do
      CompanyChecklistItemOverride.create!(company: company, organization: source, item_key: "retired_template",
        source: "firm_override", enabled: false)
    end
    let!(:staff_custom) do
      CompanyChecklistItemOverride.create!(company: company, organization: source, item_key: "company_child_support",
        source: "company_custom", label: "Child support remittance", category: "garnishment_remittance",
        default_assignee: staff, updated_by: staff)
    end
    let!(:client_custom) do
      CompanyChecklistItemOverride.create!(company: company, organization: source, item_key: "company_union_dues",
        source: "company_custom", label: "Union dues", category: "garnishment_remittance")
        .tap { |row| row.update_columns(default_assignee_id: client_user.id, updated_by_id: client_user.id) }
    end
    let!(:other_company_override) do
      CompanyChecklistItemOverride.create!(company: primary_company, organization: source, item_key: "federal_deposit",
        source: "firm_override", enabled: false, default_assignee: staff)
    end
    let(:pay_period) { create(:pay_period, company: company) }
    let!(:completed_item) do
      PayPeriodCustomChecklistItem.create!(company: company, pay_period: pay_period, item_key: "federal_deposit",
        label: "Federal deposit", category: "tax_remittance", status: "completed", completed_at: Time.current,
        completed_by: staff, completed_by_name: "Source Staffer (snapshot)")
    end
    let!(:pending_item) do
      PayPeriodCustomChecklistItem.create!(company: company, pay_period: pay_period, item_key: "company_union_dues",
        label: "Union dues", category: "garnishment_remittance", assignee: staff)
    end
    let!(:client_item) do
      PayPeriodCustomChecklistItem.create!(company: company, pay_period: pay_period, item_key: "company_other",
        label: "Other", category: "garnishment_remittance", status: "completed", completed_at: Time.current,
        completed_by_name: "Moving Client User").tap { |row| row.update_columns(assignee_id: client_user.id, completed_by_id: client_user.id) }
    end

    it "drops source-firm overrides, keeps company items, and leaves no user from another organization" do
      expect(preview).to include(checklist_overrides_to_remove: 2)

      destination = transfer!

      expect(CompanyChecklistItemOverride.where(id: [ firm_override.id, removed_template_override.id ])).to be_empty
      expect(other_company_override.reload).to have_attributes(organization_id: source.id, default_assignee_id: staff.id)
      expect(staff_custom.reload).to have_attributes(organization_id: destination.id, default_assignee_id: nil, updated_by_id: nil)
      expect(client_custom.reload).to have_attributes(organization_id: destination.id, default_assignee_id: client_user.id,
        updated_by_id: client_user.id)
      expect(completed_item.reload).to have_attributes(completed_by_id: nil, completed_by_name: "Source Staffer (snapshot)",
        status: "completed")
      expect(pending_item.reload.assignee_id).to be_nil
      expect(client_item.reload).to have_attributes(assignee_id: client_user.id, completed_by_id: client_user.id)

      destination_users = User.where(organization_id: destination.id).pluck(:id)
      override_users = CompanyChecklistItemOverride.where(company_id: company.id).pluck(:default_assignee_id, :updated_by_id)
      item_users = PayPeriodCustomChecklistItem.where(company_id: company.id).pluck(:assignee_id, :completed_by_id)
      expect((override_users + item_users).flatten.compact - destination_users).to be_empty

      effective = CloseoutChecklists::EffectiveChecklist.for(company.reload)
      expect(effective.pluck("item_key")).to eq(%w[company_child_support company_union_dues])
      expect(firm_defaults.reload.organization_id).to eq(source.id)
      expect(AuditLog.find_by!(organization_id: source.id, action: "organizations#company_transferred_out").metadata)
        .to include("removed_checklist_overrides" => 2)
    end
  end

  describe "fulfillment step cleanup" do
    let(:pay_period) { create(:pay_period, company: company) }
    let!(:staff_default) do
      CompanyFulfillmentStepDefault.create!(company: company, step_key: "drop_tax_checks", enabled: true,
        due_offset_days_from_payday: 1, proof_required: true, default_assignee: staff, updated_by: staff)
    end
    let!(:client_default) do
      CompanyFulfillmentStepDefault.create!(company: company, step_key: "prep_tax_checks", enabled: true,
        due_offset_days_from_payday: 0, proof_required: false)
        .tap { |row| row.update_columns(default_assignee_id: client_user.id, updated_by_id: client_user.id) }
    end
    let!(:done_step) do
      PayPeriodFulfillmentStep.create!(company: company, pay_period: pay_period, step_key: "prep_tax_checks", position: 1,
        status: "done", assigned_to: staff, completed_by: staff, completed_at: Time.current)
    end
    let!(:client_step) do
      PayPeriodFulfillmentStep.create!(company: company, pay_period: pay_period, step_key: "drop_tax_checks", position: 2)
        .tap { |row| row.update_columns(assigned_to_id: client_user.id, completed_by_id: client_user.id) }
    end
    let!(:event) do
      PayPeriodFulfillmentStepEvent.create!(company: company, pay_period_fulfillment_step: done_step, actor: staff,
        event_type: "completed", from_status: "in_progress", to_status: "done", occurred_at: Time.current)
    end

    it "clears source-firm users from step defaults and run steps and keeps step history as written" do
      destination = transfer!

      expect(staff_default.reload).to have_attributes(default_assignee_id: nil, updated_by_id: nil)
      expect(client_default.reload).to have_attributes(default_assignee_id: client_user.id, updated_by_id: client_user.id)
      expect(done_step.reload).to have_attributes(assigned_to_id: nil, completed_by_id: nil, status: "done", lock_version: 2)
      expect(client_step.reload).to have_attributes(assigned_to_id: client_user.id, completed_by_id: client_user.id, lock_version: 0)
      expect(event.reload.actor_id).to eq(staff.id)

      destination_users = User.where(organization_id: destination.id).pluck(:id)
      default_users = CompanyFulfillmentStepDefault.where(company_id: company.id).pluck(:default_assignee_id, :updated_by_id)
      step_users = PayPeriodFulfillmentStep.where(company_id: company.id).pluck(:assigned_to_id, :completed_by_id)
      expect((default_users + step_users).flatten.compact - destination_users).to be_empty
    end

    it "never shows the name of a user from another organization" do
      transfer!
      moved = company.reload
      staff_default.update_columns(default_assignee_id: staff.id)
      # Reload first: the transfer moved lock_version, which update_columns matches on.
      done_step.reload.update_columns(assigned_to_id: staff.id)

      status = FulfillmentSteps::DefaultsService.status_for(moved)
      drop = status.fetch(:steps).find { |step| step["step_key"] == "drop_tax_checks" }
      expect(drop.fetch("default_assignee")).to eq("id" => staff.id, "name" => nil, "eligible" => false)
      expect(status.to_json).not_to include("Source Staffer")

      step = PayPeriodFulfillmentStep.find(done_step.id)
      expect(step.assigned_to_id).to eq(staff.id), step.attributes.inspect
      presented = FulfillmentSteps::Initializer.present(step, company: moved)
      expect(presented.fetch(:assigned_to)).to eq(id: staff.id, name: nil)
    end
  end

  it "clears checklist users and leaves empty references untouched when no home users move" do
    CompanyAssignment.where(user: client_user).delete_all
    client_user.update_columns(company_id: primary_company.id)
    custom = CompanyChecklistItemOverride.create!(company: company, organization: source, item_key: "company_child_support",
      source: "company_custom", label: "Child support remittance", category: "garnishment_remittance", default_assignee: staff)
    pay_period = create(:pay_period, company: company)
    untouched = PayPeriodCustomChecklistItem.create!(company: company, pay_period: pay_period, item_key: "company_union_dues",
      label: "Union dues", category: "garnishment_remittance")
    assigned = PayPeriodCustomChecklistItem.create!(company: company, pay_period: pay_period, item_key: "company_other",
      label: "Other", category: "garnishment_remittance", assignee: staff)
    ctid = -> { PayPeriodCustomChecklistItem.where(id: untouched.id).pick(Arel.sql("ctid::text")) }
    before_ctid = ctid.call

    destination = transfer!

    expect(User.where(organization_id: destination.id)).to be_empty
    expect(custom.reload).to have_attributes(organization_id: destination.id, default_assignee_id: nil)
    expect(assigned.reload.assignee_id).to be_nil
    # An UPDATE writes a new row version even when the value doesn't change.
    expect(ctid.call).to eq(before_ctid)
  end

  it "moves the company only through the audited rehome function and never rewrites audit rows" do
    pay_period = create(:pay_period, company: company)
    original = AuditLog.record!(user: super_admin, organization_id: source.id, company_id: company.id, action: "payroll#reviewed",
      record_type: "pay_periods", record_id: pay_period.id)
    statements = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| statements << payload[:sql] }

    destination = begin
      transfer!
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber)
    end

    expect(statements).to include(a_string_matching(/rehome_company_audit_logs/))
    expect(statements.grep(/\AUPDATE "companies"/i).grep(/organization_id/)).to be_empty
    expect(statements.grep(/\A(UPDATE|DELETE FROM) "audit_logs"/i)).to be_empty
    expect(original.reload.organization_id).to eq(destination.id)
    expect(company.reload.organization_id).to eq(destination.id)
    expect(AuditLog.where(action: "audit_logs#rehomed", company_id: company.id).count).to eq(1)
  end
end
