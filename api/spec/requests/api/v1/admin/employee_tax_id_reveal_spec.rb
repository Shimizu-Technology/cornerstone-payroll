# frozen_string_literal: true

require "rails_helper"

# Employee answers carry the last four of a tax ID. The whole number comes only
# from reveal_tax_id, which saves who looked before it answers.
RSpec.describe "Showing a worker's full tax ID", type: :request, employee_terms_fixture: false do
  include EmployeeLinkHelpers
  include LogCapture

  let(:ssn) { "900-70-1234" }
  let(:ein) { "98-0000913" }
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:other_company) { create(:company, organization: organization) }
  let(:other_firm_company) { create(:company) }
  let(:employee) { create(:employee, company: company, first_name: "Ada", last_name: "Fixture", ssn_encrypted: ssn) }
  let(:contractor) { create(:employee, :business_contractor, company: company, contractor_ein: ein) }
  let(:admin) { staff(:admin) }

  before { ensure_verified_test_tax_years(2024, 2025, 2026) }

  def staff(role, home: company, assigned: [ home ])
    user = create(:user, organization: home.organization, company: home, role: role, clerk_id: "user_reveal_#{role}_#{home.id}", name: "Fixture #{role}")
    assigned.each { |client| CompanyAssignment.find_or_create_by!(user: user, company: client) } if role.to_s.in?(%w[manager accountant client])
    user
  end

  def headers_for(user, at: company, **claims)
    { "X-Company-Id" => at.id.to_s }.merge(bearer(user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true, **claims))
  end

  def reveal(worker = employee, as: admin, field: "ssn", at: company, headers: nil)
    post "/api/v1/admin/employees/#{worker.id}/reveal_tax_id", params: { field: field }, headers: headers || headers_for(as, at: at), as: :json
  end

  def reveals = AuditLog.where(action: "employees#reveal_tax_id")

  def expect_refused(status)
    expect(response).to have_http_status(status), response.body
    expect(response.body).not_to include("1234", "0913")
    expect(reveals).to be_empty
  end

  %i[super_admin org_admin admin manager accountant].each do |role|
    it "shows the number to #{role}, who can open the worker, and records it" do
      user = staff(role)
      get "/api/v1/admin/employees/#{employee.id}", headers: headers_for(user)
      expect(response).to have_http_status(:ok), response.body

      reveal(as: user)

      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to eq("data" => { "field" => "ssn", "tax_id" => ssn })
      expect(response.headers["Cache-Control"]).to eq("no-store")
      log = reveals.sole
      expect(log).to have_attributes(user_id: user.id, actor_name: user.name, company_id: company.id, organization_id: organization.id,
        record_type: "employees", record_id: employee.id, subject_name: "Ada Fixture", event_category: "security", ip_address: be_present,
        metadata: { "revealed_field" => "ssn" })
      expect(log.attributes.to_json).not_to match(/900-?70-?1234/)
      expect(AuditLogPresenter.new(log).headline).to eq("#{user.name} viewed the full Social Security number for Ada Fixture")
    end
  end

  it "shows a business contractor's EIN the same way, and lists it in the person's history" do
    reveal(contractor, field: "contractor_ein")
    expect(response.parsed_body).to eq("data" => { "field" => "contractor_ein", "tax_id" => ein })

    get "/api/v1/admin/audit_logs", params: { company_id: company.id, employee_id: contractor.id }, headers: headers_for(admin)
    expect(response).to have_http_status(:ok), response.body
    expect(response.body).to include("viewed the full EIN for")
    expect(response.body).not_to include(ein)
  end

  it "refuses another client's worker, a client the person isn't assigned to, and another firm" do
    accountant = staff(:accountant)
    elsewhere = create(:employee, company: other_company, ssn_encrypted: ssn)
    other_firm = create(:employee, company: other_firm_company, ssn_encrypted: ssn)

    reveal(elsewhere, as: accountant)
    expect_refused(:not_found)
    reveal(elsewhere, as: accountant, at: other_company)
    expect_refused(:forbidden)
    reveal(other_firm, as: admin)
    expect_refused(:not_found)
    reveal(other_firm, as: admin, at: other_firm_company)
    expect_refused(:forbidden)
  end

  it "refuses clients, view-only clients and workers" do
    client = staff(:client)
    viewer = create(:user, company: company, role: :client, clerk_id: "user_reveal_viewer", client_access_level: "viewer")
    CompanyAssignment.create!(user: viewer, company: company)
    worker = create(:user, company: company, role: :employee, clerk_id: "user_reveal_worker")

    [ client, viewer, worker ].each do |user|
      reveal(as: user)
      expect_refused(:forbidden)
    end
    post "/api/v1/admin/employees/#{employee.id}/reveal_tax_id", params: { field: "ssn" }, as: :json
    expect_refused(:unauthorized)
  end

  it "records the real person when someone is signed in as a coworker" do
    support = staff(:org_admin)
    coworker = staff(:accountant)

    reveal(headers: headers_for(coworker, act: { sub: support.clerk_id }))

    expect(response).to have_http_status(:ok), response.body
    log = reveals.sole
    expect(log).to have_attributes(user_id: coworker.id, real_user_id: support.id)
    expect(AuditLogPresenter.new(log, staff_view: true).headline).to include("#{support.name} signed in as #{coworker.name}")
  end

  it "sends no number when the record couldn't name the real person" do
    coworker = staff(:accountant)
    outsider = create(:user, company: create(:company), role: :org_admin, clerk_id: "user_reveal_outsider")
    [ { iss: ClerkSignInAs::DASHBOARD_ISSUER, sub: "user_dashboard_fixture" }, { sub: outsider.clerk_id }, { sub: "user_unknown" } ].each do |act|
      reveal(headers: headers_for(coworker, act: act))
      expect_refused(:forbidden)
      expect(response.parsed_body["error"]).to eq("Sign in as yourself to see this number, so the record shows who looked.")
    end
  end

  it "sends no number when the view can't be recorded" do
    allow(AuditLog).to receive(:record!).and_call_original
    allow(AuditLog).to receive(:record!).with(hash_including(action: "employees#reveal_tax_id")).and_raise(ActiveRecord::StatementInvalid, "synthetic")

    reveal

    expect_refused(:service_unavailable)
    expect(response.headers["Cache-Control"]).to eq("no-store")
    expect(response.parsed_body["error"]).to include("couldn't be recorded")
  end

  it "answers plainly for an unknown field and for a number that isn't saved" do
    reveal(field: "bank_account_number_encrypted")
    expect_refused(:unprocessable_entity)
    reveal(contractor, field: "ssn")
    expect_refused(:not_found)
    expect(response.parsed_body["error"]).to eq("No Social Security number is saved for this person")
  end

  it "keeps the number out of the logs" do
    headers = headers_for(admin)
    log = capture_rails_log { reveal(headers: headers) }

    expect(response).to have_http_status(:ok)
    expect(log).to include("/reveal_tax_id")
    expect(log).not_to match(/900-?70-?1234/)
  end

  it "works for a reviewer in a read-only practice copy, as opening the worker does" do
    allowed = lambda do |action|
      TestWorkspaceAccessPolicy.allowed?(user: admin, company: instance_double(Company, practice_copy?: true, test_workspace_read_only?: true),
        request_method: "POST", controller_path: "api/v1/admin/employees", action_name: action)
    end

    expect(allowed.call("reveal_tax_id")).to be(true)
    expect(allowed.call("terminate")).to be(false)
  end

  describe "every other employee answer" do
    let(:formatted_or_plain) { /900-?70-?1234|98-?0000913/ }

    it "carries the last four only, whatever the request asks" do
      [ {}, { mask_tax_ids: false }, { mask_tax_ids: true }, { include_sensitive: true } ].each do |asked|
        { employee => [ "ssn_last_four", "1234" ], contractor => [ "contractor_ein_last_four", "0913" ] }.each do |worker, (key, digits)|
          get "/api/v1/admin/employees/#{worker.id}", params: asked, headers: headers_for(admin)
          expect(response.parsed_body.dig("data", key)).to eq(digits)
          expect(response.body).not_to match(formatted_or_plain)

          patch "/api/v1/admin/employees/#{worker.id}", params: asked.merge(employee: { job_title: "Lead" }), headers: headers_for(admin), as: :json
          expect(response).to have_http_status(:ok), response.body
          expect(response.parsed_body.dig("data", key)).to eq(digits)
          expect(response.body).not_to match(formatted_or_plain)
        end
      end
      expect(reveals).to be_empty
    end

    # Walks the real routes, so a page added later is read too.
    it "sends no full number from any page that reads a worker" do
      client = staff(:client)
      routes = Rails.application.routes.routes.filter_map do |route|
        path = route.path.spec.to_s.delete_suffix("(.:format)")
        path if route.verb == "GET" && path.match?(%r{\A/api/v1/(?:admin|client)/employees(?:/|\z)}) && (path.scan(/:\w+/) - %w[:id :employee_id]).empty?
      end.uniq
      expect(routes.size).to be > 20

      opened = routes.product([ employee, contractor ]).count do |path, worker|
        user = path.start_with?("/api/v1/admin/") ? admin : client
        get path.gsub(/:(?:employee_)?id\b/, worker.id.to_s), headers: headers_for(user)
        expect(response.body).not_to match(formatted_or_plain), path
        response.successful?
      end
      expect(opened).to be > 20
    end

    it "is checked in every request spec" do
      expect(FullTaxIdGuard.leaks({ "data" => [ { "ssn" => "900701234" } ] })).to eq([ "data.0.ssn" ])
      expect(FullTaxIdGuard.leaks({ "note" => "EIN 98-0000913" })).to eq([ "note" ])
      [ "2026: 900-70-1234", "2026: 900701234" ].each { |text| expect(FullTaxIdGuard.leaks({ "ssn_note" => text })).to eq([ "ssn_note" ]) }
      expect(FullTaxIdGuard.leaks({ "ssn_last_four" => "1234", "id" => 900_701_234, "phone" => "671-555-0100" })).to be_empty
    end
  end

  describe "saving without touching the number" do
    it "keeps both numbers when the page sends blanks, as a tab opened before this release can" do
      patch "/api/v1/admin/employees/#{contractor.id}", params: { employee: { business_name: "Fixture Trades LLC", contractor_ein: "", ssn: "" } },
        headers: headers_for(admin), as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(contractor.reload).to have_attributes(business_name: "Fixture Trades LLC", contractor_ein: ein)

      patch "/api/v1/admin/employees/#{employee.id}", params: { employee: { job_title: "Lead", ssn: "", ssn_confirmation: "" } },
        headers: headers_for(admin), as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(employee.reload).to have_attributes(job_title: "Lead", ssn_encrypted: ssn)
    end

    it "removes a saved EIN only when asked to, and never from a business" do
      change = lambda do |attributes|
        patch "/api/v1/admin/employees/#{contractor.id}", params: { employee: attributes }, headers: headers_for(admin), as: :json
      end
      engaged = contractor.slice(:w9_intake_pending, :status, :pay_rate)
      [ engaged, { w9_intake_pending: true, status: "inactive", pay_rate: 0 } ].each do |state|
        contractor.update_columns(state)
        change.call(remove_contractor_ein: true)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.dig("details", "contractor_ein")).to eq([ "can't be removed from a business. Enter the right one instead." ])
        expect(contractor.reload.contractor_ein).to eq(ein)
      end
      contractor.update_columns(engaged)

      change.call(contractor_type: "individual", contractor_ein: "", remove_contractor_ein: false)
      expect(response).to have_http_status(:ok), response.body
      expect(contractor.reload).to have_attributes(contractor_type: "individual", contractor_ein: ein)

      change.call(remove_contractor_ein: true)
      expect(response).to have_http_status(:ok), response.body
      expect(contractor.reload.contractor_ein).to be_nil
      expect(response.parsed_body.dig("data", "contractor_ein_last_four")).to be_nil
      recorded = AuditLog.where(action: "employees#update", record_id: contractor.id).order(:id).last.metadata
      expect(recorded["changed_fields"]).to include("contractor_ein")
      expect(recorded.to_json).not_to match(/98-?0000913/)
    end

    it "refuses the masked text as a new number" do
      patch "/api/v1/admin/employees/#{employee.id}", params: { employee: { ssn: "•••-••-1234", ssn_confirmation: "•••-••-1234" } },
        headers: headers_for(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(employee.reload.ssn_encrypted).to eq(ssn)
    end

    it "changes the number only when the whole new one is typed twice" do
      save = lambda do |confirmation|
        patch "/api/v1/admin/employees/#{employee.id}", params: { employee: { ssn: "900-70-5678", ssn_confirmation: confirmation } },
          headers: headers_for(admin), as: :json
      end
      save.call("900-70-5679")
      expect(response).to have_http_status(:unprocessable_entity)
      save.call("900-70-5678")
      expect(response).to have_http_status(:ok), response.body
      expect(employee.reload.ssn_encrypted).to eq("900-70-5678")
      expect(response.parsed_body.dig("data", "ssn_last_four")).to eq("5678")
    end
  end
end
