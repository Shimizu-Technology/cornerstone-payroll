# frozen_string_literal: true

require "rails_helper"

# Tax staff asking a client for a document (p2.56): asking for one or
# several, the email it sends, marking one received, cancelling and asking
# again, and who may do it.
RSpec.describe "Api::V1::TaxPractice::TaxDocumentRequests", type: :request do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:preparer) do
    create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_tdr_preparer", name: "Pat Preparer")
  end
  let!(:client) do
    as_tax_staff(organization) do
      TaxClient.create!(organization: organization, client_type: "individual", first_name: "Avery", last_name: "Sample",
        email: "avery.sample@example.test")
    end
  end
  let!(:tax_return) do
    as_tax_staff(organization) { TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2026, portal_visible: true) }
  end
  let(:path) { "/api/v1/tax_practice/returns/#{tax_return.id}/document_requests" }
  # Most examples ask from a practice whose Tax email is released.
  let(:released) { true }

  around do |example|
    keys = %w[REQUIRE_MFA TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS PORTAL_EMAIL_NOTIFICATIONS_ENABLED PORTAL_EMAIL_TRANSPORT]
    original = keys.index_with { |key| ENV.fetch(key, nil) }
    ENV["REQUIRE_MFA"] = "false"
    example.run
  ensure
    original.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    tax_workspace_on!(organization)
    tax_grant!(preparer, organization)
    next unless released

    ENV["TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS"] = organization.id.to_s
    ENV["PORTAL_EMAIL_NOTIFICATIONS_ENABLED"] = "true"
    ENV["PORTAL_EMAIL_TRANSPORT"] = "capture"
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def headers
    tax_sign_in(preparer)
  end

  def send_json(verb, url, **params)
    public_send(verb, url, headers: headers, params: params, as: :json)
    response.parsed_body
  end

  def ask(*items, expect_status: :created)
    body = send_json(:post, path, requests: items)
    expect(response).to have_http_status(expect_status), response.body
    body
  end

  def act(verb, request, expect_status: :ok, seen: request, **params)
    body = send_json(:post, "#{path}/#{request.fetch('id')}/#{verb}", status: seen.fetch("status"),
      ask_round: seen.fetch("ask_round"), **params)
    expect(response).to have_http_status(expect_status), response.body
    body
  end

  def notices
    as_tax_staff(organization) { TaxPracticeNotification.where(tax_return_id: tax_return.id).order(:id).to_a }
  end

  def document!(on: tax_return, status: "clean", filename: "statement.pdf", source: "staff")
    key = ->(prefix) { TaxDocumentStorage.key_for(prefix, organization_id: on.organization_id, tax_return_id: on.id, filename: filename) }
    document = TenantScope.with_tax_staff(on.organization_id) do
      TaxReturnDocument.create!(organization_id: on.organization_id, tax_return: on, tax_client_id: on.tax_client_id, category: "1099_int",
        filename: filename, content_type: "application/pdf", byte_size: 10, checksum_sha256: "a" * 64, scan_status: "pending",
        upload_source: source, quarantine_key: key.call(TaxDocumentStorage::QUARANTINE_PREFIX))
    end
    TenantScope.as_tax_system(reason: "Settle a spec document", actor: "spec") do
      attributes = { scan_status: status, scanned_at: Time.current }
      attributes.merge!(storage_key: key.call(TaxDocumentStorage::VAULT_PREFIX), quarantine_key: nil) if status == "clean"
      TaxReturnDocument.where(id: document.id).update_all(attributes) unless status == "pending"
    end
    document
  end

  it "asks for several documents at once, in one email, and lists who asked and when" do
    body = nil
    freeze_time do
      expect do
        body = ask({ label: " 1099-INT ", category: "1099_int", note: "From Sample Bank", needed_by: "2027-01-31" },
          { label: "Photo ID", category: "id" })
      end.to have_enqueued_job(TaxStageNoticeDeliveryJob).once.at(TaxReturns::StageNotice::HOLD.from_now)

      first, second = body.fetch("document_requests")
      expect(first).to include("label" => "1099-INT", "category" => "1099_int", "note" => "From Sample Bank", "needed_by" => "2027-01-31",
        "status" => "needed", "ask_round" => 1, "asked_at" => Time.current.iso8601,
        "asked_by" => { "id" => preparer.id, "name" => "Pat Preparer" }, "document" => nil)
      expect(second).to include("label" => "Photo ID", "note" => nil, "needed_by" => nil, "status" => "needed")
    end

    notice = notices.sole
    expect(notice).to have_attributes(kind: "document_request", channel: "email", status: "pending", tax_client_id: client.id,
      recipient_email: "avery.sample@example.test", subject: "Please send us something for your 2026 tax return")
    expect(notice.attributes.to_json).not_to include("1099-INT", "Sample Bank", "Photo ID")

    # A second ask during the wait joins the same email.
    expect { ask({ label: "Property tax bill" }) }.not_to have_enqueued_job(TaxStageNoticeDeliveryJob)
    expect(notices.size).to eq(1)

    entries = tax_audit_entries.select { |entry| entry.resource_type == "TaxDocumentRequest" && entry.event_category == "mutation" }
    expect(entries.size).to eq(3)
    expect(entries).to all(have_attributes(outcome: "success", actor_user_id: preparer.id, tax_client_id: client.id))
    expect(entries.map { |entry| entry.metadata.to_json }.join).not_to match(/1099|Sample Bank|Photo|Property/)
    expect(payroll_audit_actions.grep(/document_request/)).to be_empty
  end

  it "lists the email with the return's other client emails, where staff can stop it" do
    ask({ label: "1099-INT" })
    get "/api/v1/tax_practice/returns/#{tax_return.id}/client_emails", headers: headers
    email = response.parsed_body.fetch("client_emails").sole
    expect(email).to include("status" => "pending", "subject" => "Please send us something for your 2026 tax return")
    send_json(:post, "/api/v1/tax_practice/returns/#{tax_return.id}/client_emails/#{email.fetch('id')}/skip")
    expect(response.parsed_body.dig("email", "skip_label")).to eq("Staff chose not to email the client")
    # The next ask after a stopped email sends its own.
    ask({ label: "Photo ID" })
    expect(notices.map(&:status)).to eq(%w[skipped pending])
  end

  describe "whether the client is emailed" do
    def email_state
      get path, headers: headers
      expect(response).to have_http_status(:ok), response.body
      response.parsed_body
    end

    it "says so before asking, with the portal's readiness" do
      expect(email_state).to include("document_requests" => [],
        "email" => { "will_email" => true, "subject" => "Please send us something for your 2026 tax return", "skip_reason" => nil,
          "skip_label" => nil, "hold_minutes" => 5 },
        "portal" => { "portal_on" => false, "return_shown" => true, "uploads_on" => true, "client_has_login" => false, "shows_bill" => false })
    end

    it "says when showing the return would show its bill too" do
      shows = lambda do |**attributes|
        as_tax_staff(organization) { TaxReturn.find(tax_return.id).update!(attributes) }
        email_state.dig("portal", "shows_bill")
      end
      expect(shows.call(base_fee_cents: 15_000)).to be(false)
      expect(shows.call(bill_shared: true)).to be(true)
      expect(shows.call(payment_status: "waived")).to be(true)
      expect(shows.call(payment_status: "unpaid", base_fee_cents: 0)).to be(false)
    end

    it "says how long is left when the ask joins an email already waiting" do
      freeze_time do
        ask({ label: "1099-INT" })
        travel(3.minutes)
        expect(email_state.fetch("email")).to include("will_email" => true, "hold_minutes" => 2)
        expect(ask({ label: "Photo ID" }).fetch("email")).to include("hold_minutes" => 2)
        # One whose send failed waits for hours, so the next ask gets its own.
        as_tax_staff(organization) { notices.sole.update!(attempts: 4, next_attempt_at: 2.hours.from_now) }
        travel(3.minutes)
        expect(email_state.fetch("email")).to include("hold_minutes" => 5)
        ask({ label: "Property tax bill" })
        expect(notices.map(&:status)).to eq(%w[skipped pending])
      end
    end

    it "gives the reason staff will read, and records the ask's email as not sent for it" do
      as_tax_staff(organization) { tax_return.update!(client_emails_off: true) }
      expect(email_state.fetch("email")).to include("will_email" => false, "skip_label" => "This return is set to no client email")
      expect { ask({ label: "1099-INT" }) }.not_to have_enqueued_job(TaxStageNoticeDeliveryJob)
      expect(notices.sole).to have_attributes(status: "skipped", skip_reason: "return_emails_off")
    end

    it "emails a client who only wants emails about something to do" do
      portal_user = create(:user, organization: organization, company: nil, role: :tax_client, clerk_id: "user_tdr_portal")
      link = as_tax_staff(organization) do
        TaxClientAccountLink.create!(organization: organization, tax_client: client, user: portal_user, relationship: "self",
          status: "active", notification_preference: "action_needed", accepted_at: Time.current)
      end
      expect(email_state).to include("email" => a_hash_including("will_email" => true),
        "portal" => a_hash_including("client_has_login" => true))
      as_tax_staff(organization) { link.update!(notification_preference: "none") }
      expect(email_state.fetch("email")).to include("will_email" => false, "skip_reason" => "client_portal_emails_off")
    end

    context "when it is a demo practice" do
      let(:organization) { create(:organization, demo: true) }

      it "doesn't promise an email a demo practice will refuse to send" do
        refused = { "will_email" => false, "skip_reason" => "demo_address_refused", "skip_label" => "A demo practice only emails approved addresses" }
        stage = as_tax_staff(organization) { TaxWorkflowStage.seed_defaults!(organization).find(&:notify_client) }
        stage_preview = lambda do
          get "/api/v1/tax_practice/returns/#{tax_return.id}/client_emails/preview", headers: headers, params: { tax_workflow_stage_id: stage.id }
          response.parsed_body.fetch("preview")
        end
        expect(email_state.fetch("email")).to include(refused)
        expect(stage_preview.call).to include(refused)
        expect(ask({ label: "1099-INT" }).fetch("email")).to include(refused)
        # Looking is not trying: only the email itself records a refusal.
        expect(tax_audit_entries.map(&:action).grep(/demo/)).to be_empty

        approval = DemoOrganizationEmailApproval.method(:approved?)
        allow(DemoOrganizationEmailApproval).to receive(:approved?) do |organization_id:, email:|
          email == "avery.sample@example.test" || approval.call(organization_id: organization_id, email: email)
        end
        expect(email_state.fetch("email")).to include("will_email" => true)
        expect(stage_preview.call).to include("will_email" => true)
      end
    end

    context "when the practice's Tax email is on hold" do
      let(:released) { false }

      it "records the hold like any other client email" do
        expect(email_state.fetch("email")).to include("skip_reason" => "email_on_hold")
        ask({ label: "1099-INT" })
        expect(notices.sole).to have_attributes(status: "skipped", skip_reason: "email_on_hold")
        expect(tax_audit_entries.map(&:action)).to include("tax_stage_notice#held")
      end
    end
  end

  it "refuses an ask it can't record, and keeps none of a mixed one" do
    ask({ label: "1099-INT" })
    {
      [] => "document_requests_required",
      [ { label: "  " } ] => "document_request_invalid",
      [ { label: "Bank letter" }, { label: "x" * 121 } ] => "document_request_invalid",
      [ { label: "Bank letter", category: "final_return" } ] => "document_request_invalid",
      [ { label: "Bank letter", note: "n" * 501 } ] => "document_request_invalid",
      [ { label: "Bank letter", needed_by: "31/01/2027" } ] => "needed_by_invalid",
      [ { label: "Bank letter", needed_by: "2027-02-30" } ] => "needed_by_invalid",
      [ { label: "Bank letter" }, { label: "bank  LETTER" } ] => "document_request_repeated",
      [ { label: "Bank letter" }, { label: "1099-int" } ] => "document_request_already_open",
      Array.new(21) { |i| { label: "Item #{i}" } } => "too_many_document_requests"
    }.each do |items, code|
      expect(ask(*items, expect_status: :unprocessable_content)).to include("code" => code)
    end
    expect(as_tax_staff(organization) { TaxDocumentRequest.pluck(:label) }).to eq([ "1099-INT" ])
    expect(notices.size).to eq(1)
    denied = tax_audit_entries.select { |entry| entry.outcome == "denied" }
    expect(denied).to all(have_attributes(http_status: 422, resource_type: "TaxDocumentRequest"))
    expect(denied.map { |entry| [ entry.reason, entry.metadata.to_json ] }.join).not_to match(/bank|1099/i)
  end

  it "marks one received with a file on the return or on paper, and refuses any other file" do
    first, second = ask({ label: "1099-INT" }, { label: "Photo ID" }).fetch("document_requests")
    file = document!
    body = act(:receive, first, document_id: file.id)
    expect(body.fetch("document_requests").find { |item| item["id"] == first["id"] }).to include("status" => "received",
      "received_via" => "staff_file", "received_by" => { "id" => preparer.id, "name" => "Pat Preparer" },
      "document" => { "id" => file.id, "filename" => "statement.pdf", "scan_status" => "clean" })

    other_return = as_tax_staff(organization) { TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2025) }
    [ document!(on: other_return), document!(status: "infected") ].each do |unusable|
      act(:receive, second, document_id: unusable.id, expect_status: :unprocessable_content)
    end
    act(:receive, second, expect_status: :unprocessable_content)
    act(:receive, second, document_id: file.id, on_paper: true, expect_status: :unprocessable_content)
    body = act(:receive, second, on_paper: true)
    expect(body.fetch("document_requests").last).to include("status" => "received", "received_via" => "paper", "document" => nil)
  end

  describe "deleting the file that answered a request" do
    def delete_file(file, expect_status: :ok)
      delete "/api/v1/tax_practice/returns/#{tax_return.id}/documents/#{file.id}", headers: headers
      expect(response).to have_http_status(expect_status), response.body
      response.parsed_body
    end

    def listed(id)
      get path, headers: headers
      response.parsed_body.fetch("document_requests").find { |item| item["id"] == id }
    end

    it "puts the request back on the client's list and says so, without emailing them" do
      first, second = ask({ label: "1099-INT" }, { label: "Photo ID" }).fetch("document_requests")
      file = document!
      act(:receive, first, document_id: file.id)
      act(:receive, second, on_paper: true)
      sent = notices.size
      deleted = delete_file(file)
      expect(listed(first["id"])).to include("status" => "needed", "document" => nil, "received_at" => nil, "file_problem" => nil,
        "ask_again_reason" => "the file we had was removed")
      expect(listed(second["id"])).to include("status" => "received")
      expect(deleted).to include("asked_for_again" => [ { "id" => first["id"], "label" => "1099-INT" } ])
      expect(notices.size).to eq(sent)

      entry = tax_audit_entries.find { |item| item.action == "api/v1/tax_practice/tax_document_requests#file_deleted" }
      expect(entry).to have_attributes(outcome: "success", actor_user_id: preparer.id, tax_client_id: client.id,
        resource_type: "TaxDocumentRequest", resource_id: first["id"].to_s)
      expect(entry.metadata.to_json).not_to include("1099")
    end

    it "leaves one open request when the same name has been asked for again" do
      first = ask({ label: "1099-INT" }).fetch("document_requests").sole
      file = document!
      act(:receive, first, document_id: file.id)
      second = ask({ label: "1099-int" }).fetch("document_requests").find { |item| item["id"] != first["id"] }
      deleted = delete_file(file)
      expect(listed(first["id"])).to include("status" => "cancelled", "cancelled_by" => { "id" => preparer.id, "name" => "Pat Preparer" })
      expect(deleted).to include("asked_for_again" => [])
      expect(listed(second["id"])).to include("status" => "needed", "file_problem" => nil)
    end

    it "puts back only one of two requests with the same name that the same file answered" do
      file = document!
      ids = Array.new(2) do
        request = ask({ label: "1099-INT" }).fetch("document_requests").find { |item| item["status"] == "needed" }
        act(:receive, request, document_id: file.id)
        request["id"]
      end
      expect(delete_file(file)).to include("asked_for_again" => [ { "id" => ids.first, "label" => "1099-INT" } ])
      expect(ids.map { |id| listed(id)["status"] }).to eq(%w[needed cancelled])
    end

    it "keeps the request as it was when the file is kept, and leaves other files' requests alone" do
      first = ask({ label: "1099-INT" }).fetch("document_requests").sole
      act(:receive, first, document_id: document!.id)
      other = document!(filename: "other.pdf")
      expect(delete_file(other)).to include("asked_for_again" => [])
      expect(listed(first["id"])).to include("status" => "received")
      allow(TaxAuditLog).to receive(:append!).and_wrap_original do |original, **entry|
        raise ActiveRecord::StatementInvalid, "audit is down" if entry[:action].to_s.end_with?("#file_deleted")

        original.call(**entry)
      end
      file_id = listed(first["id"]).dig("document", "id")
      delete "/api/v1/tax_practice/returns/#{tax_return.id}/documents/#{file_id}", headers: headers
      expect(response).not_to have_http_status(:ok)
      expect(as_tax_staff(organization) { TaxReturnDocument.find(file_id).deleted_at }).to be_nil
      expect(listed(first["id"])).to include("status" => "received")
    end
  end

  it "cancels one, and asks again with a reason once something is in" do
    first, second = ask({ label: "1099-INT", needed_by: "2027-01-31" }, { label: "Photo ID" }).fetch("document_requests")
    cancelled = act(:cancel, second).fetch("document_requests").find { |item| item["id"] == second["id"] }
    expect(cancelled).to include("status" => "cancelled", "cancelled_by" => { "id" => preparer.id, "name" => "Pat Preparer" })

    received = act(:receive, first, document_id: document!.id).fetch("document_requests").find { |item| item["id"] == first["id"] }
    expect(act(:ask_again, received, reason: " ", expect_status: :unprocessable_content)).to include("code" => "ask_again_reason_required")
    travel_to(10.minutes.from_now) do
      as_tax_staff(organization) { TaxPracticeNotification.update_all(status: "sent", sent_at: Time.current) }
      again = nil
      expect do
        again = act(:ask_again, received, reason: "The picture was blurry", needed_by: "2027-02-05").fetch("document_requests").first
      end.to have_enqueued_job(TaxStageNoticeDeliveryJob).once
      expect(again).to include("id" => first["id"], "status" => "needed", "ask_round" => 2, "ask_again_reason" => "The picture was blurry",
        "needed_by" => "2027-02-05", "document" => nil, "received_at" => nil, "asked_at" => Time.current.iso8601)
    end
    expect(notices.map(&:status)).to eq(%w[sent pending])
    expect(notices.last.attributes.to_json).not_to include("blurry")

    # A cancelled one can come back too, and a reminder for one still needed keeps its round.
    act(:ask_again, cancelled)
    reminded = act(:ask_again, cancelled.merge("status" => "needed", "ask_round" => 2)).fetch("document_requests").last
    expect(reminded).to include("status" => "needed", "ask_round" => 2)
  end

  it "starts a new round when one still needed is asked for differently, so a file chosen for the old reason isn't taken" do
    request = ask({ label: "1099-INT" }).fetch("document_requests").sole
    again = ->(from, **params) { act(:ask_again, from, **params).fetch("document_requests").sole }
    told = again.call(request, reason: "Send every page")
    expect(told).to include("status" => "needed", "ask_round" => 2, "ask_again_reason" => "Send every page")
    # The same reason, or none, only reminds them.
    same = again.call(told, reason: " Send  every page ")
    expect(same).to include("ask_round" => 2, "ask_again_reason" => "Send every page")
    # A plain reminder leaves the instruction, so giving the same one after it is still a reminder.
    reminded = again.call(same)
    expect(reminded).to include("ask_round" => 2, "ask_again_reason" => "Send every page")
    same = again.call(reminded, reason: "Send every page")
    expect(same).to include("ask_round" => 2)
    # Someone else's page still shows the round before.
    expect(act(:ask_again, request, reason: "Send a color copy", expect_status: :conflict)).to include("code" => "document_request_changed")
    expect(again.call(same, reason: "Send a color copy")).to include("ask_round" => 3, "ask_again_reason" => "Send a color copy")
  end

  it "refuses a change made from an out-of-date page, and sends back the fresh list" do
    request = ask({ label: "1099-INT" }).fetch("document_requests").sole
    file = document!
    act(:receive, request, document_id: file.id)
    %i[cancel receive ask_again].each do |verb|
      params = { receive: { on_paper: true }, ask_again: { reason: "Again" } }.fetch(verb, {})
      body = act(verb, request, expect_status: :conflict, **params)
      expect(body).to include("code" => "document_request_changed",
        "error" => "“1099-INT” has come in since you opened this page. Nothing was changed.")
      expect(body.fetch("document_requests").sole).to include("status" => "received", "document" => a_hash_including("id" => file.id))
    end
    denied = tax_audit_entries.select { |entry| entry.http_status == 409 }
    expect(denied.size).to eq(3)
    expect(denied.map(&:reason).join).not_to include("1099")
  end

  it "refuses asking again under a name already being asked for" do
    first = ask({ label: "1099-INT" }).fetch("document_requests").sole
    cancelled = act(:cancel, first).fetch("document_requests").sole
    ask({ label: "1099-INT" })
    expect(act(:ask_again, cancelled, expect_status: :unprocessable_content)).to include("code" => "document_request_already_open")
  end

  describe "who may use it" do
    it "answers another firm's return, and a request on another return, with the same 404" do
      other_org = create(:organization)
      foreign = as_tax_staff(other_org) do
        other = TaxClient.create!(organization: other_org, first_name: "Other", last_name: "Sample")
        tax_return = TaxReturn.create!(organization: other_org, tax_client: other, tax_year: 2026)
        [ tax_return, TaxDocumentRequest.create!(organization: other_org, tax_client: other, tax_return: tax_return, label: "W-2",
          asked_at: Time.current) ]
      end
      base = "/api/v1/tax_practice/returns/#{foreign.first.id}/document_requests"
      get base, headers: headers
      expect(response).to have_http_status(:not_found)
      send_json(:post, base, requests: [ { label: "W-2" } ])
      expect(response).to have_http_status(:not_found)
      %w[receive cancel ask_again].each do |verb|
        send_json(:post, "#{base}/#{foreign.last.id}/#{verb}", status: "needed", ask_round: 1, on_paper: true)
        expect(response).to have_http_status(:not_found)
        # Through this firm's own return, the other firm's request doesn't exist either.
        send_json(:post, "#{path}/#{foreign.last.id}/#{verb}", status: "needed", ask_round: 1, on_paper: true)
        expect(response).to have_http_status(:not_found)
      end
      expect(as_tax_staff(other_org) { foreign.last.reload.status }).to eq("needed")
    end

    it "refuses a client user, an employee and staff without a Tax grant" do
      company = create(:company, organization: organization)
      %i[client employee org_admin].each do |role|
        user = create(:user, organization: organization, company: company, role: role, clerk_id: "user_tdr_#{role}")
        auth = tax_sign_in(user)
        get path, headers: auth
        expect(response).to have_http_status(:forbidden), role.to_s
        post path, headers: auth, params: { requests: [ { label: "W-2" } ] }, as: :json
        expect(response).to have_http_status(:forbidden), role.to_s
      end
      expect(as_tax_staff(organization) { TaxDocumentRequest.count }).to eq(0)
    end

    it "asks nothing of an archived client" do
      as_tax_staff(organization) { client.update!(archived_at: Time.current, archived_by: preparer) }
      expect(ask({ label: "W-2" }, expect_status: :unprocessable_content)).to include("code" => "client_archived")
    end
  end
end
