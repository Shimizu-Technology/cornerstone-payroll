# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Tax Practice Letters", type: :request do
  let(:path) { "/api/v1/tax_practice/letters" }
  let(:organization) { create(:organization) }
  let(:other_org) { create(:organization) }
  let(:company) { create(:company, organization: organization, name: "Harbor Example Bakery") }
  let(:other_company) { create(:company, organization: organization, name: "Hidden Example Shop") }
  let(:tax_user) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_letters_tax") }
  let(:payroll_user) { create(:user, organization: organization, company: company, role: :accountant, clerk_id: "user_letters_payroll") }
  let(:today) { PayrollBusinessClock.today }
  let(:client) { tax_client(organization) }

  before do
    tax_workspace_on!(organization)
    tax_grant!(tax_user, organization)
  end

  def tax_client(org)
    as_tax_staff(org) { TaxClient.create!(organization: org, client_type: "individual", first_name: "Mina", last_name: "Sample") }
  end

  def tax_letter(who = client, form_type: "Read a letter", **attributes)
    TenantScope.with_tax_staff(who.organization_id) do
      TaxReturn.create!(organization_id: who.organization_id, tax_client: who, tax_year: 2026,
        return_type: "notice", form_type: form_type, **attributes)
    end
  end

  def payroll_letter(for_company, code: "DEMO-941", **attributes)
    author = create(:user, organization: for_company.organization, company: for_company, role: :org_admin)
    TenantScope.as_system(reason: "Spec payroll letters") do
      AgencyNotice.create!(company: for_company, created_by: author, agency: "irs", notice_code: code,
        title: "Example payroll letter", notice_date: today - 10, received_on: today - 8, **attributes)
    end
  end

  it "returns the user's Tax letters and never payroll information for a Tax-only login" do
    first = tax_letter
    payroll_letter(company)
    prior_audits = payroll_audit_actions

    get path, headers: tax_sign_in(tax_user)

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("letters")).to contain_exactly(include("kind" => "tax", "id" => first.id))
    expect(response.parsed_body.fetch("counts")).to eq("to_answer" => 1, "mine" => 0, "answered" => 0)
    expect(response.parsed_body.dig("meta", "can_open_payroll")).to be(false)
    expect(tax_audit_entries.last).to have_attributes(event_category: "read", actor_user_id: tax_user.id)
    expect(payroll_audit_actions).to eq(prior_audits)
  end

  it "refuses payroll staff without a Tax grant and a user whose grant was revoked" do
    get path, headers: tax_sign_in(payroll_user)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("code")).to eq("tax_grant_required")

    TenantScope.as_system(reason: "Revoke the test Tax grant") do
      TaxStaffAccessGrant.where(user_id: tax_user.id).update_all(status: "revoked", revoked_at: Time.current)
    end
    get path, headers: tax_sign_in(tax_user)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("code")).to eq("tax_grant_required")
  end

  it "refuses a client, employee, and signed-out request" do
    %i[client employee].each do |role|
      user = create(:user, organization: organization, company: company, role: role, clerk_id: "user_letters_#{role}")
      get path, headers: tax_sign_in(user)
      expect(response).to have_http_status(:forbidden)
    end
    get path
    expect(response).to have_http_status(:unauthorized)
  end

  it "refuses view-as before reading either type of letter" do
    get path, headers: tax_sign_in(tax_user).merge(ViewAsGrant::HEADER => "spec-view-as")
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("code")).to eq("tax_view_as_prohibited")
  end

  it "refuses reading another firm even with an active grant in the user's own firm" do
    tax_workspace_on!(other_org)
    outside_user = create(:user, organization: other_org, company: nil, role: :tax_only, clerk_id: "user_letters_outside")
    tax_grant!(outside_user, other_org)
    tax_letter
    outside = tax_letter(tax_client(other_org))

    get path, headers: tax_sign_in(outside_user).merge("X-Organization-Id" => organization.id.to_s)
    expect(response).to have_http_status(:forbidden)
    get path, headers: tax_sign_in(outside_user)
    expect(response.parsed_body.fetch("letters")).to contain_exactly(include("id" => outside.id, "kind" => "tax"))
  end

  it "uses the payroll queue's assignments, workspace and module rules with both grants" do
    tax_grant!(payroll_user, organization)
    create(:company_assignment, company: company, user: payroll_user)
    visible = payroll_letter(company)
    payroll_letter(other_company, code: "DEMO-HIDDEN")
    foreign = create(:company, organization: other_org)
    payroll_letter(foreign, code: "DEMO-FOREIGN")
    workspace = create(:company, organization: organization, payroll_environment: "migration_rehearsal",
      migration_source_company: company, migration_rehearsal_status: "ready", test_workspace_purpose: "sandbox",
      test_workspace_expires_at: 2.days.from_now)
    create(:company_assignment, company: workspace, user: payroll_user, workspace_access_level: "operator")
    # A historical row in a company later restricted as a practice copy.
    author = create(:user, organization: organization, company: company, role: :org_admin)
    TenantScope.as_system(reason: "Spec historical payroll letter") do
      AgencyNotice.insert_all!([ { company_id: workspace.id, created_by_id: author.id, agency: "irs",
        notice_code: "DEMO-PRACTICE", title: "Example practice letter", notice_date: today, received_on: today } ])
    end
    first = tax_letter
    headers = tax_sign_in(payroll_user)

    get path, headers: headers
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("letters")).to contain_exactly(
      include("id" => first.id, "kind" => "tax"), include("id" => visible.id, "kind" => "payroll"))
    expect(response.parsed_body.fetch("counts")).to eq("to_answer" => 2, "mine" => 0, "answered" => 0)
    expect(response.parsed_body.fetch("meta")).to include("can_open_payroll" => true, "can_log_payroll" => false)

    admin = create(:user, organization: organization, company: company, role: :org_admin)
    ModuleSwitch.turn_on!(company, AgencyNotice::SWITCH_KEY, actor: admin, expected_id: nil)
    get path, headers: headers, params: { q: "Bakery Harbor" }
    expect(response.parsed_body.fetch("letters")).to contain_exactly(include("id" => visible.id, "kind" => "payroll"))
    expect(response.parsed_body.dig("meta", "can_log_payroll")).to be(true)
    get path, headers: headers, params: { q: "DEMO-941" }
    expect(response.parsed_body.fetch("letters").size).to eq(1)
    get path, headers: headers, params: { client: client.id }
    expect(response.parsed_body.fetch("letters")).to contain_exactly(include("id" => first.id, "kind" => "tax"))
  end

  it "orders and pages across both tables, with counts for exactly the same rows" do
    tax_grant!(payroll_user, organization)
    create(:company_assignment, company: company, user: payroll_user)
    done_stage = as_tax_staff(organization) do
      TaxWorkflowStage.create!(organization: organization, name: "Finished", slug: "finished", position: 1, is_terminal: true)
    end
    missing = tax_letter(form_type: "Unclear deadline")
    late = payroll_letter(company, code: "DEMO-LATE", response_due_on: today - 2)
    soon = tax_letter(form_type: "Due soon", due_on: today + 3, assigned_to_id: payroll_user.id)
    tax_done = tax_letter(form_type: "Finished letter", tax_workflow_stage_id: done_stage.id, signature_status: "not_needed")
    payroll_done = payroll_letter(company, code: "DEMO-SENT", status: "response_sent", response_due_on: today - 9)
    expected = {
      "to_answer" => [ [ "tax", missing.id ], [ "payroll", late.id ], [ "tax", soon.id ] ],
      "mine" => [ [ "tax", soon.id ] ],
      "answered" => [ [ "tax", tax_done.id ], [ "payroll", payroll_done.id ] ]
    }
    headers = tax_sign_in(payroll_user)

    expected.each do |tab, wanted|
      rows = []
      cursor = nil
      loop do
        get path, headers: headers, params: { tab: tab, per_page: 1, after: cursor }.compact
        expect(response).to have_http_status(:ok), response.body
        body = response.parsed_body
        rows.concat(body.fetch("letters").map { |row| row.values_at("kind", "id") })
        expect(body.fetch("counts")).to eq(expected.transform_values(&:length))
        cursor = body.dig("meta", "after")
        break if cursor.nil?
        expect(rows.size).to be < wanted.size
      end
      expect(rows).to eq(wanted)
    end
    get path, headers: headers, params: { q: "Sample Mina" }
    expect(response.parsed_body.fetch("counts")).to eq("to_answer" => 2, "mine" => 1, "answered" => 1)
  end

  it "does the same number of SQL reads with 50 and 1,000 visible letters" do
    tax_grant!(payroll_user, organization)
    create(:company_assignment, company: company, user: payroll_user)
    payroll_letter(company)
    client_id = client.id
    headers = tax_sign_in(payroll_user)

    add = lambda do |range|
      rows = range.map do |index|
        { organization_id: organization.id, tax_client_id: client_id, tax_year: 2026, return_type: "notice",
          form_type: "Example letter #{index}", jurisdiction: "guam", due_on: today + 1 }
      end
      as_tax_staff(organization) { TaxReturn.insert_all!(rows) }
    end
    count = lambda do
      reads = 0
      mark = ->(_name, _start, _finish, _id, event) { reads += 1 if event.fetch(:sql).match?(/\A\s*SELECT/i) }
      ActiveSupport::Notifications.subscribed(mark, "sql.active_record") { get path, headers: headers }
      expect(response).to have_http_status(:ok), response.body
      reads
    end

    add.call(1..49)
    count.call # Warm schema and instrumentation caches before comparing data sizes.
    small = count.call
    expect(response.parsed_body.dig("counts", "to_answer")).to eq(50)
    add.call(50..999)
    expect(count.call).to eq(small)
    expect(response.parsed_body.dig("counts", "to_answer")).to eq(1_000)
    expect(response.parsed_body.fetch("letters").size).to eq(50)
  end

  it "logs the letter with a new client, printed date and assignee and replays the same request key" do
    start = "/api/v1/tax_practice/returns/start"
    params = {
      request_key: "0123456789abcdef0123456789abcdef",
      client: { client_type: "individual", first_name: "Cora", last_name: "Sample" },
      tax_return: { tax_year: today.year, return_type: "notice", due_on: (today + 3).iso8601,
                    notice_number: "DEMO-172", notice_received_on: today.iso8601, assigned_to_id: tax_user.id },
      letter: { agency: "ssa", subject: "Check listed income", printed_on: (today - 1).iso8601, no_answer_by: false }
    }
    headers = tax_sign_in(tax_user)

    post start, headers: headers, params: params, as: :json
    expect(response).to have_http_status(:created), response.body
    created = response.parsed_body.dig("return", "id")
    post start, headers: headers, params: params, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("repeated" => true, "return" => include("id" => created))
    get path, headers: headers
    expect(response.parsed_body.fetch("letters")).to contain_exactly(
      include("id" => created, "number" => "DEMO-172", "agency" => "ssa", "assigned_to_id" => tax_user.id))
    get "/api/v1/tax_practice/returns/#{created}", headers: headers
    expect(response.parsed_body.dig("return", "notice_routing", "letter")).to include(
      "subject" => "Check listed income", "printed_on" => (today - 1).iso8601, "answer_by" => (today + 3).iso8601)

    params[:request_key] = "abcdef0123456789abcdef0123456789"
    params[:tax_return][:due_on] = nil
    post start, headers: headers, params: params, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("letter_answer_by_required")
    params[:letter][:no_answer_by] = true
    params[:tax_client_id] = as_tax_staff(organization) { TaxReturn.find(created).tax_client_id }
    params.delete(:client)
    post start, headers: headers, params: params, as: :json
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.dig("return", "due_on")).to be_nil
    expect(response.parsed_body.dig("return", "id")).not_to eq(created)
  end

  it "rejects out-of-range cursors but accepts a cursor from a row with no date" do
    headers = tax_sign_in(tax_user)
    invalid = Base64.urlsafe_encode64("999999999-01-01/tax/1", padding: false)
    get path, headers: headers, params: { after: invalid }
    expect(response).to have_http_status(:unprocessable_content)

    first = tax_letter
    second = tax_letter(form_type: "Another letter")
    get path, headers: headers, params: { per_page: 1 }
    expect(response.parsed_body.fetch("letters")).to contain_exactly(include("id" => first.id))
    get path, headers: headers, params: { per_page: 1, after: response.parsed_body.dig("meta", "after") }
    expect(response.parsed_body.fetch("letters")).to contain_exactly(include("id" => second.id))
  end

  it "matches search punctuation literally and counts renamed finished stages" do
    tax_letter(form_type: "Other letter", notice_number: "ABCZ7")
    finished = as_tax_staff(organization) do
      %w[Filed Replied Resolved].each_with_index.map do |name, index|
        TaxWorkflowStage.create!(organization: organization, name: name, slug: name.downcase,
          position: index + 1, is_terminal: true)
      end
    end
    letters = finished.map.with_index do |stage, index|
      tax_letter(form_type: "Letter #{index}", tax_workflow_stage_id: stage.id, notice_number: "AB%_'#{index}")
    end
    headers = tax_sign_in(tax_user)
    get path, headers: headers, params: { tab: "answered", q: "%_'" }
    expect(response.parsed_body.fetch("letters").pluck("id")).to match_array(letters.map(&:id))
    expect(response.parsed_body.fetch("counts")).to include("answered" => 3, "to_answer" => 0)
  end

  it "drops payroll rows when the staff role changes after the initial payroll check" do
    tax_grant!(payroll_user, organization)
    create(:company_assignment, company: company, user: payroll_user)
    payroll_letter(company)
    tax_letter
    headers = tax_sign_in(payroll_user)
    allow(AgencyNotices::QueueQuery).to receive(:access_denial).and_wrap_original do |check, user, **options|
      result = check.call(user, **options)
      TenantScope.as_system(reason: "Spec Payroll role revoked after initial access check") do
        User.where(id: user.id).update_all(role: User.roles.fetch("tax_only"))
      end
      result
    end
    get path, headers: headers
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("letters").pluck("kind")).to eq([ "tax" ])
    expect(response.parsed_body.dig("meta", "can_open_payroll")).to be(false)
  end

  it "keeps request keys out of duplicate letter titles and history" do
    headers = tax_sign_in(tax_user)
    start = "/api/v1/tax_practice/returns/start"
    keys = %w[0123456789abcdef0123456789abcdef fedcba9876543210fedcba9876543210]
    request_body = {
      tax_client_id: client.id,
      tax_return: { tax_year: today.year, return_type: "notice", notice_received_on: today.iso8601 },
      letter: { agency: "ssa", subject: "Wrong subject", printed_on: today.iso8601, no_answer_by: true }
    }
    ids = keys.map do |key|
      post start, headers: headers, params: request_body.merge(request_key: key), as: :json
      expect(response).to have_http_status(:created), response.body
      expect(response.body).not_to include(key)
      response.parsed_body.dig("return", "id")
    end
    letter_path = "/api/v1/tax_practice/returns/#{ids.last}"
    get letter_path, headers: headers
    expect(response.body).not_to include(*keys)
  end

  it "reads letter details from the return and leaves the old and new values in history" do
    headers = tax_sign_in(tax_user)
    created = tax_letter(form_type: "Wrong subject", jurisdiction: "federal",
      letter_subject: "Original subject", letter_agency: "irs")
    letter_path = "/api/v1/tax_practice/returns/#{created.id}"
    get letter_path, headers: headers
    unopened = response.parsed_body.fetch("return")
    expect(unopened).to include("form_type" => "Original subject", "agency_name" => "IRS")
    baseline = unopened.fetch("edit_fields")
    correction = { tax_return: {}, expected_fields: baseline,
      letter: { agency: "ssa", subject: "Corrected subject", printed_on: (today - 2).iso8601 } }
    patch letter_path, headers: headers, params: correction, as: :json
    expect(response).to have_http_status(:ok), response.body
    detail = response.parsed_body.fetch("return")
    expect(detail).to include("form_type" => "Corrected subject", "agency_name" => "Social Security")
    expect(detail.dig("notice_routing", "letter")).to include(correction.fetch(:letter).stringify_keys)
    expect(detail.fetch("events")).to include(include("old_value" => "Original subject", "new_value" => "Corrected subject"),
      include("old_value" => "Not entered", "new_value" => (today - 2).strftime("%b %-d, %Y")))
    as_tax_staff(organization) do
      expect(created.reload).to have_attributes(letter_subject: "Corrected subject", letter_agency: "ssa", letter_printed_on: today - 2)
      expect(created.workflow_events.flat_map { |event| event.metadata.keys }).not_to include("letter")
    end
    expect(tax_audit_entries.last.metadata.fetch("changed_fields")).to include(
      "letter_subject", "letter_printed_on", "letter_agency"
    )
    get path, headers: headers, params: { q: "Corrected subject" }
    expect(response.parsed_body.fetch("letters")).to contain_exactly(include("id" => created.id, "agency" => "ssa"))
    get path, headers: headers, params: { q: "Wrong subject" }
    expect(response.parsed_body.fetch("letters")).to be_empty
    get "/api/v1/tax_practice/returns", headers: headers, params: { q: "Corrected subject" }
    expect(response.parsed_body.fetch("returns")).to contain_exactly(include("id" => created.id, "form_type" => "Corrected subject"))
  end

  it "only conflicts on fields the edit would overwrite and returns the latest details for a retry" do
    headers = tax_sign_in(tax_user)
    created = tax_letter(letter_subject: "Original subject", letter_agency: "ssa", jurisdiction: "federal")
    letter_path = "/api/v1/tax_practice/returns/#{created.id}"
    get letter_path, headers: headers
    original = response.parsed_body.fetch("return")

    patch letter_path, headers: headers, params: { tax_return: { notes: "Someone added a note" } }, as: :json
    expect(response).to have_http_status(:ok)
    edit = { tax_return: { return_type: "notice" }, expected_fields: original["edit_fields"],
      expected_updated_at: original.dig("notice_routing", "letter", "version"), letter: { subject: "First edit" } }
    patch letter_path, headers: headers, params: edit, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("return", "notes")).to eq("Someone added a note")

    edit[:letter][:subject] = "My edit"
    patch letter_path, headers: headers, params: edit, as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("changed_fields")).to eq([ "letter_subject" ])
    expect(response.parsed_body.dig("return", "form_type")).to eq("First edit")

    edit[:expected_fields] = response.parsed_body.dig("return", "edit_fields")
    patch letter_path, headers: headers, params: edit, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("return", "form_type")).to eq("My edit")
  end

  it "returns a conflict for an edited notice number after the letter became a return" do
    headers = tax_sign_in(tax_user)
    letter = tax_letter
    letter_path = "/api/v1/tax_practice/returns/#{letter.id}"
    get letter_path, headers: headers
    baseline = response.parsed_body.dig("return", "edit_fields")

    patch letter_path, headers: headers, params: { tax_return: { return_type: "individual" } }, as: :json
    expect(response).to have_http_status(:ok)

    patch letter_path, headers: headers, params: { tax_return: { notice_number: "NEW-2" }, expected_fields: baseline }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("changed_fields")).to include("return_type")
    expect(response.parsed_body.fetch("return")).to include("return_type" => "individual", "notice_number" => nil)
  end

  it "clears letter details when changing to a return and does not revive the old details" do
    headers = tax_sign_in(tax_user)
    created = tax_letter(form_type: "Old subject", letter_subject: "Old subject", letter_agency: "ssa", letter_printed_on: today)
    letter_path = "/api/v1/tax_practice/returns/#{created.id}"
    get letter_path, headers: headers
    patch letter_path, headers: headers, params: {
      tax_return: { return_type: "individual" }, expected_fields: response.parsed_body.dig("return", "edit_fields")
    }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("return", "notice_routing")).to be_nil
    patch letter_path, headers: headers, params: { tax_return: { return_type: "notice" } }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("return", "notice_routing", "letter")).to include(
      "subject" => "Letter to read", "printed_on" => nil, "agency" => "both"
    )
  end

  it "refuses invalid dates on their own fields while still paging past previously stored dates" do
    headers = tax_sign_in(tax_user)
    old = tax_letter
    later = tax_letter(form_type: "Later letter")
    # These rows predate the write validation.
    as_tax_staff(organization) do
      old.update_columns(due_on: Date.new(207, 1, 1))
      later.update_columns(due_on: Date.new(12_001, 1, 1))
    end
    letter_path = "/api/v1/tax_practice/returns/#{old.id}"
    patch letter_path, headers: headers, params: {
      tax_return: { due_on: "0208-01-01", notice_received_on: "2101-01-01" }
    }, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("field_errors")).to include(
      "due_on" => [ TaxReturns::LetterDetails::DATE_MESSAGE ],
      "notice_received_on" => [ TaxReturns::LetterDetails::DATE_MESSAGE ]
    )
    last = tax_letter(form_type: "Last letter")
    as_tax_staff(organization) { last.update_columns(due_on: Date.new(12_002, 1, 1)) }
    seen = []
    cursor = nil
    3.times do
      get path, headers: headers, params: { per_page: 1, after: cursor }.compact
      expect(response).to have_http_status(:ok), response.body
      seen << response.parsed_body.fetch("letters").sole.fetch("id")
      cursor = response.parsed_body.dig("meta", "after")
    end
    expect(seen).to eq([ old.id, later.id, last.id ])
  end
end
