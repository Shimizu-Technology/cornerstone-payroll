# frozen_string_literal: true

require "rails_helper"

# Activity history filtered by client and worker (piece 6a). A person only
# ever sees history for clients they can open, and a worker filter never
# reveals a worker they couldn't otherwise see: such a worker answers exactly
# like one that doesn't exist.
RSpec.describe "Api::V1::Admin::AuditLogs client and worker filters", type: :request do
  let!(:firm) { create(:organization, name: "Lantern Payroll Co") }
  let!(:kitchen) { create(:company, organization: firm, name: "Juniper Noodle House") }
  let!(:bakery) { create(:company, organization: firm, name: "Quartz Bakery") }
  let!(:other_firm) { create(:organization, name: "Distant Ledger Firm") }
  let!(:distant) { create(:company, organization: other_firm, name: "Distant Client") }

  let!(:ada) { create(:employee, company: kitchen, first_name: "Ada", last_name: "Quillfeather") }
  let!(:lev) { create(:employee, company: kitchen, first_name: "Lev", last_name: "Ostrander", status: "terminated", termination_date: Date.new(2026, 10, 3)) }
  let!(:bo_w2) { create(:employee, company: kitchen, first_name: "Bo", last_name: "Lindqvist", status: "terminated", termination_date: Date.new(2026, 9, 30)) }
  let!(:bo_1099) { create(:employee, :contractor, company: kitchen, first_name: "Bo", last_name: "Lindqvist", previous_employee: bo_w2) }
  let!(:cy) { create(:employee, company: bakery, first_name: "Cy", last_name: "Marrowby") }
  let!(:zed) { create(:employee, company: distant, first_name: "Zed", last_name: "Farholm") }

  let!(:org_admin) { create(:user, organization: firm, company: kitchen, role: "org_admin", name: "Odile Firmowner") }
  let!(:payroll_admin) { create(:user, organization: firm, company: kitchen, role: "admin") }
  let!(:accountant) do
    create(:user, organization: firm, company: kitchen, role: "accountant").tap do |user|
      CompanyAssignment.create!(user: user, company: kitchen)
    end
  end
  let!(:manager) { create(:user, organization: firm, company: kitchen, role: "manager") }
  let!(:super_admin) { create(:user, organization: firm, company: kitchen, role: "super_admin") }
  let!(:other_owner) { create(:user, organization: other_firm, company: distant, role: "org_admin") }

  let(:people) do
    { org_admin: org_admin, payroll_admin: payroll_admin, accountant: accountant, manager: manager,
      super_admin: super_admin, other_owner: other_owner }
  end
  let(:workers) { { ada: ada, lev: lev, bo_w2: bo_w2, bo_1099: bo_1099, cy: cy, zed: zed } }
  let(:clients) { { kitchen: kitchen, bakery: bakery, distant: distant } }

  before do
    with_audit_log_owner_escape_hatch { AuditLog.delete_all }
    workers.each_value do |worker|
      AuditLog.record!(user: org_admin, organization_id: worker.company.organization_id, company_id: worker.company_id,
        action: "employee#compensation_changed", record_type: "Employee", record_id: worker.id, subject_name: worker.full_name,
        metadata: { before: { pay_rate: "15.0" }, after: { pay_rate: "16.5" }, effective_on: "2026-12-01" })
    end
    clients.each_value do |client|
      AuditLog.record!(user: org_admin, organization_id: client.organization_id, company_id: client.id,
        action: "companies#update", record_type: "Company", record_id: client.id, subject_name: client.name)
    end
  end

  def as(person, header_company: nil)
    allow_any_instance_of(Api::V1::Admin::AuditLogsController).to receive(:current_user).and_return(person)
    allow_any_instance_of(Api::V1::Admin::AuditLogsController).to receive(:current_user_id).and_return(person.id)
    header_company ? { "X-Company-Id" => header_company.id.to_s } : {}
  end

  def subjects
    response.parsed_body.fetch("data").map { |row| row.fetch("subject_name") }.sort
  end

  # role, the client the page sends as its selected client (one-client logins),
  # client filter, worker filter => status, and the subjects shown.
  ROWS = [
    # Firm owner: every client in their firm, never another firm's.
    [ :org_admin, nil, nil, nil, :ok, %w[Ada Bo Bo Cy Juniper Lev Quartz] ],
    [ :org_admin, nil, :kitchen, nil, :ok, %w[Ada Bo Bo Juniper Lev] ],
    [ :org_admin, nil, :kitchen, :ada, :ok, %w[Ada] ],
    [ :org_admin, nil, nil, :ada, :ok, %w[Ada] ],
    [ :org_admin, nil, :kitchen, :lev, :ok, %w[Lev] ],
    [ :org_admin, nil, :kitchen, :bo_w2, :ok, %w[Bo Bo] ],
    [ :org_admin, nil, :kitchen, :bo_1099, :ok, %w[Bo Bo] ],
    [ :org_admin, nil, :bakery, :ada, :not_found, nil ],
    [ :org_admin, nil, :distant, nil, :forbidden, nil ],
    [ :org_admin, nil, :distant, :zed, :forbidden, nil ],
    [ :org_admin, nil, nil, :zed, :not_found, nil ],
    [ :payroll_admin, nil, :bakery, :cy, :ok, %w[Cy] ],
    [ :payroll_admin, nil, nil, :zed, :not_found, nil ],
    # An accountant assigned to one client sees only that client.
    [ :accountant, :kitchen, nil, nil, :ok, %w[Ada Bo Bo Juniper Lev] ],
    [ :accountant, :kitchen, :kitchen, :ada, :ok, %w[Ada] ],
    [ :accountant, :kitchen, nil, :lev, :ok, %w[Lev] ],
    [ :accountant, :kitchen, nil, :bo_1099, :ok, %w[Bo Bo] ],
    [ :accountant, :kitchen, nil, :cy, :not_found, nil ],
    [ :accountant, :kitchen, nil, :zed, :not_found, nil ],
    [ :accountant, :bakery, :bakery, nil, :forbidden, nil ],
    [ :accountant, :distant, :distant, :zed, :forbidden, nil ],
    # No activity history at all.
    [ :manager, :kitchen, nil, nil, :forbidden, nil ],
    [ :manager, :kitchen, :kitchen, :ada, :forbidden, nil ],
    # A platform administrator sees every firm.
    [ :super_admin, nil, :distant, :zed, :ok, %w[Zed] ],
    # The other firm's owner: their own client, and never this firm's workers.
    [ :other_owner, nil, nil, nil, :ok, %w[Distant Zed] ],
    [ :other_owner, nil, nil, :ada, :not_found, nil ],
    [ :other_owner, nil, :kitchen, :ada, :forbidden, nil ],
    [ :other_owner, nil, :distant, :bo_w2, :not_found, nil ]
  ].freeze

  ROWS.each do |role, header, client, worker, status, shown|
    it "#{role} · selected #{header || 'none'} · client #{client || 'any'} · worker #{worker || 'everyone'} => #{status}" do
      headers = as(people.fetch(role), header_company: header && clients.fetch(header))
      params = { company_id: client && clients.fetch(client).id, employee_id: worker && workers.fetch(worker).id }.compact

      get "/api/v1/admin/audit_logs", params: params, headers: headers

      expect(response).to have_http_status(status)
      if shown
        expect(subjects.map { |name| name.split.first }).to eq(shown)
      end
      if status == :not_found
        expect(response.parsed_body).to eq("error" => "We couldn't find that worker.", "code" => "worker_not_found")
      end
      # A refused filter never names the worker.
      expect(response.body).not_to include(workers.fetch(worker).last_name) if worker && status != :ok

      get "/api/v1/admin/audit_logs/export", params: params, headers: headers
      expect(response).to have_http_status(status)
    end
  end

  it "names the chosen worker and both of a linked person's records" do
    headers = as(org_admin)

    get "/api/v1/admin/audit_logs", params: { company_id: kitchen.id, employee_id: bo_1099.id }, headers: headers

    expect(response.parsed_body.dig("meta", "worker")).to eq(
      "id" => bo_1099.id, "name" => "Bo Lindqvist", "company_id" => kitchen.id, "record_ids" => [ bo_w2.id, bo_1099.id ].sort
    )
    expect(response.parsed_body.dig("meta", "total_count")).to eq(2)
  end

  it "includes a worker's own W-4 events recorded on the form, as the person's own history does" do
    AuditLog.record!(user: org_admin, organization_id: firm.id, company_id: kitchen.id, action: "employee_w4#applied",
      record_type: "EmployeeW4Submission", record_id: 9_001, subject_name: "Ada's W-4", metadata: { employee_id: ada.id })
    headers = as(org_admin)

    get "/api/v1/admin/audit_logs", params: { company_id: kitchen.id, employee_id: ada.id }, headers: headers

    expect(response.parsed_body.fetch("data").pluck("action")).to contain_exactly("employee#compensation_changed", "employee_w4#applied")
  end

  describe "the worker choices" do
    it "lists everyone on the client, people who left included, and a linked person once" do
      headers = as(org_admin)

      get "/api/v1/admin/audit_logs/workers", params: { company_id: kitchen.id }, headers: headers

      expect(response).to have_http_status(:ok)
      choices = response.parsed_body.fetch("data")
      expect(choices.map { |choice| choice.slice("id", "name", "note") }).to eq([
        { "id" => bo_1099.id, "name" => "Bo Lindqvist", "note" => "2 records: employee, then contractor" },
        { "id" => lev.id, "name" => "Lev Ostrander", "note" => "Left Oct 3, 2026" },
        { "id" => ada.id, "name" => "Ada Quillfeather", "note" => nil }
      ])
      expect(choices.first.fetch("record_ids")).to eq([ bo_w2.id, bo_1099.id ].sort)
    end

    {
      [ :org_admin, nil, :bakery ] => [ :ok, %w[Cy] ],
      [ :org_admin, nil, :distant ] => [ :forbidden, nil ],
      [ :org_admin, nil, nil ] => [ :unprocessable_entity, nil ],
      [ :accountant, :kitchen, nil ] => [ :ok, %w[Bo Lev Ada] ],
      [ :accountant, :kitchen, :bakery ] => [ :forbidden, nil ],
      [ :manager, :kitchen, :kitchen ] => [ :forbidden, nil ],
      [ :other_owner, nil, :kitchen ] => [ :forbidden, nil ],
      [ :other_owner, nil, :distant ] => [ :ok, %w[Zed] ]
    }.each do |(role, header, client), (status, names)|
      it "#{role} · selected #{header || 'none'} · client #{client || 'none'} => #{status}" do
        headers = as(people.fetch(role), header_company: header && clients.fetch(header))

        get "/api/v1/admin/audit_logs/workers", params: { company_id: client && clients.fetch(client).id }.compact, headers: headers

        expect(response).to have_http_status(status)
        expect(response.parsed_body.fetch("data").map { |choice| choice.fetch("name").split.first }).to eq(names) if names
        expect(response.body).not_to include("Quillfeather") if status != :ok
      end
    end
  end

  it "narrows by worker, date and action before leaving out document access (one small subquery)" do
    headers = as(org_admin)
    statements = []
    capture = ->(*, payload) { statements << payload[:sql] if payload[:sql].include?("NOT IN (SELECT") }

    ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
      get "/api/v1/admin/audit_logs", headers: headers, params: {
        company_id: kitchen.id, employee_id: ada.id, from: "2026-01-01T00:00:00Z", action_filter: "compensation",
        exclude_event_category: "document_access"
      }
    end

    expect(response).to have_http_status(:ok)
    expect(subjects).to eq([ "Ada Quillfeather" ])
    expect(statements).not_to be_empty
    statements.each do |sql|
      subquery = sql[sql.index("NOT IN (SELECT")..]
      expect(subquery).to include('"audit_logs"."record_id"').and include("created_at >=").and include("action ILIKE")
    end
  end
end
