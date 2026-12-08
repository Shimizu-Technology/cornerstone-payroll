# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Admin fulfillment step defaults", type: :request do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:other_company) { create(:company, organization: organization) }
  let(:admin) { create(:user, company: company, organization: organization, role: "admin", name: "Avery Operator") }
  let(:manager) { create(:user, company: company, organization: organization, role: "manager", name: "Morgan Lead") }
  let(:accountant) { create(:user, company: company, organization: organization, role: "accountant", name: "Blair Preparer") }
  let(:user) { admin }

  before do
    allow_any_instance_of(Api::V1::Admin::FulfillmentStepDefaultsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::FulfillmentStepDefaultsController).to receive(:current_company) { Company.find(company.id) }
    allow_any_instance_of(Api::V1::Admin::FulfillmentStepDefaultsController).to receive(:current_user) { User.find(user.id) }
  end

  def turn_on_firm_ops!
    CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: admin)
  end

  def save(steps)
    put "/api/v1/admin/fulfillment_step_defaults", params: { steps: steps }, as: :json
  end

  def step(body, step_key)
    body.fetch("steps").find { |entry| entry["step_key"] == step_key }
  end

  it "shows effective defaults with their source and only active company-authorized staff as assignees" do
    manager
    accountant
    create(:user, company: company, organization: organization, role: "accountant", name: "Inactive Preparer", active: false)
    create(:user, company: company, organization: organization, role: "client", name: "Client Approver")
    create(:user, company: other_company, organization: organization, role: "accountant", name: "Other Client Preparer")
    OrganizationFulfillmentStepDefault.create!(organization: organization,
      core_step_defaults: { "drop_tax_checks" => { "due_offset_days_from_payday" => 2 } })

    get "/api/v1/admin/fulfillment_step_defaults"

    expect(response).to have_http_status(:ok), response.body
    body = response.parsed_body
    expect(body.fetch("firm_ops_enabled")).to be(false)
    expect(body.fetch("steps").pluck("step_key")).to eq(CloseoutChecklists::Catalog::CORE_STEP_KEYS)
    expect(step(body, "prep_tax_checks")).to include("source" => "platform", "enabled" => true, "due_offset_days_from_payday" => 0,
      "proof_required" => false, "default_assignee_id" => nil, "label" => "Prepare FIT/GRT checks")
    expect(step(body, "drop_tax_checks")).to include("source" => "organization", "due_offset_days_from_payday" => 2, "proof_required" => true)
    expect(body.fetch("eligible_assignees").pluck("name")).to contain_exactly("Avery Operator", "Morgan Lead", "Blair Preparer")
    expect(response.headers["Cache-Control"]).to include("no-store")
  end

  it "refuses changes while payroll.firm_ops is off" do
    save([ { step_key: "prep_tax_checks", due_offset_days_from_payday: 1 } ])

    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "firm_ops_off")
    expect(CompanyFulfillmentStepDefault.count).to eq(0)
  end

  it "requires client configuration access" do
    turn_on_firm_ops!

    [ accountant, create(:user, company: company, organization: organization, role: "client") ].each do |denied|
      allow_any_instance_of(Api::V1::Admin::FulfillmentStepDefaultsController).to receive(:current_user) { User.find(denied.id) }
      save([ { step_key: "prep_tax_checks", due_offset_days_from_payday: 1 } ])
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/admin/fulfillment_step_defaults"
      expect(response).to have_http_status(:forbidden)
    end
    expect(CompanyFulfillmentStepDefault.count).to eq(0)
  end

  it "saves company rows from the inherited values, validates assignees, audits, and can return a step to the firm default" do
    turn_on_firm_ops!
    OrganizationFulfillmentStepDefault.create!(organization: organization,
      core_step_defaults: { "drop_tax_checks" => { "due_offset_days_from_payday" => 2 } })

    save([ { step_key: "drop_tax_checks", default_assignee_id: accountant.id },
           { step_key: "deliver_payroll_checks", enabled: false, due_offset_days_from_payday: 3, proof_required: false } ])

    expect(response).to have_http_status(:ok), response.body
    body = response.parsed_body
    expect(step(body, "drop_tax_checks")).to include("source" => "company", "due_offset_days_from_payday" => 2, "proof_required" => true,
      "default_assignee_id" => accountant.id)
    expect(step(body, "drop_tax_checks").fetch("default_assignee")).to include("id" => accountant.id, "name" => "Blair Preparer", "eligible" => true)
    expect(step(body, "deliver_payroll_checks")).to include("source" => "company", "enabled" => false, "due_offset_days_from_payday" => 3)
    expect(step(body, "prep_tax_checks")).to include("source" => "platform")
    audit = AuditLog.find_by!(action: "company_fulfillment_step_defaults#updated", record_id: company.id)
    expect(audit.metadata["after_values"].pluck("step_key")).to eq(%w[deliver_payroll_checks drop_tax_checks])
    expect(CompanyFulfillmentStepDefault.where(company_id: company.id).pluck(:updated_by_id).uniq).to eq([ admin.id ])

    save([ { step_key: "drop_tax_checks", inherit: true } ])
    expect(response).to have_http_status(:ok), response.body
    expect(step(response.parsed_body, "drop_tax_checks")).to include("source" => "organization", "default_assignee_id" => nil)
    expect(CompanyFulfillmentStepDefault.where(company_id: company.id).pluck(:step_key)).to eq(%w[deliver_payroll_checks])
  end

  it "rejects inactive, client, other-client and unknown assignees and out-of-range settings" do
    turn_on_firm_ops!
    inactive = create(:user, company: company, organization: organization, role: "accountant", active: false)
    client_user = create(:user, company: company, organization: organization, role: "client")
    outsider = create(:user, company: other_company, organization: organization, role: "accountant")

    [ inactive, client_user, outsider ].each do |candidate|
      save([ { step_key: "prep_tax_checks", default_assignee_id: candidate.id } ])
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("active staff member")
    end
    [
      { step_key: "prep_tax_checks", due_offset_days_from_payday: 15 },
      { step_key: "prep_tax_checks", due_offset_days_from_payday: -8 },
      { step_key: "prep_tax_checks", enabled: "yes" },
      { step_key: "prep_tax_checks", inherit: true, enabled: false },
      { step_key: "file_quarterly_return" },
      { step_key: "prep_tax_checks", assignee: admin.id }
    ].each do |bad|
      save([ bad ])
      expect(response).to have_http_status(:unprocessable_content), bad.inspect
    end
    save([ { step_key: "prep_tax_checks" }, { step_key: "prep_tax_checks" } ])
    expect(response).to have_http_status(:unprocessable_content)
    expect(CompanyFulfillmentStepDefault.count).to eq(0)
  end

  it "re-checks the actor's access against the database inside the lock" do
    turn_on_firm_ops!
    stale_actor = User.find(manager.id)
    expect(FulfillmentSteps::DefaultsService.allowed?(stale_actor, company)).to be(true)
    User.where(id: manager.id).update_all(active: false)

    expect do
      FulfillmentSteps::DefaultsService.update!(company, actor: stale_actor, steps: [ { "step_key" => "prep_tax_checks", "enabled" => false } ])
    end.to raise_error(FulfillmentSteps::DefaultsService::Forbidden)
    expect(CompanyFulfillmentStepDefault.count).to eq(0)
  end

  it "affects future generated runs only and never rewrites existing run steps" do
    activation = turn_on_firm_ops!
    activations = { ModuleSwitch::FIRM_OPS_KEY => activation }
    employee = create(:employee, company: company)
    first_run = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 6, 1), end_date: Date.new(2026, 6, 14),
      pay_date: Date.new(2026, 6, 19))
    create(:payroll_item, company: company, pay_period: first_run, employee: employee, net_pay: 400)
    FulfillmentSteps::Generator.generate!(pay_period: first_run, company: company, activations: activations, actor: admin)
    before = PayPeriodFulfillmentStep.where(pay_period_id: first_run.id).order(:position).pluck(:status, :due_on, :assigned_to_id, :updated_at)

    save([ { step_key: "prep_tax_checks", enabled: false }, { step_key: "drop_tax_checks", due_offset_days_from_payday: 4,
             default_assignee_id: accountant.id } ])
    expect(response).to have_http_status(:ok), response.body

    expect(PayPeriodFulfillmentStep.where(pay_period_id: first_run.id).order(:position).pluck(:status, :due_on, :assigned_to_id, :updated_at))
      .to eq(before)
    next_run = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 6, 15), end_date: Date.new(2026, 6, 28),
      pay_date: Date.new(2026, 7, 2))
    create(:payroll_item, company: company, pay_period: next_run, employee: employee, net_pay: 400)
    FulfillmentSteps::Generator.generate!(pay_period: next_run, company: company, activations: activations, actor: admin)
    expect(PayPeriodFulfillmentStep.where(pay_period_id: next_run.id).order(:position).limit(2).pluck(:step_key, :status, :due_on, :assigned_to_id))
      .to eq([ [ "prep_tax_checks", "not_applicable", nil, nil ], [ "drop_tax_checks", "not_started", Date.new(2026, 7, 6), accountant.id ] ])
  end
end
