# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Staff module switches", type: :request do
  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company, role: "org_admin") }
  let(:path) { "/api/v1/admin/companies/#{company.id}/module_switches" }
  let(:key) { "hr.checklists" }
  let(:headers) { { "X-Company-Id" => company.id.to_s } }

  def sign_in(user)
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(user)
    allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(user.id)
  end

  def toggle_module(**attributes)
    patch path, params: { key: key }.merge(attributes), headers: headers, as: :json
  end

  def module_status
    response.parsed_body.fetch("modules").find { |item| item.fetch("key") == key }
  end

  it "reports every key off without creating switch or configuration rows" do
    sign_in(actor)
    expect { get path, headers: headers }.not_to change(CompanyModuleSwitch, :count)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("modules").pluck("key")).to eq(ModuleSwitch::KEYS)
    expect(response.parsed_body.fetch("modules").pluck("on").uniq).to eq([ false ])
    expect(response.headers.fetch("Cache-Control")).to include("no-store")
  end

  it "toggles immediately alongside scheduled pay settings and rejects a stale second edit" do
    profile = ClientOperatingProfile.create!(company: company, effective_on: PayrollBusinessClock.today + 30,
      version: 1, offering: "payroll_service", hours_source: "manual", reason: "Scheduled pay setup")
    profile_snapshot = profile.attributes
    sign_in(actor)

    expect { toggle_module(on: true, expected_id: nil) }.to change(CompanyModuleSwitch, :count).by(1)
    expect(response).to have_http_status(:ok), response.body
    expect(module_status).to include("on" => true)
    activation_id = module_status.fetch("latest_id")

    expect { toggle_module(on: true, expected_id: nil) }.not_to change(CompanyModuleSwitch, :count)
    expect(response).to have_http_status(:conflict)

    toggle_module(on: false, expected_id: activation_id, reason: "Pause rollout")
    expect(response).to have_http_status(:ok)
    expect(module_status).to include("on" => false)
    expect(module_status.fetch("history").pluck("on")).to eq([ false, true ])
    expect(ClientOperatingProfile.where(company: company).map(&:attributes)).to eq([ profile_snapshot ])
    expect(AuditLog.where(record_type: "CompanyModuleSwitch", company: company).pluck(:event_category)).to eq(%w[configuration configuration])
  end

  it "returns 404 for an inaccessible or mismatched route company with the guard in raise mode" do
    sign_in(actor)
    foreign = create(:company)
    foreign_path = "/api/v1/admin/companies/#{foreign.id}/module_switches"

    get foreign_path, headers: headers
    expect(response).to have_http_status(:not_found)
    patch foreign_path, params: { key: key, on: true, expected_id: nil }, headers: headers, as: :json
    expect(response).to have_http_status(:not_found)
    get foreign_path, headers: { "X-Company-Id" => foreign.id.to_s }
    expect(response).to have_http_status(:not_found)
  end

  it "keeps remittance queue activation scoped to the selected client" do
    other = create(:company, organization: company.organization)
    parent = "payroll.remittance_estimates"
    checks = ModuleSwitch::CHECKS.fetch(parent).transform_values { "Confirmed in rehearsal" }
    ModuleSwitch.turn_on!(company, parent, actor: actor, expected_id: nil, checks: checks)
    ModuleSwitch.turn_on!(company, "payroll.remittance_queue", actor: actor, expected_id: nil)
    sign_in(actor)

    [ company, other ].each do |client|
      get "/api/v1/admin/companies/#{client.id}/module_switches", headers: { "X-Company-Id" => client.id.to_s }
      expect(response).to have_http_status(:ok)
      item = response.parsed_body.fetch("modules").find { |row| row.fetch("key") == "payroll.remittance_queue" }
      expect(item.fetch("on")).to eq(client == company)
    end
  end

  it "preserves the legacy due-date write and audit when the queue is off and a reason is supplied" do
    sign_in(actor)
    period = create(:pay_period, :committed, company: company)
    worker = create(:employee, company: company)
    create(:payroll_item, pay_period: period, company: company, employee: worker, withholding_tax: 100)
    PayrollLiabilityPostingService.post!(pay_period: period, actor: actor)

    result = [ {}, { reason: "Example future metadata" } ].map do |extras|
      snapshot = nil
      PayrollLiabilityObligationDueDate.transaction(requires_new: true) do
        post "/api/v1/admin/payroll_liability_center/due_date", headers: headers, params: {
          payroll_liability_obligation: {
            pay_period_id: period.id, authority: PayrollLiabilityPostingService::GUAM_DRT, due_date: "2024-02-02"
          }.merge(extras)
        }, as: :json
        expect(response).to have_http_status(:ok)
        audit = AuditLog.where(action: "payroll_liability_obligation_due_dates#updated", company: company).sole
        saved = PayrollLiabilityObligationDueDate.find_by!(pay_period: period)
        snapshot = [ response.parsed_body, saved.attributes.except("id", "created_at", "updated_at"), audit.metadata ]
        raise ActiveRecord::Rollback
      end
      snapshot
    end
    expect(result.first).to eq(result.last)
  end

  it "denies managers and client users both entry points" do
    manager = create(:user, company: company, role: "manager")
    client = create(:user, :with_client_assignment, company: company, role: "client")
    [ manager, client ].each do |user|
      sign_in(user)
      get path, headers: headers
      expect(response).to have_http_status(:forbidden)
      toggle_module(on: true, expected_id: nil)
      expect(response).to have_http_status(:forbidden)
    end
    expect(CompanyModuleSwitch.where(company: company)).to be_empty
  end

  it "rejects module keys through the operating-profile editor" do
    sign_in(actor)
    patch "/api/v1/admin/companies/#{company.id}/operating_profile", headers: headers, params: {
      effective_on: PayrollBusinessClock.today.iso8601, reason: "Change module", lock_version: 0, changes: { key => true }
    }, as: :json

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to include("Unknown operating profile setting")
    expect(CompanyModuleSwitch.where(company: company)).to be_empty
  end
end
