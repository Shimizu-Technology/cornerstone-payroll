# frozen_string_literal: true

require "rails_helper"

# p2.04 (#971): the Tax Client Master behind TaxPractice::BaseController.
RSpec.describe "Api::V1::TaxPractice::Clients", type: :request do
  let(:organization) { create(:organization) }
  let(:other_org) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:preparer) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_tc_preparer") }
  let(:tax_admin) { create(:user, organization: organization, company: company, role: :org_admin, clerk_id: "user_tc_admin") }
  let(:outsider) { create(:user, organization: other_org, company: nil, role: :tax_only, clerk_id: "user_tc_outsider") }
  let(:clients_path) { "/api/v1/tax_practice/clients" }
  # A fictional routing number fails the ABA checksum; a live organization
  # needs one that passes it.
  let(:live_routing) { "011000015" }

  around do |example|
    original = ENV.fetch("REQUIRE_MFA", nil)
    ENV["REQUIRE_MFA"] = "false"
    example.run
  ensure
    original.nil? ? ENV.delete("REQUIRE_MFA") : ENV["REQUIRE_MFA"] = original
  end

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    tax_workspace_on!(organization)
    tax_grant!(preparer, organization)
    tax_grant!(tax_admin, organization, tax_role: "admin")
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def create_client!(org = organization, **attributes)
    as_tax_staff(org) do
      TaxClient.create!({ organization: org, client_type: "individual", first_name: "Avery", last_name: "Sample" }.merge(attributes))
    end
  end

  def raw_column(client, column)
    as_tax_staff(client.organization) do
      ActiveRecord::Base.connection.select_value("SELECT #{column} FROM tax_clients WHERE id = #{Integer(client.id)}")
    end
  end

  it "creates an individual client with masked sensitive fields, encrypted at rest, auditing field names only" do
    post clients_path, headers: tax_sign_in(preparer), as: :json, params: { client: {
      client_type: "individual", first_name: "Jordan", last_name: "Example", email: "Jordan@Example.test",
      filing_status: "married_filing_jointly", date_of_birth: "1985-04-12", spouse_name: "Riley Example",
      spouse_dob: "1986-05-01", bank_routing_number: live_routing, bank_account_number: "000123456789",
      bank_account_type: "checking", wants_direct_deposit: true, has_crypto_transactions: true,
      denied_eic_actc: true, denied_eic_actc_year: 2023, notification_preference: "none"
    } }

    expect(response).to have_http_status(:created), response.body
    body = response.parsed_body.fetch("client")
    expect(body).to include("display_name" => "Example, Jordan", "email" => "jordan@example.test",
      "date_of_birth" => "****-**-**", "has_date_of_birth" => true, "spouse_dob" => "****-**-**",
      "bank_routing_number" => "****0015", "bank_account_number" => "****6789", "has_bank_details" => true,
      "has_crypto_transactions" => true, "denied_eic_actc_year" => 2023, "notification_preference" => "none")
    expect(response.body).not_to include("1985-04-12", live_routing, "000123456789")

    client = as_tax_staff(organization) { TaxClient.find(body.fetch("id")) }
    expect(client.date_of_birth).to eq("1985-04-12")
    expect(client.bank_account_number).to eq("000123456789")
    %w[date_of_birth spouse_dob bank_routing_number bank_account_number].each do |column|
      stored = raw_column(client, column)
      expect(stored).to be_present
      expect(stored).not_to include("1985-04-12", "1986-05-01", live_routing, "000123456789")
    end

    entry = tax_audit_entries.last
    expect(entry).to have_attributes(event_category: "mutation", outcome: "success", organization_id: organization.id,
      tax_client_id: client.id, resource_type: "TaxClient", resource_id: client.id.to_s, actor_user_id: preparer.id)
    expect(entry.metadata.fetch("changed_fields")).to include("date_of_birth", "bank_account_number", "first_name")
    expect(entry.metadata.to_json).not_to include("1985-04-12", "000123456789", "Jordan")
    expect(payroll_audit_actions.grep(/tax_practice/)).to be_empty
  end

  it "creates a business client and refuses invalid fields with field-named errors" do
    post clients_path, headers: tax_sign_in(preparer), as: :json,
      params: { client: { client_type: "business", business_name: "Harbor Sample LLC", phone: "671-555-0100" } }
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.dig("client", "display_name")).to eq("Harbor Sample LLC")

    post clients_path, headers: tax_sign_in(preparer), as: :json, params: { client: {
      client_type: "individual", first_name: "No", date_of_birth: "2999-01-01", bank_routing_number: "123456780",
      filing_status: "bogus", wants_direct_deposit: true
    } }
    expect(response).to have_http_status(:unprocessable_content)
    errors = response.parsed_body.fetch("errors")
    expect(errors).to include(a_string_matching(/Last name/), a_string_matching(/Date of birth/),
      a_string_matching(/Filing status/), a_string_matching(/Bank account number is required/))
    expect(response.body).not_to include("2999-01-01", "123456780")
  end

  it "accepts only fictional routing numbers on a demo organization" do
    demo = create(:organization, demo: true)
    demo_preparer = create(:user, organization: demo, company: nil, role: :tax_only, clerk_id: "user_tc_demo")
    tax_workspace_on!(demo)
    tax_grant!(demo_preparer, demo)
    headers = tax_sign_in(demo_preparer).merge("X-Organization-Id" => demo.id.to_s)

    post clients_path, headers: headers, as: :json,
      params: { client: { first_name: "Demo", last_name: "Person", bank_routing_number: live_routing } }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("errors")).to include(a_string_matching(/fictional/))

    post clients_path, headers: headers, as: :json,
      params: { client: { first_name: "Demo", last_name: "Person", bank_routing_number: "123456789" } }
    expect(response).to have_http_status(:created), response.body
  end

  it "lists and searches the organization's clients, never another organization's, without logging the search text" do
    create_client!(first_name: "Morgan", last_name: "Alpha", email: "morgan@example.test", phone: "(671) 555-0100")
    create_client!(client_type: "business", first_name: nil, last_name: nil, business_name: "Beta Sample Co")
    archived = create_client!(first_name: "Casey", last_name: "Gamma")
    as_tax_staff(organization) { archived.archive!(preparer) }
    create_client!(other_org, first_name: "Morgan", last_name: "Hidden", phone: "6715550100")

    headers = tax_sign_in(preparer)
    get clients_path, headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("clients").pluck("display_name")).to eq([ "Alpha, Morgan", "Beta Sample Co" ])

    get clients_path, headers: headers, params: { q: "morgan" }
    expect(response.parsed_body.fetch("clients").pluck("display_name")).to eq([ "Alpha, Morgan" ])
    expect(tax_audit_entries.last.metadata).to include("searched" => true, "result_count" => 1)
    expect(tax_audit_entries.last.metadata.to_json).not_to include("morgan")

    [ "Morgan Alpha", "Alpha, Morgan", "6715550100", "671-555-0100" ].each do |query|
      get clients_path, headers: headers, params: { q: query }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("clients").pluck("display_name")).to eq([ "Alpha, Morgan" ])
    end
    get clients_path, headers: headers, params: { q: "Morgan %" }
    expect(response.parsed_body.fetch("clients")).to be_empty

    get clients_path, headers: headers, params: { archived: "archived" }
    expect(response.parsed_body.fetch("clients").pluck("display_name")).to eq([ "Gamma, Casey" ])
    get clients_path, headers: headers, params: { archived: "all", client_type: "business" }
    expect(response.parsed_body.fetch("clients").pluck("display_name")).to eq([ "Beta Sample Co" ])
    get clients_path, headers: headers, params: { per_page: 1, page: 2, archived: "all" }
    expect(response.parsed_body.fetch("meta")).to include("page" => 2, "per_page" => 1, "total" => 3)
    get clients_path, headers: headers, params: { archived: "bogus" }
    expect(response).to have_http_status(:unprocessable_content)
  end

  it "shows and edits a client with contacts, dependents and service types, masking every sensitive field" do
    client = create_client!(date_of_birth: "1970-01-02")
    as_tax_staff(organization) do
      client.contacts.create!(organization: organization, first_name: "Pat", last_name: "Contact", is_primary: true)
      client.dependents.create!(organization: organization, name: "Kid Sample", date_of_birth: "2015-06-07",
        relationship: "child", months_lived_with_client: 12)
    end

    get "#{clients_path}/#{client.id}", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:ok), response.body
    body = response.parsed_body.fetch("client")
    expect(body).to include("date_of_birth" => "****-**-**", "has_bank_details" => false)
    expect(body.fetch("contacts").first).to include("first_name" => "Pat", "is_primary" => true)
    expect(body.fetch("dependents").first).to include("name" => "Kid Sample", "date_of_birth" => "****-**-**")
    expect(response.body).not_to include("1970-01-02", "2015-06-07")
    expect(tax_audit_entries.last).to have_attributes(event_category: "read", tax_client_id: client.id, outcome: "success")

    patch "#{clients_path}/#{client.id}", headers: tax_sign_in(preparer), as: :json,
      params: { client: { comments: "Prefers mail", has_prior_year_return: true, date_of_birth: "" } }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("client", "has_date_of_birth")).to be(false)
    expect(tax_audit_entries.last.metadata.fetch("changed_fields")).to eq(%w[comments date_of_birth has_prior_year_return])
    changed = tax_audit_entries.last.metadata.fetch("record_changes").sole
    expect(changed).to include("record_type" => "TaxClient", "redacted_fields" => array_including("comments", "has_prior_year_return"))
    expect(changed.keys).not_to include("before_values", "after_values")
    expect(changed.to_json).not_to match(/Prefers mail|Avery|Sample|1970/)
  end

  it "reveals sensitive fields only through an audited read, and withholds them when the audit write fails" do
    client = create_client!(date_of_birth: "1980-02-03", bank_routing_number: live_routing, bank_account_number: "44445555",
      bank_account_type: "savings")
    as_tax_staff(organization) do
      client.dependents.create!(organization: organization, name: "Dependent Sample", date_of_birth: "2012-01-01")
    end

    post "#{clients_path}/#{client.id}/reveal_sensitive", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("client")).to include("date_of_birth" => "1980-02-03",
      "bank_routing_number" => live_routing, "bank_account_number" => "44445555")
    expect(response.parsed_body.dig("client", "dependents", 0, "date_of_birth")).to eq("2012-01-01")
    entry = tax_audit_entries.last
    expect(entry).to have_attributes(event_category: "read", action: "api/v1/tax_practice/clients#reveal_sensitive",
      tax_client_id: client.id, outcome: "success", http_status: 200)
    expect(entry.metadata.fetch("revealed_fields")).to match_array(TaxClient::SENSITIVE_FIELDS)
    expect(entry.metadata.to_json).not_to include("1980-02-03", "44445555")

    allow(TaxAuditLog).to receive(:append!).and_raise(ActiveRecord::StatementInvalid, "audit sink down")
    post "#{clients_path}/#{client.id}/reveal_sensitive", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:service_unavailable)
    expect(response.body).not_to include("1980-02-03", "44445555")
  end

  it "rolls a client change back when its audit write fails" do
    client = create_client!
    allow(TaxAuditLog).to receive(:append!).and_raise(ActiveRecord::StatementInvalid, "audit sink down")

    patch "#{clients_path}/#{client.id}", headers: tax_sign_in(preparer), as: :json, params: { client: { comments: "Changed" } }

    expect(response).to have_http_status(:service_unavailable)
    expect(as_tax_staff(organization) { client.reload.comments }).to be_nil
  end

  it "queues the practice company's choices refresh after a client change commits, only once the Tax Practice timekeeping master is on" do
    client = create_client!
    expect { post "#{clients_path}/#{client.id}/archive", headers: tax_sign_in(preparer) }
      .not_to have_enqueued_job(TimekeepingNativePracticeChoicesSyncJob)

    native_clock_master_on!(organization)
    expect { post "#{clients_path}/#{client.id}/unarchive", headers: tax_sign_in(preparer) }
      .to have_enqueued_job(TimekeepingNativePracticeChoicesSyncJob).with(organization.id)
    expect(response).to have_http_status(:ok)
    expect { patch "#{clients_path}/#{client.id}", headers: tax_sign_in(preparer), as: :json, params: { client: { last_name: "Renamed" } } }
      .to have_enqueued_job(TimekeepingNativePracticeChoicesSyncJob).with(organization.id)
  end

  it "archives and unarchives a client, and protects the internal firm client" do
    client = create_client!

    post "#{clients_path}/#{client.id}/archive", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("client", "archived")).to be(true)
    expect(as_tax_staff(organization) { client.reload.archived_by_id }).to eq(preparer.id)

    post "#{clients_path}/#{client.id}/unarchive", headers: tax_sign_in(preparer)
    expect(response.parsed_body.dig("client", "archived")).to be(false)

    post "#{clients_path}/ensure_internal", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "tax_admin_required")

    post "#{clients_path}/ensure_internal", headers: tax_sign_in(tax_admin)
    expect(response).to have_http_status(:created), response.body
    internal_id = response.parsed_body.dig("client", "id")
    expect(response.parsed_body.fetch("client")).to include("internal" => true, "system_kind" => "internal")
    expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", tax_client_id: internal_id)
    post "#{clients_path}/ensure_internal", headers: tax_sign_in(tax_admin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("client", "id")).to eq(internal_id)
    expect(tax_audit_entries.last).to have_attributes(event_category: "read", outcome: "success", tax_client_id: internal_id,
      action: "api/v1/tax_practice/clients#ensure_internal")
    expect(as_tax_staff(organization) { TaxClient.where(system_kind: "internal").count }).to eq(1)

    post "#{clients_path}/#{internal_id}/archive", headers: tax_sign_in(tax_admin)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "internal_client_protected")
    patch "#{clients_path}/#{internal_id}", headers: tax_sign_in(tax_admin), as: :json, params: { client: { system_kind: nil } }
    expect(as_tax_staff(organization) { TaxClient.find(internal_id).system_kind }).to eq("internal")
    patch "#{clients_path}/#{internal_id}", headers: tax_sign_in(tax_admin), as: :json,
      params: { client: { business_name: "Renamed", client_type: "individual" } }
    expect(response).to have_http_status(:unprocessable_content)
    patch "#{clients_path}/#{internal_id}", headers: tax_sign_in(tax_admin), as: :json, params: { client: { comments: "Office work" } }
    expect(response).to have_http_status(:ok)
  end

  it "logs a read, not a creation, when a concurrent request created the internal client first" do
    winner = as_tax_staff(organization) { TaxClient.create!(organization: organization, **TaxClient::INTERNAL_ATTRIBUTES) }
    # The first lookup misses, as if the other request committed just after it.
    raced = false
    allow_any_instance_of(ActiveRecord::Relation).to receive(:find_by).and_wrap_original do |original, *args, **kwargs|
      criteria = args.first.is_a?(Hash) ? args.first : kwargs
      if !raced && criteria.symbolize_keys == { system_kind: "internal" }
        raced = true
        next nil
      end
      original.call(*args, **kwargs)
    end

    post "#{clients_path}/ensure_internal", headers: tax_sign_in(tax_admin)

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("client", "id")).to eq(winner.id)
    expect(tax_audit_entries.last).to have_attributes(event_category: "read", tax_client_id: winner.id)
    expect(tax_audit_entries.map(&:event_category)).not_to include("mutation")
  end

  it "never shows a four-digit account number in full" do
    client = create_client!(bank_account_number: "4321")

    get "#{clients_path}/#{client.id}", headers: tax_sign_in(preparer)

    expect(response.parsed_body.dig("client", "bank_account_number")).to eq("****")
    expect(response.body).not_to include("4321")
  end

  it "answers 404 with a logged denial for another organization's client and for IDs beyond bigint" do
    foreign = create_client!(other_org)
    headers = tax_sign_in(preparer)

    [ foreign.id.to_s, (2**63).to_s, "-1", "abc" ].each do |id|
      get "#{clients_path}/#{id}", headers: headers
      expect(response).to have_http_status(:not_found), "expected 404 for #{id}"
    end
    patch "#{clients_path}/#{foreign.id}", headers: headers, as: :json, params: { client: { comments: "x" } }
    expect(response).to have_http_status(:not_found)
    post "#{clients_path}/#{foreign.id}/reveal_sensitive", headers: headers
    expect(response).to have_http_status(:not_found)
    expect(tax_audit_entries.last(3).map(&:outcome).uniq).to eq([ "denied" ])
    expect(as_tax_staff(other_org) { foreign.reload.comments }).to be_nil
  end

  it "refuses a user without a grant in the organization" do
    tax_workspace_on!(other_org)
    create_client!

    get clients_path, headers: tax_sign_in(outsider).merge("X-Organization-Id" => organization.id.to_s)
    expect(response).to have_http_status(:forbidden)
    get clients_path, headers: tax_sign_in(outsider)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "tax_grant_required")
  end

  describe "contacts and dependents" do
    it "says a contact's role changed without the text someone typed" do
      client = create_client!
      contact = as_tax_staff(organization) { client.contacts.create!(organization: organization, first_name: "Pat", last_name: "Contact", role: "Spouse") }
      Current.set(audit_changes: AuditChanges.new) do
        as_tax_staff(organization) { contact.update!(role: "Typed private role") }
        change = Current.audit_changes.take(company_id: nil, organization_id: organization.id, tax: true).first.fetch("record_changes").sole
        expect(change).to include("record_type" => "TaxClientContact", "redacted_fields" => [ "role" ])
        expect(change.to_json).not_to match(/Typed|Spouse/)
      end
    end

    let(:client) { create_client! }

    it "keeps at most one primary contact per client" do
      path = "#{clients_path}/#{client.id}/contacts"
      post path, headers: tax_sign_in(preparer), as: :json,
        params: { contact: { first_name: "First", last_name: "Contact", email: "first@example.test", is_primary: true } }
      expect(response).to have_http_status(:created), response.body
      first_id = response.parsed_body.dig("contact", "id")
      post path, headers: tax_sign_in(preparer), as: :json,
        params: { contact: { first_name: "Second", last_name: "Contact", is_primary: true, role: "Spouse" } }
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("contact", "role")).to eq("Spouse")
      second_id = response.parsed_body.dig("contact", "id")

      get path, headers: tax_sign_in(preparer)
      contacts = response.parsed_body.fetch("contacts")
      expect(contacts.map { |contact| [ contact["id"], contact["is_primary"] ] }).to eq([ [ second_id, true ], [ first_id, false ] ])

      patch "#{path}/#{first_id}", headers: tax_sign_in(preparer), as: :json,
        params: { contact: { is_primary: true, role: { "admin" => true } } }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("contact", "role")).to be_nil
      expect(as_tax_staff(organization) { client.contacts.where(is_primary: true).pluck(:id) }).to eq([ first_id ])

      delete "#{path}/#{second_id}", headers: tax_sign_in(preparer)
      expect(response).to have_http_status(:no_content)
      expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", tax_client_id: client.id,
        resource_type: "TaxClientContact", resource_id: second_id.to_s)
    end

    it "manages dependents with masked, encrypted birth dates and refuses another client's dependent" do
      other_client = create_client!(first_name: "Other")
      foreign_dependent = as_tax_staff(organization) do
        other_client.dependents.create!(organization: organization, name: "Not Yours")
      end
      path = "#{clients_path}/#{client.id}/dependents"

      post path, headers: tax_sign_in(preparer), as: :json, params: { dependent: {
        name: "Child Sample", date_of_birth: "2018-09-10", relationship: "daughter", months_lived_with_client: 12, is_student: true
      } }
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.fetch("dependent")).to include("date_of_birth" => "****-**-**", "is_student" => true)
      expect(response.body).not_to include("2018-09-10")

      post path, headers: tax_sign_in(preparer), as: :json, params: { dependent: { name: "Bad", months_lived_with_client: 13 } }
      expect(response).to have_http_status(:unprocessable_content)

      patch "#{path}/#{foreign_dependent.id}", headers: tax_sign_in(preparer), as: :json, params: { dependent: { name: "Taken" } }
      expect(response).to have_http_status(:not_found)
      delete "#{path}/#{foreign_dependent.id}", headers: tax_sign_in(preparer)
      expect(response).to have_http_status(:not_found)
      expect(as_tax_staff(organization) { foreign_dependent.reload.name }).to eq("Not Yours")
    end
  end

  it "keeps Tax client details out of request logs" do
    filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
    filtered = filter.filter("bank_routing_number" => live_routing, "bank_account_number" => "1234",
      "spouse_dob" => "1980-01-01", "date_of_birth" => "1980-01-01", "spouse_name" => "Riley",
      "dependent" => { "name" => "Kid" })
    expect(filtered.except("dependent").values).to all(eq("[FILTERED]"))
    expect(filtered.dig("dependent", "name")).to eq("[FILTERED]")

    env = Rack::MockRequest.env_for("/api/v1/tax_practice/clients?q=Smith")
    TaxPracticeLogPrivacy.new(->(_) { [ 200, {}, [] ] }).call(env)
    request = ActionDispatch::Request.new(env)
    expect(request.filtered_path).not_to include("Smith")
  end
end
