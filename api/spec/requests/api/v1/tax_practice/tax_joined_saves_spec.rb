# frozen_string_literal: true

require "rails_helper"

# p2.91: jobs that are really one job are one save. A signature or filing goes
# with its move, a payment with closing the return, and a new client with
# their return, fee and papers. Each is saved whole or not at all.
RSpec.describe "Tax joined saves", type: :request do
  include ActiveJob::TestHelper

  let(:organization) { create(:organization) }
  let(:other_org) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:preparer) { staff("preparer") }
  let(:reviewer) { staff("reviewer") }
  let(:returns_path) { "/api/v1/tax_practice/returns" }
  let(:start_path) { "#{returns_path}/start" }
  let(:today) { PayrollBusinessClock.today }
  let!(:client) { client!(first_name: "Rosa", last_name: "Demo", phone: "(671) 555-0143", email: "rosa@example.test") }
  let!(:stages) { as_tax_staff(organization) { TaxWorkflowStage.seed_defaults!(organization).index_by(&:platform_default_key) } }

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
    preparer && reviewer
    ENV["TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS"] = organization.id.to_s
    ENV["PORTAL_EMAIL_NOTIFICATIONS_ENABLED"] = "true"
    ENV["PORTAL_EMAIL_TRANSPORT"] = "capture"
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def staff(label, org: organization)
    create(:user, organization: org, company: nil, role: :tax_only, clerk_id: "user_joined_#{label}", name: "Demo #{label.capitalize}")
      .tap { |user| tax_grant!(user, org) }
  end

  def client!(org = organization, **attributes)
    as_tax_staff(org) { TaxClient.create!({ organization: org, client_type: "individual" }.merge(attributes)) }
  end

  def return!(stage: "in_review", **attributes)
    as_tax_staff(organization) do
      TaxReturn.create!({ organization: organization, tax_client: client, tax_year: 2026, form_type: "1040",
        assigned_to: preparer, reviewed_by: reviewer, stage: stages.fetch(stage) }.merge(attributes))
    end
  end

  # Approved by the reviewer and waiting in Ready to Sign.
  def approved_return!(**attributes)
    return!(**attributes).tap do |tax_return|
      send_json("#{returns_path}/#{tax_return.id}/approve", user: reviewer, skip_client_email: true,
        expected_updated_at: saved(tax_return).updated_at.iso8601(6))
      expect(response).to have_http_status(:ok), response.body
    end
  end

  # Signed, filed and waiting for pickup.
  def filed_return!(**attributes)
    approved_return!(**attributes).tap do |tax_return|
      move(tax_return, "ready_for_pickup", skip_client_email: true,
        tax_return: { signature_status: "signed", filing_status: "filed_drt", filed_at: today.iso8601 })
      expect(response).to have_http_status(:ok), response.body
    end
  end

  def send_json(path, user: preparer, **params)
    post path, headers: tax_sign_in(user), as: :json, params: params
    response.parsed_body
  end

  def move(tax_return, stage, **params)
    send_json("#{returns_path}/#{tax_return.id}/transition", tax_workflow_stage_id: stages.fetch(stage).id, **params)
  end

  def pay(tax_return, amount_cents: 20_000, key: SecureRandom.hex(16), **params)
    send_json("#{returns_path}/#{tax_return.id}/payments", payment: { amount_cents: amount_cents, received_on: today.iso8601,
      payment_method: "cash", request_key: key }, **params)
  end

  def start(**params)
    send_json(start_path, **{ request_key: SecureRandom.hex(16), client: { client_type: "individual", first_name: "Mina",
      last_name: "Toves", phone: "671-555-0199", email: "mina@example.test", mailing_address: "12 Sample St, Dededo" },
      tax_return: { tax_year: 2026, form_type: "1040", return_type: "individual", base_fee_cents: 17_500,
                    due_on: "2027-04-15", assigned_to_id: preparer.id, tax_workflow_stage_id: stages.fetch("documents_pending").id },
      requests: [ { label: "W-2", category: "w2" }, { label: "Photo ID", category: "id" } ] }.merge(params))
  end

  def saved(tax_return)
    as_tax_staff(organization) { TaxReturn.find(tax_return.id) }
  end

  def history(tax_return)
    as_tax_staff(organization) { tax_return.workflow_events.chronological.pluck(:event_type) }
  end

  # Everything these saves write. Refusals add only "denied" audit entries.
  def kept
    as_tax_staff(organization) do
      { clients: TaxClient.count, returns: TaxReturn.order(:id).map(&:attributes), events: TaxReturnWorkflowEvent.count,
        payments: TaxReturnPayment.count, requests: TaxDocumentRequest.count, emails: TaxPracticeNotification.count }
    end.merge(audits: tax_audit_entries.count { |entry| entry.event_category == "mutation" && entry.outcome == "success" })
  end

  def expect_nothing_kept(code: nil, status: :unprocessable_content)
    before = kept
    yield
    expect(response).to have_http_status(status), response.body
    expect(response.parsed_body["code"]).to eq(code) if code
    expect(kept).to eq(before)
  end

  def no_audit_after(count)
    written = 0
    allow(TaxAuditLog).to receive(:append!).and_wrap_original do |original, **attributes|
      written += 1 if attributes[:event_category] == "mutation"
      raise "audit log down" if written > count

      original.call(**attributes)
    end
  end

  describe "a move with its facts" do
    it "saves the signed form and the move together, with both in history and field names only in the log" do
      tax_return = approved_return!
      body = move(tax_return, "filing", tax_return: { signature_status: "signed", signed_at: today.iso8601 })

      expect(response).to have_http_status(:ok), response.body
      expect(body.fetch("return")).to include("signature_status" => "signed", "stage" => include("id" => stages.fetch("filing").id))
      expect(body).to include("previous_stage_id" => stages.fetch("ready_to_sign").id, "client_email" => include("status" => "pending"))
      expect(history(tax_return).last(2)).to eq(%w[status_changed signature_updated])
      entry = tax_audit_entries.last
      expect(entry.metadata).to include("changed_fields" => include("signature_status", "tax_workflow_stage_id"),
        "stage_id" => stages.fetch("filing").id)
      expect(entry.metadata.to_json).not_to include("Rosa")
    end

    it "saves the filing and the move together, and a waived signature counts" do
      tax_return = approved_return!
      move(tax_return, "ready_for_pickup", tax_return: { signature_status: "waived", filing_status: "filed_drt", filed_at: today.iso8601,
        drt_confirmation: "DRT-1", irs_confirmation: "IRS-1" })
      expect(response).to have_http_status(:ok), response.body
      expect(saved(tax_return)).to have_attributes(signature_status: "waived", filing_status: "filed_drt", drt_confirmation: "DRT-1",
        irs_confirmation: "IRS-1", tax_workflow_stage_id: stages.fetch("ready_for_pickup").id)
      expect(history(tax_return).last(3)).to eq(%w[status_changed signature_updated filing_updated])
    end

    it "keeps nothing when the return still needs a review, while the signature alone still saves" do
      tax_return = return!
      expect_nothing_kept(code: "tax_review_required") { move(tax_return, "filing", tax_return: { signature_status: "signed" }) }
      expect(response.parsed_body["error"]).to eq("A reviewer needs to approve this first.")

      patch "#{returns_path}/#{tax_return.id}", headers: tax_sign_in(preparer), as: :json, params: { tax_return: { signature_status: "signed" } }
      expect(response).to have_http_status(:ok), response.body
      expect(saved(tax_return).signature_status).to eq("signed")
    end

    it "keeps nothing for a future day, a value a move can't carry, a stage turned off, or another firm's stage" do
      tax_return = approved_return!
      foreign_stage = as_tax_staff(other_org) { TaxWorkflowStage.seed_defaults!(other_org).first }

      expect_nothing_kept(code: "tax_return_invalid") do
        move(tax_return, "filing", tax_return: { signature_status: "signed", signed_at: 3.days.from_now.iso8601 })
      end
      expect(response.parsed_body["errors"]).to eq([ "Signed at can't be in the future" ])
      expect_nothing_kept(code: "tax_return_invalid") do
        move(tax_return, "ready_for_pickup", tax_return: { signature_status: "signed", filing_status: "filed_drt", filed_at: 3.days.from_now.iso8601 })
      end
      expect(response.parsed_body["errors"]).to eq([ "Filed at can't be in the future" ])
      expect_nothing_kept(code: "move_facts_invalid") { move(tax_return, "filing", tax_return: "signed") }
      [ { signature_status: "requested" }, { signature_status: "signed", base_fee_cents: 1 }, { notes: "x" } ].each do |facts|
        expect_nothing_kept(code: "move_facts_invalid") { move(tax_return, "filing", tax_return: facts) }
      end
      expect_nothing_kept(code: "tax_return_invalid") { move(tax_return, "filing", tax_return: { signature_status: "signed", filing_status: "sent" }) }
      expect_nothing_kept(status: :not_found) do
        send_json("#{returns_path}/#{tax_return.id}/transition", tax_workflow_stage_id: foreign_stage.id, tax_return: { signature_status: "signed" })
      end
      as_tax_staff(organization) { stages.fetch("filing").update!(is_active: false) }
      expect_nothing_kept(code: "tax_return_invalid") { move(tax_return, "filing", tax_return: { signature_status: "signed" }) }
    end

    it "keeps nothing when the audit entry can't be written" do
      tax_return = approved_return!
      expect_nothing_kept(status: :service_unavailable) do
        no_audit_after(0)
        move(tax_return, "filing", tax_return: { signature_status: "signed" })
        RSpec::Mocks.space.proxy_for(TaxAuditLog).reset
      end
    end

    it "moves once when the same request comes twice, and still takes a move without facts" do
      tax_return = approved_return!
      2.times do
        move(tax_return, "filing", tax_return: { signature_status: "signed" })
        expect(response).to have_http_status(:ok), response.body
      end
      expect(history(tax_return).count("signature_updated")).to eq(2) # requested, then signed
      expect(tax_audit_entries.last).to have_attributes(event_category: "read", metadata: include("already_in_stage" => true))

      move(tax_return, "ready_to_sign")
      expect(response.parsed_body.dig("return", "stage", "id")).to eq(stages.fetch("ready_to_sign").id)
    end
  end

  describe "the client's email, when the stage began emailing after the page loaded" do
    def emailing!(stage)
      as_tax_staff(organization) { stages.fetch(stage).update!(notify_client: true) }
    end

    def notices(tax_return)
      as_tax_staff(organization) { TaxPracticeNotification.where(tax_return_id: tax_return.id).order(:id).pluck(:status, :skip_reason) }
    end

    nobody_agreed = { skip_client_email: true, real_skip_reason: true }

    it "sends nothing for a joined save or a payment that closes, and answers with what it recorded" do
      tax_return = approved_return!(base_fee_cents: 20_000)
      emailing!("ready_for_pickup")
      emailing!("complete")
      body = nil
      expect do
        body = move(tax_return, "ready_for_pickup", tax_return: { signature_status: "signed", filing_status: "filed_drt" }, **nobody_agreed)
      end.not_to have_enqueued_job(TaxStageNoticeDeliveryJob)
      expect(response).to have_http_status(:ok), response.body
      expect(body.fetch("client_email")).to include("status" => "skipped", "skip_reason" => "staff_skipped")

      expect { body = pay(tax_return, close: true, **nobody_agreed) }.not_to have_enqueued_job(TaxStageNoticeDeliveryJob)
      expect(body).to include("closed" => true, "client_email" => include("status" => "skipped", "skip_reason" => "staff_skipped"))
      expect(notices(tax_return).last(2)).to eq([ %w[skipped staff_skipped] ] * 2)
    end

    it "says why the client couldn't have been emailed anyway when a payment closes the return" do
      tax_return = filed_return!(base_fee_cents: 20_000)
      emailing!("complete")
      as_tax_staff(organization) { TaxClient.find(client.id).update!(email: nil) }
      expect(pay(tax_return, close: true, **nobody_agreed).fetch("client_email")).to include("status" => "skipped",
        "skip_reason" => "no_email_on_file", "skip_label" => "The client has no email address on file")
    end

    it "answers a repeated request with the email the first try recorded, and sends one" do
      tax_return = filed_return!(base_fee_cents: 20_000)
      emailing!("complete")
      key = SecureRandom.hex(16)
      first = pay(tax_return, key: key, close: true).fetch("client_email")
      expect(first).to include("status" => "pending")
      expect(pay(tax_return, key: key, close: true)).to include("closed" => true, "previous_stage_id" => nil, "client_email" => first)

      emailing!("ready_to_sign")
      moved = move(tax_return, "ready_to_sign").fetch("client_email")
      expect(move(tax_return, "ready_to_sign", **nobody_agreed).fetch("client_email")).to eq(moved)
      expect(notices(tax_return).last(2)).to eq([ %w[skipped replaced_by_later_move], [ "pending", nil ] ])
    end
  end

  describe "a payment that closes the return" do
    it "records the payment and closes the return in one save" do
      tax_return = filed_return!(base_fee_cents: 20_000)
      body = pay(tax_return, close: true)

      expect(response).to have_http_status(:created), response.body
      expect(body).to include("closed" => true, "amount_paid_cents" => 20_000, "payment_status" => "paid",
        "previous_stage_id" => stages.fetch("ready_for_pickup").id, "stage" => include("id" => stages.fetch("complete").id))
      expect(saved(tax_return)).to have_attributes(tax_workflow_stage_id: stages.fetch("complete").id, completed_at: be_present)
      expect(history(tax_return).last(2)).to eq(%w[payment_updated status_changed])
      entry = tax_audit_entries.last
      expect(entry.metadata).to include("tax_return_payment_id" => body.dig("payment", "id"), "stage_id" => stages.fetch("complete").id)
      expect(entry.metadata.to_json).not_to match(/20000|Rosa/)
    end

    it "records one payment and one move for a repeated request, even after the return is opened again" do
      tax_return = filed_return!(base_fee_cents: 20_000)
      key = SecureRandom.hex(16)
      pay(tax_return, key: key, close: true)
      pay(tax_return, key: key, close: true)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("closed" => true, "previous_stage_id" => nil)
      moves = history(tax_return).count("status_changed")

      move(tax_return, "ready_for_pickup", skip_client_email: true)
      pay(tax_return, key: key, close: true)
      expect(response.parsed_body).to include("closed" => false, "amount_paid_cents" => 20_000)
      expect(history(tax_return).count("status_changed")).to eq(moves + 1)
      expect(as_tax_staff(organization) { TaxReturnPayment.count }).to eq(1)
    end

    it "leaves a return open that was opened again after a payment on a finished return" do
      tax_return = filed_return!(base_fee_cents: 20_000)
      move(tax_return, "complete", skip_client_email: true)
      key = SecureRandom.hex(16)
      expect(pay(tax_return, key: key, close: true)).to include("closed" => true)
      move(tax_return, "ready_for_pickup", skip_client_email: true)
      expect(pay(tax_return, key: key, close: true)).to include("closed" => false)
      expect(saved(tax_return).tax_workflow_stage_id).to eq(stages.fetch("ready_for_pickup").id)
    end

    it "never closes with a payment whose history entry is from before entries kept its ID" do
      tax_return = filed_return!(base_fee_cents: 20_000)
      key = SecureRandom.hex(16)
      allow(TaxReturnWorkflowEvent).to receive(:record_return_changes!).and_wrap_original do |original, *args, **options|
        original.call(*args, **options.except(:metadata))
      end
      pay(tax_return, key: key)
      expect(pay(tax_return, key: key, close: true)).to include("closed" => false, "amount_paid_cents" => 20_000)
    end

    it "closes when a payment already saved on its own is sent again with closing" do
      tax_return = filed_return!(base_fee_cents: 20_000)
      key = SecureRandom.hex(16)
      expect(pay(tax_return, key: key)).not_to have_key("closed")
      expect(pay(tax_return, key: key, close: true)).to include("closed" => true, "amount_paid_cents" => 20_000)
    end

    it "keeps nothing and says why: not signed, not approved, not filed, no finished stage" do
      unsigned = approved_return!(base_fee_cents: 20_000)
      expect_nothing_kept(code: "signature_required_before_filing") { pay(unsigned, close: true) }

      unapproved = return!(form_type: "1120", base_fee_cents: 20_000, signature_status: "signed")
      expect_nothing_kept(code: "tax_review_required") { pay(unapproved, close: true) }

      move(unsigned, "filing", tax_return: { signature_status: "signed" })
      expect_nothing_kept(code: "return_not_filed") { pay(unsigned, close: true) }
      expect(response.parsed_body["error"]).to start_with("No filing is recorded on this return")

      as_tax_staff(organization) { saved(unsigned).update!(filing_status: "rejected") }
      expect_nothing_kept(code: "return_not_filed") { pay(unsigned, close: true) }
      expect(response.parsed_body["error"]).to start_with("The last filing was rejected")

      filed = filed_return!(form_type: "1065", base_fee_cents: 20_000)
      as_tax_staff(organization) { stages.fetch("complete").update!(is_active: false) }
      expect_nothing_kept(code: "no_finished_stage") { pay(filed, close: true) }
      pay(filed)
      expect(response).to have_http_status(:created)
    end

    it "uses the firm's own finished stage, and closes a letter without a filing" do
      as_tax_staff(organization) do
        stages.fetch("complete").update!(is_active: false)
        @own = TaxWorkflowStage.create!(organization: organization, name: "All done", position: 900, is_terminal: true)
      end
      letter = return!(return_type: "notice", form_type: "CP2000", base_fee_cents: 20_000)
      expect(pay(letter, close: true)).to include("closed" => true, "stage" => include("id" => @own.id))
    end

    it "still owing closes too, as any move does, but a waived fee or a linked invoice keeps its refusal" do
      owing = filed_return!(base_fee_cents: 50_000)
      expect(pay(owing, close: true)).to include("closed" => true, "balance_due_cents" => 30_000)

      waived = filed_return!(form_type: "1120", payment_status: "waived")
      expect_nothing_kept(code: "payment_fee_waived") { pay(waived, close: true) }

      billed = filed_return!(form_type: "1065", base_fee_cents: 20_000)
      book = organization.finance_books.find_by!(is_default: true)
      invoice = create(:invoice, :with_line_item, company: nil, organization: organization, finance_book: book, tax_practice_origin: true,
        invoice_billing_profile: create(:invoice_billing_profile, organization: organization, finance_book: book, is_default: true),
        invoice_recipient: create(:invoice_recipient, company: nil, organization: organization, finance_book: book, tax_practice_origin: true))
      as_tax_staff(organization) { TaxReturn.find(billed.id).update!(linked_invoice_id: invoice.id) }
      expect_nothing_kept(code: "payment_on_invoice") { pay(billed, close: true) }
      expect(response.parsed_body["error"]).to eq(
        "This return has an invoice. Record the payment on the invoice, then close the return by moving it to your finished stage."
      )
    end

    it "keeps neither when the move's audit entry can't be written" do
      tax_return = filed_return!(base_fee_cents: 20_000)
      expect_nothing_kept(status: :service_unavailable) do
        no_audit_after(1)
        pay(tax_return, close: true)
        RSpec::Mocks.space.proxy_for(TaxAuditLog).reset
      end
    end
  end

  describe "a client, their return, its fee and the papers to ask for" do
    it "saves them all at once, with the audit, history and email each has on its own" do
      body = start
      expect(response).to have_http_status(:created), response.body
      expect(body).to include("repeated" => false, "client_email" => include("status" => "pending"))
      expect(body.fetch("client")).to include("first_name" => "Mina", "last_name" => "Toves")
      expect(body.fetch("return")).to include("tax_year" => 2026, "form_type" => "1040", "final_fee_cents" => 17_500,
        "portal_visible" => false, "stage" => include("id" => stages.fetch("documents_pending").id))
      expect(body.fetch("document_requests").pluck("label")).to eq([ "W-2", "Photo ID" ])

      entries = tax_audit_entries.last(4)
      expect(entries.map(&:resource_type)).to eq(%w[TaxClient TaxReturn TaxDocumentRequest TaxDocumentRequest])
      expect(entries.map(&:tax_client_id).uniq).to eq([ body.dig("client", "id") ])
      expect(entries.map { |entry| entry.metadata.to_json }.join).not_to match(/Mina|Toves|0199|17500|Photo ID/)
      event = as_tax_staff(organization) { TaxReturnWorkflowEvent.where(tax_return_id: body.dig("return", "id")).sole }
      expect(event).to have_attributes(event_type: "return_created", actor_user_id: preparer.id)
      expect(event.metadata.to_json).not_to match(/Mina|0199/)
      expect(enqueued_jobs.pluck("job_class")).to include("TaxStageNoticeDeliveryJob")
    end

    it "starts a return for a client the firm has, with no fee and no papers" do
      expect { start(client: nil, tax_client_id: client.id, tax_return: { tax_year: 2026 }, requests: []) }
        .not_to(change { as_tax_staff(organization) { [ TaxClient.count, TaxPracticeNotification.count ] } })
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body).to include("client" => include("id" => client.id), "document_requests" => [], "client_email" => nil)
    end

    it "offers back a client with the same name or phone, and needs a yes about exactly those" do
      expect_nothing_kept(code: "tax_client_exists", status: :conflict) do
        start(client: { first_name: " rosa ", last_name: "DEMO" }, requests: [])
      end
      expect(response.parsed_body).to include("error" => "We already have a Rosa Demo.",
        "matches" => [ include("id" => client.id, "client_type" => "individual", "phone" => "(671) 555-0143", "archived" => false) ])
      expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 409,
        metadata: include("matched_client_ids" => [ client.id ]))

      [ "555-0143", "+1 671 555 0143", "6715550143" ].each do |phone|
        expect_nothing_kept(code: "tax_client_exists", status: :conflict) { start(client: { first_name: "Ana", last_name: "Else", phone: phone }) }
      end
      expect(response.parsed_body["error"]).to eq("We already have Rosa Demo with the same phone or business.")

      second = client!(first_name: "Rosa", last_name: "Demo")
      start(client: { first_name: "Rosa", last_name: "Demo" }, confirmed_client_ids: [ client.id ])
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("matches").pluck("id")).to eq([ second.id ])
      start(client: { first_name: "Rosa", last_name: "Demo" }, confirmed_client_ids: [ client.id, second.id ])
      expect(response).to have_http_status(:created), response.body
    end

    it "doesn't offer another firm's client, a different area code, or the firm's own internal client" do
      client!(other_org, first_name: "Mina", last_name: "Toves", phone: "671-555-0199")
      client!(first_name: "Cely", last_name: "Else", phone: "808-555-0199")
      as_tax_staff(organization) { TaxClient.ensure_internal!(organization) }
      start
      expect(response).to have_http_status(:created), response.body
      start(client: { client_type: "business", business_name: "Internal firm work" }, requests: "")
      expect(response).to have_http_status(:created), response.body
    end

    it "makes one client and one return for a repeated request, and says so when the details changed" do
      key = SecureRandom.hex(16)
      first = start(request_key: key)
      count = kept
      again = start(request_key: key)
      expect(response).to have_http_status(:ok), response.body
      expect(again).to include("repeated" => true, "return" => include("id" => first.dig("return", "id")))
      expect(again.fetch("document_requests").size).to eq(2)
      expect(kept).to eq(count)

      changed = start(request_key: key, tax_return: { tax_year: 2026, base_fee_cents: 99 })
      expect(response).to have_http_status(:conflict)
      expect(changed).to include("code" => "start_already_saved", "return" => include("id" => first.dig("return", "id")))
      expect(kept).to eq(count)
    end

    it "never answers one person's request with what another person started" do
      key = SecureRandom.hex(16)
      first = start(request_key: key)
      other = start(request_key: key, user: reviewer, client: { first_name: "Cely", last_name: "Else" }, requests: [])
      expect(response).to have_http_status(:created), response.body
      expect(other.dig("return", "id")).not_to eq(first.dig("return", "id"))
      expect(other).to include("repeated" => false, "client" => include("last_name" => "Else"))

      tax_workspace_on!(other_org)
      elsewhere = start(request_key: key, user: staff("outsider", org: other_org), tax_return: { tax_year: 2026 }, requests: [])
      expect(response).to have_http_status(:created), response.body
      expect(elsewhere.fetch("repeated")).to be(false)
      expect(start(request_key: key)).to include("repeated" => true, "return" => include("id" => first.dig("return", "id")))
    end

    it "keeps nothing when any part is refused" do
      archived = client!(first_name: "Old", last_name: "Client").tap { |row| as_tax_staff(organization) { TaxClient.find(row.id).archive!(preparer) } }
      base = { tax_year: 2026, form_type: "1040" }
      {
        "tax_client_invalid" => { client: { first_name: "Mina", last_name: "" } },
        "payroll_link_requires_consent" => { client: { first_name: "Mina", last_name: "Toves", linked_company_id: company.id } },
        "tax_client_required" => { client: nil },
        "tax_client_archived" => { client: nil, tax_client_id: archived.id },
        "request_key_invalid" => { request_key: "1" },
        "tax_return_required" => { tax_return: nil },
        "tax_review_required" => { tax_return: base.merge(tax_workflow_stage_id: stages.fetch("ready_to_sign").id) },
        "signature_required_before_filing" => { tax_return: base.merge(tax_workflow_stage_id: stages.fetch("filing").id) },
        "tax_return_invalid" => { tax_return: base.merge(signature_status: "signed", filing_status: "filed_drt", filed_at: 3.days.from_now.iso8601) },
        "needed_by_invalid" => { requests: [ { label: "W-2", needed_by: "soon" } ] },
        "document_request_invalid" => { requests: [ { label: "W-2" }, { label: " " } ] },
        "document_request_repeated" => { requests: [ { label: "W-2" }, { label: "w-2" } ] }
      }.each do |code, params|
        expect_nothing_kept(code: code) { start(**params) }
        expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 422), code
      end

      # The fee rules are the return's own.
      expect_nothing_kept(code: "tax_return_invalid") { start(tax_return: base.merge(base_fee_cents: 100, discount_amount_cents: 50)) }
      as_tax_staff(organization) { stages.fetch("documents_pending").update!(is_active: false) }
      expect_nothing_kept(code: "tax_return_invalid") { start }
      expect(enqueued_jobs.pluck("job_class")).not_to include("TaxStageNoticeDeliveryJob")
    end

    it "refuses a second return of the same kind for a client the firm has" do
      return!(stage: "in_preparation")
      expect_nothing_kept(code: "tax_return_duplicate") { start(client: nil, tax_client_id: client.id) }
      expect(response.parsed_body["errors"]).to eq([ "Tax year already has a return of this type and form for the client" ])
    end

    it "keeps nothing when the last step fails: the audit entry of the last paper" do
      expect_nothing_kept(status: :service_unavailable) do
        no_audit_after(3)
        start
        RSpec::Mocks.space.proxy_for(TaxAuditLog).reset
      end
      expect(enqueued_jobs.pluck("job_class")).not_to include("TaxStageNoticeDeliveryJob")
    end

    it "refuses another firm's client, stage, staff person and service type" do
      foreign_client = client!(other_org, first_name: "Hidden", last_name: "Person")
      foreign_stage, foreign_type = as_tax_staff(other_org) do
        [ TaxWorkflowStage.seed_defaults!(other_org).first, PracticeServiceType.create!(organization: other_org, name: "Hidden work") ]
      end
      outsider = staff("outsider", org: other_org)

      expect_nothing_kept(status: :not_found) { start(client: nil, tax_client_id: foreign_client.id) }
      expect(response.body).not_to include("Hidden")
      [ { tax_workflow_stage_id: foreign_stage.id }, { assigned_to_id: outsider.id }, { reviewed_by_id: outsider.id } ].each do |ids|
        expect_nothing_kept(code: "tax_return_invalid") { start(tax_return: { tax_year: 2026 }.merge(ids)) }
      end
      expect_nothing_kept(code: "service_types_not_accepted") { start(service_type_ids: [ foreign_type.id ]) }
    end
  end

  describe "two people on one return" do
    def shown(tax_return, user: preparer)
      get "#{returns_path}/#{tax_return.id}", headers: tax_sign_in(user)
      body = response.parsed_body.fetch("return")
      body.slice("signature_status", "signed_at", "filing_status", "filed_at", "drt_confirmation", "irs_confirmation")
          .merge("stage_id" => body.dig("stage", "id"))
    end

    it "refuses a move that would undo what somebody else saved, says what changed, and sends the return as it is" do
      tax_return = approved_return!
      seen = shown(tax_return)
      move(tax_return, "ready_for_pickup", skip_client_email: true, tax_return: { signature_status: "signed",
        signed_at: today.iso8601, filing_status: "filed_drt", filed_at: today.iso8601 })

      expect_nothing_kept(code: "return_changed", status: :conflict) do
        move(tax_return, "filing", expected: seen, tax_return: { signature_status: "waived" })
      end
      expect(response.parsed_body).to include("error" => "Someone else changed this return while you had this open.",
        "changed_fields" => %w[tax_workflow_stage_id signature_status],
        "return" => include("signature_status" => "signed", "stage" => include("id" => stages.fetch("ready_for_pickup").id)))
      expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 409)
      expect(tax_audit_entries.last.metadata).to include("code" => "return_changed",
        "changed_fields" => %w[tax_workflow_stage_id signature_status])
    end

    it "saves when nothing changed, and answers the same request again after a lost reply" do
      tax_return = approved_return!
      seen = shown(tax_return)
      request = { expected: seen, tax_return: { signature_status: "signed", signed_at: today.iso8601 } }
      move(tax_return, "filing", **request)
      expect(response).to have_http_status(:ok), response.body
      before = kept
      move(tax_return, "filing", **request)
      expect(response).to have_http_status(:ok), response.body
      expect(kept).to eq(before)
      expect(tax_audit_entries.last.metadata).to include("already_in_stage" => true)

      # A date that is already there is the same date.
      move(tax_return, "ready_for_pickup", expected: shown(tax_return), tax_return: { signed_at: today.iso8601,
        filing_status: "filed_drt", filed_at: today.iso8601 })
      expect(response).to have_http_status(:ok), response.body
    end

    it "takes the same request again when what was typed is tidied as it's saved" do
      tax_return = approved_return!
      seen = shown(tax_return)
      2.times do
        move(tax_return, "ready_for_pickup", skip_client_email: true, expected: seen,
          tax_return: { signature_status: "signed", filing_status: "filed_drt", drt_confirmation: "DRT  0042 " })
        expect(response).to have_http_status(:ok), response.body
      end
      expect(saved(tax_return).drt_confirmation).to eq("DRT 0042")
      expect(history(tax_return).count("filing_updated")).to eq(1)
    end

    it "takes a cleared number again, sent as nothing or as spaces" do
      tax_return = approved_return!
      move(tax_return, "ready_for_pickup", skip_client_email: true,
        tax_return: { signature_status: "signed", filing_status: "filed_drt", drt_confirmation: "DRT-1", irs_confirmation: "IRS-1" })
      seen = shown(tax_return)
      2.times do
        patch "#{returns_path}/#{tax_return.id}", headers: tax_sign_in(preparer), as: :json,
          params: { expected: seen, tax_return: { drt_confirmation: "", irs_confirmation: "  " } }
        expect(response).to have_http_status(:ok), response.body
      end
      expect(saved(tax_return)).to have_attributes(drt_confirmation: nil, irs_confirmation: nil)
    end

    it "compares times as instants, however they're written" do
      tax_return = approved_return!
      filed_at = Time.utc(2026, 12, 1, 3, 30, 15, 250_000)
      as_tax_staff(organization) { TaxReturn.find(tax_return.id).update!(signature_status: "signed", filing_status: "filed_drt", filed_at: filed_at) }
      path = "#{returns_path}/#{tax_return.id}"
      seen = shown(tax_return)
      [ [ "2026-12-01T13:30:15+10:00", "2026-12-02T00:00:00Z" ], [ "2026-12-02T00:00:00.000Z", "2026-12-03T00:00:00Z" ] ].each do |known, next_day|
        patch path, headers: tax_sign_in(preparer), as: :json, params: { expected: seen.merge("filed_at" => known), tax_return: { filed_at: next_day } }
        expect(response).to have_http_status(:ok), response.body
      end
      [ "2026-12-01T13:30:15+10:00", "not a time", nil ].each do |known|
        expect_nothing_kept(code: "return_changed", status: :conflict) do
          patch path, headers: tax_sign_in(preparer), as: :json, params: { expected: seen.merge("filed_at" => known), tax_return: { filed_at: "2026-12-04T00:00:00Z" } }
        end
      end
    end

    it "guards a save without a move the same way, and only for what it would change" do
      tax_return = return!
      seen = shown(tax_return)
      as_tax_staff(organization) { TaxReturn.find(tax_return.id).update!(signature_status: "signed", priority: "high") }
      path = "#{returns_path}/#{tax_return.id}"
      expect_nothing_kept(code: "return_changed", status: :conflict) do
        patch path, headers: tax_sign_in(preparer), as: :json, params: { expected: seen, tax_return: { signature_status: "waived" } }
      end
      patch path, headers: tax_sign_in(preparer), as: :json, params: { expected: seen, tax_return: { drt_confirmation: "DRT-2" } }
      expect(response).to have_http_status(:ok), response.body
      patch path, headers: tax_sign_in(preparer), as: :json, params: { tax_return: { signature_status: "waived" } }
      expect(response).to have_http_status(:ok), response.body
    end

    it "never takes a payment twice when somebody else just took it" do
      tax_return = filed_return!(base_fee_cents: 20_000)
      pay(tax_return, amount_cents: 15_000, expected_balance_cents: 20_000)
      expect(response).to have_http_status(:created), response.body
      expect_nothing_kept(code: "payment_balance_changed") { pay(tax_return, amount_cents: 20_000, expected_balance_cents: 20_000, close: true) }
      expect(response.parsed_body["error"]).to eq("What’s owed changed while you had this open: it’s $50.00 now.")

      key = SecureRandom.hex(16)
      pay(tax_return, amount_cents: 5_000, key: key, expected_balance_cents: 5_000, close: true)
      expect(response.parsed_body).to include("closed" => true)
      before = kept
      pay(tax_return, amount_cents: 5_000, key: key, expected_balance_cents: 5_000, close: true)
      expect(response).to have_http_status(:ok), response.body
      expect(kept).to eq(before)
    end
  end

  describe "a page that reads itself again" do
    def read_again(tax_return, user: preparer, **params)
      get "#{returns_path}/#{tax_return.id}", headers: tax_sign_in(user), params: { refresh: true }.merge(params)
      response.parsed_body
    end

    it "sends no facts and logs nothing while nothing changed, and the whole return once something did" do
      tax_return = return!
      get "#{returns_path}/#{tax_return.id}", headers: tax_sign_in(preparer)
      opened = response.parsed_body.fetch("return")
      entries = tax_audit_entries.count
      expect(read_again(tax_return, known_version: opened.fetch("version"))).to eq("unchanged" => true)
      expect(tax_audit_entries.count).to eq(entries)

      as_tax_staff(organization) { TaxReturn.find(tax_return.id).update!(priority: "urgent") }
      body = read_again(tax_return, known_version: opened.fetch("version"))
      expect(body.fetch("return")).to include("priority" => "urgent", "papers_version" => opened.fetch("papers_version"))
      expect(body.dig("return", "version")).not_to eq(opened.fetch("version"))
      expect(tax_audit_entries.count).to eq(entries + 1)
      expect(tax_audit_entries.last).to have_attributes(event_category: "read", outcome: "success")
      expect(tax_audit_entries.last.metadata).to include("refresh" => true)
    end

    it "notices a paper somebody asked for" do
      tax_return = return!
      get "#{returns_path}/#{tax_return.id}", headers: tax_sign_in(preparer)
      opened = response.parsed_body.fetch("return")
      send_json("#{returns_path}/#{tax_return.id}/document_requests", requests: [ { label: "Form 1098", category: "other" } ])
      expect(response).to have_http_status(:created), response.body
      expect(read_again(tax_return, known_version: opened.fetch("version")).fetch("return").fetch("papers_version"))
        .not_to eq(opened.fetch("papers_version"))
    end

    it "notices a virus check that finished later than its own time says" do
      tax_return = return!
      first, second = as_tax_staff(organization) do
        %w[w2.pdf interest.pdf].map do |filename|
          TaxReturnDocument.create!(organization: organization, tax_return: tax_return, tax_client: client, category: "w2",
            filename: filename, content_type: "application/pdf", byte_size: 10, checksum_sha256: "a" * 64, scan_status: "pending",
            quarantine_key: TaxDocumentStorage.key_for(TaxDocumentStorage::QUARANTINE_PREFIX, organization_id: organization.id,
              tax_return_id: tax_return.id, filename: filename))
        end
      end
      checked = lambda do |document, at|
        TenantScope.as_tax_system(reason: "Settle a spec Tax document", actor: "spec") do
          TaxReturnDocument.where(id: document.id).update_all(updated_at: at)
        end
      end
      checked.call(second, 1.minute.from_now)
      opened = read_again(tax_return).fetch("return")
      checked.call(first, 30.seconds.from_now)
      expect(read_again(tax_return, known_version: opened.fetch("version")).fetch("return").fetch("papers_version"))
        .not_to eq(opened.fetch("papers_version"))
    end

    it "still logs a read that isn't a refresh, or that has no version to compare" do
      tax_return = return!
      version = read_again(tax_return).dig("return", "version")
      expect(tax_audit_entries.last.metadata).to include("refresh" => true)
      get "#{returns_path}/#{tax_return.id}", headers: tax_sign_in(preparer), params: { known_version: version }
      expect(response.parsed_body).to have_key("return")
      expect(tax_audit_entries.last.metadata).not_to have_key("refresh")
    end

    it "marks the cards it reads again too" do
      tax_return = return!
      %w[events documents document_requests payments client_emails].each do |card|
        entries = tax_audit_entries.count
        get "#{returns_path}/#{tax_return.id}/#{card}", headers: tax_sign_in(preparer), params: { refresh: true }
        expect(response).to have_http_status(:ok), "#{card}: #{response.body}"
        expect(tax_audit_entries.count).to eq(entries + 1), card
        expect(tax_audit_entries.last.metadata).to include("refresh" => true), card
        get "#{returns_path}/#{tax_return.id}/#{card}", headers: tax_sign_in(preparer)
        expect(tax_audit_entries.last.metadata).not_to have_key("refresh"), card
      end
    end

    it "answers only this firm's Tax staff with a grant, and logs each refusal" do
      tax_return = return!
      tax_workspace_on!(other_org)
      version = read_again(tax_return).dig("return", "version")
      revoked = staff("refresh_revoked")
      TenantScope.as_system(reason: "Spec revoke") do
        TaxStaffAccessGrant.find_by!(user: revoked).update!(status: "revoked", revoked_at: Time.current, revoked_by: preparer)
      end
      payroll_only = create(:user, organization: organization, company: company, role: :admin, clerk_id: "user_refresh_payroll")
      portal_client = create(:user, organization: organization, company: company, role: :client, clerk_id: "user_refresh_client")

      expect(read_again(tax_return, user: staff("refresh_outsider", org: other_org), known_version: version)).not_to have_key("unchanged")
      expect(response).to have_http_status(:not_found)
      [ payroll_only, portal_client, revoked ].each do |user|
        expect(read_again(tax_return, user: user, known_version: version)).not_to have_key("unchanged")
        expect(response).to have_http_status(:forbidden), user.clerk_id
      end
      get "#{returns_path}/#{tax_return.id}", params: { refresh: true, known_version: version }
      expect(response).to have_http_status(:unauthorized)
    end
  end

  it "lets in only this firm's Tax staff with a grant" do
    tax_return = filed_return!(base_fee_cents: 20_000)
    tax_workspace_on!(other_org)
    outsider = staff("outsider", org: other_org)
    payroll_only = create(:user, organization: organization, company: company, role: :admin, clerk_id: "user_joined_payroll")
    portal_client = create(:user, organization: organization, company: company, role: :client, clerk_id: "user_joined_client")
    tax_client = create(:user, organization: organization, company: nil, role: :tax_client, clerk_id: "user_joined_tax_client")
    revoked = staff("revoked")
    TenantScope.as_system(reason: "Spec revoke") do
      TaxStaffAccessGrant.find_by!(user: revoked).update!(status: "revoked", revoked_at: Time.current, revoked_by: preparer)
    end
    calls = {
      "#{returns_path}/#{tax_return.id}/transition" => { tax_workflow_stage_id: stages.fetch("filing").id, tax_return: { signature_status: "waived" } },
      "#{returns_path}/#{tax_return.id}/payments" => { close: true, payment: { amount_cents: 100, received_on: today.iso8601,
        payment_method: "cash", request_key: SecureRandom.hex(16) } },
      start_path => { request_key: SecureRandom.hex(16), tax_client_id: client.id, tax_return: { tax_year: 2025 } }
    }
    before = kept
    calls.each do |path, params|
      post path, headers: tax_sign_in(outsider), as: :json, params: params
      expect(response).to have_http_status(:not_found), path
      post path, headers: tax_sign_in(outsider).merge("X-Organization-Id" => organization.id.to_s), as: :json, params: params
      expect(response).to have_http_status(:forbidden), path
      [ payroll_only, portal_client, tax_client, revoked ].each do |user|
        post path, headers: tax_sign_in(user), as: :json, params: params
        expect(response).to have_http_status(:forbidden), "#{path} #{user.clerk_id}"
      end
      post path, as: :json, params: params
      expect(response).to have_http_status(:unauthorized), path
    end
    expect(kept).to eq(before)
  end
end
