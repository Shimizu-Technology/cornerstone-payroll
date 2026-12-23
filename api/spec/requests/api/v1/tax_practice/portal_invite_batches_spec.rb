# frozen_string_literal: true

require "rails_helper"

# Portal invites at scale: Tax admins preview and start bulk portal invites,
# watch their progress and per-client results; the Clients list shows and
# filters each client's portal status; a single invite is emailed through
# the same job.
RSpec.describe "Api::V1::TaxPractice::PortalInviteBatches", type: :request do
  include TaxPracticeRequestHelpers

  let(:organization) { create(:organization, portal_host_label: "invite-firm") }
  let(:tax_admin) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_invites_admin") }
  let(:preparer) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_invites_preparer") }
  let(:base_path) { "/api/v1/tax_practice/portal_invite_batches" }
  let(:sent) { [] }

  around do |example|
    keys = [ "REQUIRE_MFA", "TAX_PORTAL_BASE_DOMAIN", TaxPortal::EmailHold::ENV_KEY ]
    previous = ENV.to_h.slice(*keys)
    ENV["REQUIRE_MFA"] = "false"
    ENV["TAX_PORTAL_BASE_DOMAIN"] = "portal-invites.example.test"
    TaxPortalOriginRegistry.invalidate!
    example.run
  ensure
    keys.each { |key| previous.key?(key) ? ENV[key] = previous[key] : ENV.delete(key) }
    TaxPortalOriginRegistry.invalidate!
  end

  before do
    ENV[TaxPortal::EmailHold::ENV_KEY] = organization.id.to_s
    RlsDatabase.reset_isolated_runtime_cache!
    tax_workspace_on!(organization)
    TenantScope.as_system(reason: "Spec client portal switch") do
      OrganizationModuleSwitch.create!(organization: organization, key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
        turned_on_at: Time.current)
    end
    tax_grant!(tax_admin, organization, tax_role: "admin")
    tax_grant!(preparer, organization)
    allow(PortalNotifications).to receive(:delivery_enabled?).and_return(true)
    allow(PortalNotifications::Transport).to receive(:configured?).and_return(true)
    allow(StagingMailTransport).to receive(:deliver) do |payload, **|
      sent << payload
      { "id" => "msg_#{sent.size}" }
    end
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def client!(last_name, email: "#{last_name.downcase}.client@example.test", **attributes)
    as_tax_staff(organization) do
      TaxClient.create!(organization: organization, first_name: "Sample", last_name: last_name, email: email, **attributes)
    end
  end

  def link!(client, **attributes)
    as_tax_staff(organization) do
      TaxClientAccountLink.create!(organization: organization, tax_client: client, relationship: "self",
        authorization_basis: "self", invited_email: client.email, **attributes)
    end
  end

  def joined!(client)
    link!(client, status: "active", user: create(:user, organization: organization, company: nil, role: :tax_client),
      accepted_at: 1.day.ago)
  end

  def post_json(path, body, user: tax_admin)
    post path, params: body, headers: tax_sign_in(user), as: :json
  end

  it "is for Tax admins only" do
    post_json("#{base_path}/preview", { tax_client_ids: [ client!("One").id ] }, user: preparer)
    expect(response).to have_http_status(:forbidden)
    get "#{base_path}/latest", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:forbidden)
  end

  it "previews, starts, replays and reports a selection, problems first" do
    fresh = client!("Fresh")
    no_email = client!("Noemail", email: nil)
    joined = client!("Joined")
    joined!(joined)

    post_json("#{base_path}/preview", { tax_client_ids: [ fresh.id, no_email.id, joined.id ] })
    expect(response).to have_http_status(:ok), response.body
    expect(response.headers["Cache-Control"]).to eq("private, no-store")
    expect(response.parsed_body).to include("preview" => include("total" => 3, "ready" => 1, "no_email" => 1, "has_access" => 1),
      "readiness" => { "ready" => true })

    body = { request_key: "request-key-0001", tax_client_ids: [ fresh.id, no_email.id, joined.id ] }
    post_json(base_path, body)
    expect(response).to have_http_status(:accepted), response.body
    batch = response.parsed_body.fetch("batch")
    expect(batch).to include("kind" => "bulk", "state" => "running", "total" => 3, "done" => 0)
    expect(TaxPortalInviteBatchJob).to have_been_enqueued.with(organization.id, batch.fetch("id"))

    post_json(base_path, body)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("batch", "id")).to eq(batch.fetch("id"))

    post_json(base_path, body.merge(request_key: "request-key-0002"))
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("already_running")

    TaxPortalInviteBatchJob.perform_now(organization.id, batch.fetch("id"))
    get "#{base_path}/#{batch.fetch('id')}", headers: tax_sign_in(tax_admin)
    expect(response).to have_http_status(:ok)
    body = response.parsed_body
    expect(body.fetch("batch")).to include("state" => "finished", "sent" => 1, "skipped" => 2, "failed" => 0)
    expect(body.fetch("results").map { |row| [ row["display_name"], row["outcome"], row["reason"] ] }).to eq([
      [ "Noemail, Sample", "skipped", "no_email" ], [ "Joined, Sample", "skipped", "has_access" ], [ "Fresh, Sample", "sent", nil ]
    ])
    expect(response.body).not_to include("@example.test")

    get "#{base_path}/#{batch.fetch('id')}", params: { outcome: "sent" }, headers: tax_sign_in(tax_admin)
    expect(response.parsed_body.fetch("results").map { |row| row["tax_client_id"] }).to eq([ fresh.id ])
    expect(response.parsed_body.dig("meta", "total")).to eq(1)

    get "#{base_path}/latest", headers: tax_sign_in(tax_admin)
    expect(response.parsed_body.dig("batch", "id")).to eq(batch.fetch("id"))
    expect(sent.map { |payload| payload[:to] }).to eq([ fresh.email ])
  end

  it "starts a batch for every client matching the list filters" do
    first = client!("Alpha")
    client!("Bravo", email: nil)
    joined!(client!("Charlie"))

    post_json(base_path, { request_key: "request-key-filter", filter: { q: "", portal_status: "not_invited" } })
    expect(response).to have_http_status(:accepted), response.body
    expect(response.parsed_body.dig("batch", "total")).to eq(1)
    expect(as_tax_staff(organization) { TaxPortalInviteBatch.sole.tax_client_ids }).to eq([ first.id ])
  end

  it "refuses with a code while the firm's client email is held, and audits it" do
    ENV[TaxPortal::EmailHold::ENV_KEY] = ""
    post_json(base_path, { request_key: "request-key-held", tax_client_ids: [ client!("Held").id ] })
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("email_held")
    expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 422)

    post_json("#{base_path}/preview", { tax_client_ids: [ client!("Held2").id ] })
    expect(response.parsed_body.dig("readiness", "code")).to eq("email_held")
  end

  it "refuses a malformed selection" do
    post_json("#{base_path}/preview", { tax_client_ids: [ "abc" ] })
    expect(response).to have_http_status(:unprocessable_content)
    post_json("#{base_path}/preview", { tax_client_ids: [ 1 ], filter: {} })
    expect(response).to have_http_status(:unprocessable_content)
    post_json("#{base_path}/preview", { filter: { portal_status: "everyone" } })
    expect(response).to have_http_status(:unprocessable_content)
    post_json(base_path, { request_key: "short", tax_client_ids: [ 1 ] })
    expect(response.parsed_body["code"]).to eq("request_key_invalid")
  end

  describe "the Clients list" do
    it "shows each client's portal status and filters by it server-side" do
      never = client!("Never")
      invited = client!("Invited")
      link!(invited, status: "invited", invite_token_digest: "a" * 64, invite_expires_at: 5.days.from_now, last_invited_at: 2.days.ago)
      expired = client!("Expired")
      link!(expired, status: "invited", invite_token_digest: "b" * 64, invite_expires_at: 1.day.ago)
      joined = client!("Joined")
      joined!(joined)

      get "/api/v1/tax_practice/clients", headers: tax_sign_in(preparer)
      expect(response).to have_http_status(:ok)
      portal = response.parsed_body.fetch("clients").to_h { |row| [ row["id"], row["portal"] ] }
      expect(portal.transform_values { |value| value["status"] }).to include(never.id => "not_invited", invited.id => "invited",
        expired.id => "expired", joined.id => "joined")
      expect(portal[invited.id]["invited_at"]).to be_present
      expect(portal[invited.id]["invite_expires_at"]).to be_present

      %w[not_invited invited expired joined].zip([ never, invited, expired, joined ]).each do |status, client|
        get "/api/v1/tax_practice/clients", params: { portal_status: status }, headers: tax_sign_in(preparer)
        expect(response.parsed_body.fetch("clients").map { |row| row["id"] }).to eq([ client.id ]), status
        expect(response.parsed_body.dig("meta", "total")).to eq(1)
      end

      get "/api/v1/tax_practice/clients", params: { portal_status: "maybe" }, headers: tax_sign_in(preparer)
      expect(response).to have_http_status(:unprocessable_content)
    end
  end

  describe "a single invite" do
    it "queues its email through the invite job and still returns the link to copy" do
      client = client!("Single")
      post_json("/api/v1/tax_practice/clients/#{client.id}/portal_access/invitations",
        { invitation: { relationship: "self", invited_email: client.email } })
      expect(response).to have_http_status(:created), response.body
      email = response.parsed_body.fetch("email")
      expect(email).to include("status" => "queued")
      expect(response.parsed_body["invite_url"]).to include("#token=")
      expect(TaxPortalInviteBatchJob).to have_been_enqueued.with(organization.id, email.fetch("batch_id"), kind_of(String))

      job = ActiveJob::Base.queue_adapter.enqueued_jobs.find { |entry| entry[:job] == TaxPortalInviteBatchJob }
      expect(job[:args].to_json).not_to include(response.parsed_body["invite_token"])
      TaxPortalInviteBatchJob.perform_now(*ActiveJob::Arguments.deserialize(job[:args]))
      expect(sent.sole[:to]).to eq(client.email)

      get "#{base_path}/#{email.fetch('batch_id')}", headers: tax_sign_in(tax_admin)
      expect(response.parsed_body.dig("batch", "sent")).to eq(1)
    end

    it "refuses a second taxpayer invitation while one to another address is still waiting" do
      client = client!("Second")
      waiting = link!(client, status: "invited", invite_token_digest: "b" * 64, invite_expires_at: 4.days.from_now,
        invited_email: "older.address@example.test", last_invited_at: 1.day.ago)
      post_json("/api/v1/tax_practice/clients/#{client.id}/portal_access/invitations",
        { invitation: { relationship: "self", invited_email: "newer.address@example.test" } })
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("portal_self_invite_pending")
      expect(as_tax_staff(organization) { TaxClientAccountLink.for_organization(organization).where(tax_client_id: client.id).pluck(:id) })
        .to eq([ waiting.id ])
      expect(TaxPortalInviteBatchJob).not_to have_been_enqueued
    end

    it "says the email wasn't sent while the firm's client email is held" do
      ENV[TaxPortal::EmailHold::ENV_KEY] = ""
      client = client!("Heldsingle")
      post_json("/api/v1/tax_practice/clients/#{client.id}/portal_access/invitations",
        { invitation: { relationship: "self", invited_email: client.email } })
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.fetch("email")).to eq("status" => "not_sent", "code" => "email_held")
      expect(TaxPortalInviteBatchJob).not_to have_been_enqueued
    end
  end
end
