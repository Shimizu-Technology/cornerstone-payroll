# frozen_string_literal: true

require "rails_helper"

RSpec.describe ClientManagerPolicy do
  include W9SpecHelpers

  let(:company) { create(:company) }
  let(:admin) { create(:user, role: :org_admin, company: company, organization: company.organization) }
  let(:manager) do
    create(:user, :with_client_assignment, role: :client, client_access_level: "manager", company: company,
      organization: company.organization)
  end

  # One profile version, edited in place between checks.
  def profile!(client_portal: {}, enabled: true)
    attributes = { client_portal_enabled: enabled, options: { "client_portal" => client_portal } }
    if (profile = company.client_operating_profiles.first)
      profile.update_columns(attributes)
    else
      ClientOperatingProfile.create!(
        ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: Date.new(2026, 1, 1)).merge(attributes)
      )
    end
  end

  def form_requests_on!
    ModuleSwitch.turn_on!(company, "hr.checklists", actor: admin, expected_id: nil)
    ModuleSwitch.turn_on!(company, ModuleSwitch::FORM_REQUESTS_KEY, actor: admin, expected_id: nil,
      checks: { "manager_two_step" => "Synthetic", "manager_walkthrough" => "Synthetic" }, session_claims: second_factor_claims(admin))
  end

  around { |example| TenantScope.with_company(company.id) { example.run } }

  it "allows nothing while both release gates are off, whatever the settings say" do
    profile!
    expect(described_class.permissions(manager, company).values).to all(be(false))
    expect(described_class.denial_reason(manager, :review_w9, company: company)).to eq(:gate_off)
    expect(described_class.denial_reason(manager, :print_codes, company: company)).to eq(:gate_off)
  end

  it "opens form actions with hr.form_requests and app actions with manager_app_access, separately" do
    profile!
    form_requests_on!
    expect(described_class.permissions(manager, company)).to eq(
      "print_codes" => false, "reset_sign_up" => false, "change_login" => false,
      "review_w4" => true, "review_w9" => true, "engage_contractor" => true, "quarantine_w9" => true, "full_form_copy" => true
    )

    profile!(client_portal: { "manager_app_access" => true })
    expect(described_class.permissions(manager, company).values).to all(be(true))
  end

  it "keeps every action off while the client portal is off" do
    profile!(enabled: false, client_portal: { "manager_app_access" => true })
    form_requests_on!
    expect(described_class.permissions(manager, company).values).to all(be(false))
  end

  it "honors each setting on its own" do
    form_requests_on!
    described_class::FORM_ACTIONS.each do |action|
      profile!(client_portal: { "manager_actions" => { action => false } })
      expect(described_class.denial_reason(manager, action, company: company)).to eq(:setting_off), action
      expect(described_class.permissions(manager, company).except(action, *described_class::APP_ACCESS_ACTIONS).values)
        .to all(be(true))
    end
  end

  it "refuses viewers, staff, other organizations and deactivated logins" do
    profile!
    form_requests_on!
    viewer = create(:user, :with_client_assignment, role: :client, client_access_level: "viewer", company: company,
      organization: company.organization)
    other = create(:company)
    outsider = create(:user, :with_client_assignment, role: :client, client_access_level: "manager", company: other,
      organization: other.organization)

    [ viewer, admin, outsider, nil ].each do |actor|
      expect(described_class.denial_reason(actor, :review_w9, company: company)).to eq(:not_client_manager)
    end

    manager.update!(active: false)
    expect(described_class.denial_reason(manager.reload, :review_w9, company: company)).to eq(:not_client_manager)
  end

  it "refuses View As and Clerk Sign in as" do
    profile!
    form_requests_on!
    expect(described_class.allowed?(manager, :review_w9, company: company)).to be(true)

    Current.set(view_as_grant: Object.new) do
      expect(described_class.denial_reason(manager, :review_w9, company: company)).to eq(:impersonated)
    end
    Current.set(clerk_impersonated: true) do
      expect(described_class.denial_reason(manager, :review_w9, company: company)).to eq(:impersonated)
    end
  end

  it "reads fresh rows, not the request's query or profile cache" do
    profile!
    form_requests_on!
    CompanyFeatures.with_cache do
      ActiveRecord::Base.cache do
        expect(described_class.allowed?(manager, :review_w9, company: company)).to be(true)
        profile!(client_portal: { "manager_actions" => { "review_w9" => false } })
        expect(described_class.denial_reason(manager, :review_w9, company: company)).to eq(:setting_off)
      end
    end
  end

  it "reads the scan gate fresh too, so a cached closed gate can't let a scan through" do
    profile!(client_portal: { "manager_actions" => { "full_form_copy" => false } })
    CompanyFeatures.with_cache do
      ActiveRecord::Base.cache do
        expect(described_class.scan_copy_denial(manager, company)).to be_nil
        form_requests_on!
        expect(described_class.scan_copy_denial(manager, company)).to eq(:setting_off)
      end
    end
  end

  it "keeps every gate closed on a practice copy" do
    profile!(client_portal: { "manager_app_access" => true })
    form_requests_on!
    expect(described_class.gate_open?(company, "review_w9")).to be(true)
    expect(described_class.gate_open?(company, "print_codes")).to be(true)

    allow(company).to receive(:practice_copy?).and_return(true)
    expect(described_class::ACTIONS.map { |action| described_class.gate_open?(company, action) }).to all(be(false))
  end

  it "checks payroll access without deactivating a closed practice login" do
    profile!
    form_requests_on!
    expect(manager).to receive(:payroll_access_allowed?).with(deactivate_closed_practice: false).and_call_original
    described_class.allowed?(manager, :review_w9, company: company)
  end

  it "rejects unknown actions" do
    expect { described_class.allowed?(manager, :approve_payroll, company: company) }.to raise_error(ArgumentError)
  end
end
