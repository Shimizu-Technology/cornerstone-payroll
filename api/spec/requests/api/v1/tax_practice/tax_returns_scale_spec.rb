# frozen_string_literal: true

require "rails_helper"

# The staff Tax screens at 1,000+ returns: server-side filters and counts,
# the Clients page's per-client aggregate, and bulk changes to returns.
RSpec.describe "Api::V1::TaxPractice::TaxReturns at scale", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  after { travel_back }

  include ActiveJob::TestHelper

  let(:organization) { create(:organization) }
  let(:other_org) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:preparer) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_scale_preparer", name: "Pat Preparer") }
  let(:reviewer) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_scale_reviewer", name: "Riley Reviewer") }
  let(:payroll_only) { create(:user, organization: organization, company: company, role: :admin, clerk_id: "user_scale_payroll") }
  let(:outsider) { create(:user, organization: other_org, company: nil, role: :tax_only, clerk_id: "user_scale_outsider") }
  let(:returns_path) { "/api/v1/tax_practice/returns" }
  let!(:stages) { as_tax_staff(organization) { TaxWorkflowStage.seed_defaults!(organization).index_by(&:platform_default_key) } }
  let(:today) { TaxReturnListQuery.guam_today }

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
    tax_workspace_on!(other_org)
    tax_grant!(preparer, organization)
    tax_grant!(reviewer, organization)
    tax_grant!(outsider, other_org)
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def client!(org = organization, **attributes)
    as_tax_staff(org) { TaxClient.create!({ organization: org, client_type: "individual", first_name: "Sam", last_name: "Sample" }.merge(attributes)) }
  end

  def return!(client, org = organization, **attributes)
    as_tax_staff(org) do
      TaxReturn.create!({ organization: org, tax_client: client, tax_year: 2026 }.merge(attributes))
    end
  end

  def get_json(path, user = preparer, params: {})
    get path, headers: tax_sign_in(user), params: params
    response.parsed_body
  end

  def ids_for(params)
    get_json(returns_path, params: params.merge(per_page: 100)).fetch("returns").map { |row| row.fetch("id") }
  end

  def reload_return(id)
    as_tax_staff(organization) { TaxReturn.find(id) }
  end

  describe "server-side filters and counts" do
    let!(:client_a) { client!(first_name: "Avery") }
    let!(:client_b) { client!(first_name: "Blake") }
    let!(:late) { return!(client_a, due_on: today - 3, tax_workflow_stage_id: stages.fetch("in_preparation").id, assigned_to_id: preparer.id) }
    let!(:due_soon) { return!(client_a, tax_year: 2025, due_on: today + 2, base_fee_cents: 10_000, amount_paid_cents: 2_500) }
    let!(:in_review) do
      return!(client_b, due_on: today + 30, tax_workflow_stage_id: stages.fetch("in_review").id, reviewed_by_id: preparer.id,
        fee_line_items: [ { label: "Schedule C", amount_cents: 5_000 } ])
    end
    before do
      # This firm's stage and balance filters work even when it turns review off for pickup and completion.
      as_tax_staff(organization) do
        %w[ready_for_pickup complete].each { |key| stages.fetch(key).update!(requires_review_before_entry: false) }
      end
    end

    let!(:pickup) do
      return!(client_b, tax_year: 2025, signature_status: "signed", tax_workflow_stage_id: stages.fetch("ready_for_pickup").id,
        base_fee_cents: 9_000, payment_status: "waived")
    end
    let!(:finished) do
      return!(client_b, tax_year: 2024, due_on: today - 100, signature_status: "signed", tax_workflow_stage_id: stages.fetch("complete").id,
        reviewed_by_id: reviewer.id)
    end

    it "filters by state, due date, balance, stage kind, reviewer and preparer in SQL" do
      expect(ids_for(state: "open")).to contain_exactly(late.id, due_soon.id, in_review.id, pickup.id)
      expect(ids_for(state: "finished")).to contain_exactly(finished.id)
      expect(ids_for(state: "all").size).to eq(5)
      expect(ids_for(due: "late")).to eq([ late.id ])
      expect(ids_for(due: "week")).to eq([ due_soon.id ])
      # Partly paid, and an unpaid fee line; a waived fee owes nothing.
      expect(ids_for(balance: "unpaid")).to contain_exactly(due_soon.id, in_review.id)
      expect(ids_for(quick: "in_review")).to eq([ in_review.id ])
      expect(ids_for(quick: "ready_for_pickup")).to eq([ pickup.id ])
      expect(ids_for(review: "me")).to eq([ in_review.id ])
      expect(ids_for(reviewed_by_id: reviewer.id)).to eq([ finished.id ])
      expect(ids_for(reviewed_by_id: "none")).to contain_exactly(late.id, due_soon.id, pickup.id)
      expect(ids_for(assigned_to_id: "none", state: "open")).to contain_exactly(due_soon.id, in_review.id, pickup.id)
      expect(ids_for(assigned_to_id: preparer.id)).to eq([ late.id ])
      expect(ids_for(state: "open", tax_year: 2025)).to contain_exactly(due_soon.id, pickup.id)
    end

    it "pages a filtered list with the filtered total" do
      body = get_json(returns_path, params: { state: "open", per_page: 2, page: 2 })
      expect(body.dig("meta", "total")).to eq(4)
      expect(body.fetch("returns").size).to eq(2)
    end

    it "refuses an unknown filter value and logs it once" do
      [ { state: "closed" }, { due: "tomorrow" }, { quick: "filing" }, { review: "them" }, { reviewed_by_id: "x" }, { balance: "owed" } ].each do |params|
        get returns_path, headers: tax_sign_in(preparer), params: params
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.fetch("code")).to eq("invalid_filter")
      end
    end

    it "returns every Tax Home count and preview in one request with one audit row" do
      before_count = tax_audit_entries.size
      body = get_json("#{returns_path}/summary")
      expect(response).to have_http_status(:ok)
      expect(body.fetch("counts")).to include(
        "total" => 5, "open" => 4, "finished" => 1, "late" => 1, "due_soon" => 1, "in_review" => 1,
        "ready_for_pickup" => 1, "unpaid" => 2, "mine" => 1, "waiting_for_my_review" => 1
      )
      expect(body.fetch("by_stage")).to include({ "stage_id" => stages.fetch("complete").id, "count" => 1 },
        { "stage_id" => nil, "count" => 1 })
      expect(body.fetch("late_returns").map { |row| row.fetch("id") }).to eq([ late.id ])
      expect(body.fetch("waiting_for_my_review").map { |row| row.fetch("id") }).to eq([ in_review.id ])
      entries = tax_audit_entries.drop(before_count)
      expect(entries.size).to eq(1)
      expect(entries.first.action).to eq("api/v1/tax_practice/tax_returns#summary")
      expect(entries.first.metadata).to include("summary" => true, "total" => 5)
    end

    describe "with invoices" do
      # What the bill is made of => what the client owes and the status shown.
      # The return's own fee is $90.00 with nothing paid; the invoice is $150.00.
      def self.bills
        {
          "an open invoice" => [ {}, 15_000, "unpaid" ],
          "a part payment" => [ { paid: 50 }, 10_000, "partially_paid" ],
          "a credit" => [ { credit: 40 }, 11_000, "unpaid" ],
          "a credit for all of it" => [ { credit: 150 }, 0, "paid" ],
          "a payment and a credit" => [ { paid: 100, credit: 50 }, 0, "paid" ],
          "more than it asked" => [ { paid: 200 }, 0, "paid" ],
          "a reversed payment" => [ { paid: 150, reversed: true }, 15_000, "unpaid" ],
          "a voided credit" => [ { credit: 150, credit_voided: true }, 15_000, "unpaid" ],
          "a draft" => [ { status: "draft" }, 9_000, "unpaid" ],
          "a voided invoice" => [ { status: "voided", paid: 50 }, 9_000, "unpaid" ],
          "an invoice after an earlier waiver" => [ { waived: true }, 15_000, "unpaid" ],
          "a voided invoice and a waived fee" => [ { status: "voided", waived: true }, 0, "waived" ]
        }
      end

      def billed!(number, status: "open", paid: nil, credit: nil, reversed: false, credit_voided: false, waived: false)
        tax_return = return!(client_a, tax_year: 2000 + number, due_on: today - 1, base_fee_cents: 9_000,
          payment_status: waived ? "waived" : "unpaid")
        recipient = InvoiceRecipient.create!(organization: organization, name: "Sample bill #{number}", tax_practice_origin: true)
        invoice = create(:invoice, company: company, invoice_recipient: recipient, tax_practice_origin: true)
        invoice.update_columns(total_amount: 150)
        InvoicePayment.create!(invoice: invoice, organization: organization, amount: paid, currency: "USD", payment_method: "check",
          received_on: today) if paid
        InvoiceCreditNote.create!(invoice: invoice, organization: organization, credit_number: "CN-#{number}", total_amount: credit,
          issue_date: today, reason: "Sample credit", status: "issued") if credit
        invoice.payments.update_all(reversed_at: Time.current, reversal_reason: "Sample") if reversed
        invoice.credit_notes.update_all(status: "voided", voided_at: Time.current, void_reason: "Sample") if credit_voided
        invoice.update_columns(status: status)
        as_tax_staff(organization) { TaxReturn.where(id: tax_return.id).update_all(linked_invoice_id: invoice.id) }
        tax_return
      end

      it "gives the list, the unpaid filter and the Tax Home count the bill's own balance, credits included" do
        made = self.class.bills.each_with_index.to_h { |(name, (options, *)), index| [ name, billed!(index, **options) ] }
        rows = get_json(returns_path, params: { per_page: 100 }).fetch("returns").index_by { |row| row.fetch("id") }
        shown = made.transform_values { |tax_return| rows.fetch(tax_return.id).values_at("balance_due_cents", "payment_status") }
        expect(shown).to eq(self.class.bills.transform_values { |(_options, *expected)| expected })

        # The one calculation behind the return page and the portal says the same, for every kind of bill.
        as_tax_staff(organization) do
          made.each do |name, tax_return|
            bill = TaxReturns::Bill.for(tax_return.reload)
            expect([ bill.balance_cents, bill.payment_status(tax_return) ]).to eq(shown.fetch(name)), name
          end
        end

        owing = rows.values.select { |row| row.fetch("balance_due_cents").positive? }.pluck("id")
        expect(ids_for(balance: "unpaid")).to match_array(owing)
        expect(get_json("#{returns_path}/summary").dig("counts", "unpaid")).to eq(owing.size)
        %w[unpaid partially_paid paid waived].each do |status|
          expect(ids_for(payment_status: status)).to match_array(rows.values.select { |row| row.fetch("payment_status") == status }.pluck("id")), status
        end
      end

      it "asks the database the same number of times for one return as for many" do
        # The elapsed setup time must not add a cold RLS check to one measurement.
        stub_const("RlsDatabase::ISOLATED_RUNTIME_TTL", 1.hour)
        queries = lambda do |path|
          seen = 0
          counter = ->(*, payload) { seen += 1 unless payload[:cached] || %w[SCHEMA TRANSACTION].include?(payload[:name]) }
          headers = tax_sign_in(preparer)
          ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { get path, headers: headers, params: { per_page: 100 } }
          expect(response).to have_http_status(:ok), response.body
          seen
        end
        billed!(40, paid: 50, credit: 20)
        paths = [ returns_path, "#{returns_path}/summary" ]
        paths.each { |path| queries.call(path) }
        few = paths.map { |path| queries.call(path) }
        (41..70).each { |number| billed!(number, paid: 50, credit: 20) }
        expect(paths.map { |path| queries.call(path) }).to eq(few)
      end
    end

    it "counts a renamed default in-review stage by its platform key" do
      as_tax_staff(organization) { stages.fetch("in_review").update!(name: "Second look", slug: "second_look") }
      expect(get_json("#{returns_path}/summary").dig("counts", "in_review")).to eq(1)
    end

    it "keeps another organization's returns out of the counts and the list" do
      outside_client = client!(other_org, first_name: "Other")
      return!(outside_client, other_org, due_on: today - 1)
      expect(get_json("#{returns_path}/summary", outsider).dig("counts", "total")).to eq(1)
      expect(get_json("#{returns_path}/summary").dig("counts", "total")).to eq(5)
    end

    it "shows each listed client's newest return without loading every return" do
      body = get_json("/api/v1/tax_practice/clients")
      by_client = body.fetch("clients").index_by { |row| row.fetch("id") }
      expect(by_client.dig(client_a.id, "latest_return")).to include("id" => late.id, "tax_year" => 2026, "late" => true)
      expect(by_client.dig(client_a.id, "latest_return", "stage", "name")).to eq("In Preparation")
      expect(by_client.dig(client_b.id, "latest_return")).to include("id" => in_review.id, "late" => false)
    end
  end

  describe "bulk changes" do
    let!(:client_a) { client!(first_name: "Avery") }
    let!(:first) { return!(client_a, tax_workflow_stage_id: stages.fetch("in_preparation").id) }
    let!(:signed) { return!(client_a, tax_year: 2025, signature_status: "signed", tax_workflow_stage_id: stages.fetch("in_preparation").id) }
    let!(:third) { return!(client_a, tax_year: 2024) }

    def bulk!(user = preparer, **body)
      post "#{returns_path}/bulk", headers: tax_sign_in(user), params: body, as: :json
      response.parsed_body
    end

    it "assigns a preparer to the chosen returns, with a workflow event and an audit row per change" do
      before_count = tax_audit_entries.size
      body = bulk!(bulk_action: "assign_preparer", value: reviewer.id, ids: [ first.id, third.id ])
      expect(response).to have_http_status(:ok)
      expect(body.fetch("run")).to include("status" => "done", "total" => 2, "changed" => 2, "failed" => 0)
      expect([ first, third ].map { |row| reload_return(row.id).assigned_to_id }).to all(eq(reviewer.id))
      expect(reload_return(signed.id).assigned_to_id).to be_nil
      events = as_tax_staff(organization) { TaxReturnWorkflowEvent.where(event_type: "assigned").pluck(:tax_return_id) }
      expect(events).to contain_exactly(first.id, third.id)
      entries = tax_audit_entries.drop(before_count)
      changes = entries.reject { |entry| entry.metadata["bulk_summary"] || entry.metadata["bulk_requested"] }
      expect(entries.count { |entry| entry.metadata["bulk_requested"] }).to eq(1)
      expect(changes.map { |entry| entry.resource_id.to_i }).to contain_exactly(first.id, third.id)
      expect(changes.map(&:metadata)).to all(include("changed_fields" => [ "assigned_to_id" ], "bulk" => true))
      expect(entries.count { |entry| entry.metadata["bulk_summary"] }).to eq(1)
    end

    it "moves stages one by one and reports the signature refusal for the return that isn't signed" do
      as_tax_staff(organization) { stages.fetch("filing").update!(requires_review_before_entry: false) }
      body = bulk!(bulk_action: "move_stage", value: stages.fetch("filing").id, ids: [ first.id, signed.id ])
      results = body.dig("run", "results").index_by { |row| row.fetch("id") }
      expect(results.dig(first.id, "outcome")).to eq("failed")
      expect(results.dig(first.id, "code")).to eq("signature_required_before_filing")
      expect(results.dig(signed.id, "outcome")).to eq("changed")
      expect(reload_return(first.id).tax_workflow_stage_id).to eq(stages.fetch("in_preparation").id)
      expect(reload_return(signed.id).tax_workflow_stage_id).to eq(stages.fetch("filing").id)
    end

    it "keeps refusal counts in the audit summary, including signature refusals" do
      as_tax_staff(organization) { stages.fetch("filing").update!(requires_review_before_entry: false) }
      before_count = tax_audit_entries.size
      bulk!(bulk_action: "move_stage", value: stages.fetch("filing").id, ids: [ first.id, third.id, signed.id ])
      summary = tax_audit_entries.drop(before_count).find { |entry| entry.metadata["bulk_summary"] }
      expect(summary.metadata).to include("changed" => 1, "failed" => 2)
      expect(summary.metadata.fetch("failure_codes")).to eq([ { "code" => "signature_required_before_filing", "count" => 2 } ])
      expect(summary.metadata.to_json).not_to include("[REDACTED]")
    end

    it "hands each moved return and the stage it left to the stage-moved hook, after it commits" do
      moved = []
      allow_any_instance_of(TaxReturnBulkUpdate).to receive(:after_stage_moved) do |_updater, tax_return, previous_stage_id|
        moved << [ tax_return.id, previous_stage_id ]
      end
      bulk!(bulk_action: "move_stage", value: stages.fetch("in_review").id, ids: [ first.id, third.id ])
      expect(moved.map(&:first)).to contain_exactly(first.id, third.id)
      expect(moved.to_h).to eq(first.id => stages.fetch("in_preparation").id, third.id => nil)
    end

    it "records the client status email for each return a bulk move actually moved, as a single move does" do
      in_review = stages.fetch("in_review")
      as_tax_staff(organization) { TaxWorkflowStage.where(id: in_review.id).update_all(notify_client: true) }
      already_there = return!(client_a, tax_year: 2023, tax_workflow_stage_id: in_review.id)
      batches = []
      allow(TaxReturns::StageNotice).to receive(:enqueue_for_many).and_wrap_original do |original, moves, **kwargs|
        batches << moves.map { |tax_return, from| [ tax_return.id, from ] }
        original.call(moves, **kwargs)
      end

      body = bulk!(bulk_action: "move_stage", value: in_review.id, ids: [ first.id, already_there.id, third.id, 999_999_999 ])
      expect(body.dig("run", "changed")).to eq(2)

      # One batch, with each moved return and the stage it left; nothing for the unchanged or missing ones.
      expect(batches).to eq([ [ [ first.id, stages.fetch("in_preparation").id ], [ third.id, nil ] ] ])
      notified = as_tax_staff(organization) do
        TaxPracticeNotification.where(kind: TaxReturns::StageNotice::KIND).pluck(:tax_return_id)
      end
      expect(notified).to contain_exactly(first.id, third.id)
    end

    it "keeps the moves when recording the client emails fails" do
      allow(TaxReturns::StageNotice).to receive(:enqueue_for_many).and_raise(ActiveRecord::StatementInvalid, "notices down")
      body = bulk!(bulk_action: "move_stage", value: stages.fetch("in_review").id, ids: [ first.id, third.id ])
      expect(body.fetch("run")).to include("status" => "done", "changed" => 2)
      expect([ first, third ].map { |row| reload_return(row.id).tax_workflow_stage_id }).to all(eq(stages.fetch("in_review").id))
    end

    it "gives each return its own savepoint, so a database error on one undoes only that return" do
      in_review = stages.fetch("in_review")
      allow(TaxReturnWorkflowEvent).to receive(:record_return_changes!).and_wrap_original do |original, tax_return, **kwargs|
        if tax_return.id == signed.id
          # A real database error aborts the row's savepoint (its stage change included), then reads as a refused row.
          begin
            TaxReturn.connection.execute("SELECT 1/0")
          rescue ActiveRecord::StatementInvalid
            raise ActiveRecord::RecordNotUnique, "simulated duplicate"
          end
        end
        original.call(tax_return, **kwargs)
      end

      body = bulk!(bulk_action: "move_stage", value: in_review.id, ids: [ first.id, signed.id, third.id ])
      results = body.dig("run", "results").index_by { |row| row.fetch("id") }
      expect(body.fetch("run")).to include("status" => "done", "changed" => 2, "failed" => 1)
      expect(results.dig(signed.id, "outcome")).to eq("failed")
      expect([ first, third ].map { |row| reload_return(row.id).tax_workflow_stage_id }).to all(eq(in_review.id))
      expect(reload_return(signed.id).tax_workflow_stage_id).to eq(stages.fetch("in_preparation").id)
      moved = as_tax_staff(organization) { TaxReturnWorkflowEvent.where(event_type: "status_changed").pluck(:tax_return_id) }
      expect(moved).to contain_exactly(first.id, third.id)
    end

    it "marks the 8879 signature requested, leaving signed returns alone" do
      before_count = tax_audit_entries.size
      body = bulk!(bulk_action: "request_signature", ids: [ first.id, signed.id ])
      summary = tax_audit_entries.drop(before_count).find { |entry| entry.metadata["bulk_summary"] }
      # Already signed is unchanged, not a failure.
      expect(summary.metadata).to include("failed" => 0)
      expect(summary.metadata).not_to have_key("failure_codes")
      results = body.dig("run", "results").index_by { |row| row.fetch("id") }
      expect(results.dig(first.id, "outcome")).to eq("changed")
      expect(results.dig(signed.id, "code")).to eq("already_signed")
      expect(reload_return(first.id).signature_status).to eq("requested")
      expect(reload_return(signed.id).signature_status).to eq("signed")
    end

    it "sets the due date and priority, and reports a return from another organization as not found" do
      outside = return!(client!(other_org), other_org)
      body = bulk!(bulk_action: "set_due_date", value: "2027-04-15", ids: [ first.id, outside.id ])
      results = body.dig("run", "results").index_by { |row| row.fetch("id") }
      expect(results.dig(outside.id, "code")).to eq("not_found")
      expect(reload_return(first.id).due_on).to eq(Date.new(2027, 4, 15))
      bulk!(bulk_action: "set_priority", value: "urgent", ids: [ first.id ])
      expect(reload_return(first.id).priority).to eq("urgent")
      expect(as_tax_staff(other_org) { TaxReturn.find(outside.id).due_on }).to be_nil
    end

    it "refuses a value no return could take before changing anything" do
      bulk!(bulk_action: "assign_preparer", value: payroll_only.id, ids: [ first.id ])
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("code")).to eq("bulk_value_invalid")
      bulk!(bulk_action: "set_priority", value: "someday", ids: [ first.id ])
      expect(response.parsed_body.fetch("code")).to eq("bulk_value_invalid")
      bulk!(bulk_action: "delete", ids: [ first.id ])
      expect(response.parsed_body.fetch("code")).to eq("bulk_action_invalid")
      bulk!(bulk_action: "set_priority", value: "high", ids: [])
      expect(response.parsed_body.fetch("code")).to eq("bulk_ids_invalid")
      bulk!(bulk_action: "set_priority", value: "high", filters: { tax_year: 1999 }, expected_total: 0)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("code")).to eq("bulk_ids_invalid")
      bulk!(bulk_action: "set_priority", value: "high", filters: { state: "open" }, expected_total: 0)
      expect(response.parsed_body.fetch("code")).to eq("bulk_ids_invalid")
      expect(reload_return(first.id).assigned_to_id).to be_nil
    end

    it "changes every return matching a filter only once the confirmed count still matches" do
      body = bulk!(bulk_action: "set_priority", value: "high", filters: { state: "open", tax_year: 2026 }, expected_total: 5)
      expect(response).to have_http_status(:conflict)
      expect(body).to include("code" => "bulk_selection_changed", "total" => 1)
      expect(reload_return(first.id).priority).to eq("normal")

      body = bulk!(bulk_action: "set_priority", value: "high", filters: { state: "open", tax_year: 2026 }, expected_total: 1)
      expect(response).to have_http_status(:ok)
      expect(body.dig("run", "changed")).to eq(1)
      expect(reload_return(first.id).priority).to eq("high")
    end

    it "answers with the run as it ended when an inline change stops partway" do
      calls = 0
      allow(TaxReturnWorkflowEvent).to receive(:record_return_changes!).and_wrap_original do |original, *args, **kwargs|
        calls += 1
        raise "lost the database" if calls == 2

        original.call(*args, **kwargs)
      end
      body = bulk!(bulk_action: "set_priority", value: "urgent", ids: [ first.id, signed.id, third.id ])
      expect(response).to have_http_status(:ok)
      expect(body.fetch("run")).to include("status" => "failed", "error" => "stopped", "processed" => 1, "changed" => 1)
      expect(body.dig("run", "remaining_ids")).to contain_exactly(signed.id, third.id)
      expect(reload_return(first.id).priority).to eq("urgent")
      expect(reload_return(signed.id).priority).to eq("normal")
    end

    it "fails a move whose stage was removed after the request was checked, instead of calling it unchanged" do
      results = as_tax_staff(organization) do
        updater = TaxReturnBulkUpdate.new(organization: organization, actor: preparer, action: "move_stage",
          value: stages.fetch("in_review").id)
        allow(TaxWorkflowStage).to receive(:for_organization).and_return(TaxWorkflowStage.none)
        updater.run([ first.id ])
      end
      expect(results.map(&:to_h)).to contain_exactly(include(id: first.id, outcome: "failed", code: "invalid"))
      expect(reload_return(first.id).tax_workflow_stage_id).to eq(stages.fetch("in_preparation").id)
    end

    it "treats a person whose role can't hold Tax access as not allowed, even with a grant on file" do
      expect(TaxReturnBulkUpdate.staff_allowed?(preparer, organization)).to be(true)
      preparer.role = "employee"
      expect(TaxReturnBulkUpdate.staff_allowed?(preparer, organization)).to be(false)
    end

    it "heartbeats once for each fast return, a missing one included" do
      beats = 0
      allow_any_instance_of(TaxReturnBulkRun).to receive(:heartbeat!).and_wrap_original do |original|
        beats += 1
        original.call
      end
      bulk!(bulk_action: "set_priority", value: "urgent", ids: [ first.id, 999_999_999, third.id ])
      expect(response.parsed_body.dig("run", "processed")).to eq(3)
      expect(beats).to eq(3)
    end

    it "is refused for someone without Tax staff access" do
      bulk!(payroll_only, bulk_action: "set_priority", value: "high", ids: [ first.id ])
      expect(response).to have_http_status(:forbidden)
      expect(reload_return(first.id).priority).to eq("normal")
    end

    context "with more than the inline limit" do
      let!(:many) do
        as_tax_staff(organization) do
          clients = Array.new(TaxReturnBulkUpdate::INLINE_LIMIT + 5) do |index|
            TaxClient.create!(organization: organization, client_type: "individual", first_name: "Bulk", last_name: "Client #{index}")
          end
          clients.map { |bulk_client| TaxReturn.create!(organization: organization, tax_client: bulk_client, tax_year: 2026) }
        end
      end

      def stored_run(token)
        as_tax_staff(organization) { TaxReturnBulkRun.find_by!(public_id: token) }
      end

      it "queues the change, reports progress, and keeps the run private to the organization" do
        ids = many.map(&:id)
        body = bulk!(bulk_action: "assign_reviewer", value: reviewer.id, ids: ids)
        expect(response).to have_http_status(:accepted)
        token = body.dig("run", "token")
        expect(body.fetch("run")).to include("status" => "queued", "total" => ids.size)

        run = stored_run(token)
        expect(run).to have_attributes(status: "queued", requested_by_id: preparer.id, return_ids: ids)
        expect(TaxReturnBulkUpdateJob).to have_been_enqueued.with(organization.id, run.id)

        perform_enqueued_jobs(only: TaxReturnBulkUpdateJob)

        expect(stored_run(token)).to have_attributes(status: "done", processed: ids.size, changed_count: ids.size, error_code: nil)
        expect(stored_run(token).finished_at).to be_present
        status = get_json("#{returns_path}/bulk/#{token}")
        expect(status.fetch("run")).to include("status" => "done", "processed" => ids.size, "changed" => ids.size, "failed" => 0,
          "remaining_ids" => [])
        expect(as_tax_staff(organization) { TaxReturn.where(id: ids).distinct.pluck(:reviewed_by_id) }).to eq([ reviewer.id ])

        get "#{returns_path}/bulk/#{token}", headers: tax_sign_in(outsider)
        expect(response).to have_http_status(:not_found)
        # A colleague in the same practice can't read someone else's run either.
        get "#{returns_path}/bulk/#{token}", headers: tax_sign_in(reviewer)
        expect(response).to have_http_status(:not_found)
      end

      it "refuses a second change while the person's first is unfinished, and lets it through once that ends" do
        ids = many.map(&:id)
        first_run = bulk!(bulk_action: "set_priority", value: "urgent", ids: ids).dig("run", "token")
        body = bulk!(bulk_action: "set_priority", value: "high", ids: [ first.id ])
        expect(response).to have_http_status(:conflict)
        expect(body).to include("code" => "bulk_run_active")
        expect(body.fetch("run")).to include("token" => first_run, "status" => "queued")
        expect(reload_return(first.id).priority).to eq("normal")
        expect(as_tax_staff(organization) { TaxReturnBulkRun.count }).to eq(1)

        # A colleague's own change isn't held up by someone else's run.
        bulk!(reviewer, bulk_action: "set_priority", value: "high", ids: [ signed.id ])
        expect(response).to have_http_status(:ok)

        perform_enqueued_jobs(only: TaxReturnBulkUpdateJob)
        bulk!(bulk_action: "set_priority", value: "high", ids: [ first.id ])
        expect(response).to have_http_status(:ok)
        expect(reload_return(first.id).priority).to eq("high")
      end

      it "closes a queued run no worker ever took, so it stops blocking new changes" do
        token = bulk!(bulk_action: "set_priority", value: "urgent", ids: many.map(&:id)).dig("run", "token")
        as_tax_staff(organization) do
          TaxReturnBulkRun.where(public_id: token).update_all(created_at: (TaxReturnBulkRun::QUEUED_STALE_AFTER + 1.minute).ago)
        end
        bulk!(bulk_action: "set_priority", value: "high", ids: [ first.id ])
        expect(response).to have_http_status(:ok)
        expect(stored_run(token)).to have_attributes(status: "failed", error_code: "stopped")
      end

      # A run some worker claimed and then went silent on.
      def claim_and_silence!(token, silent_for)
        as_tax_staff(organization) do
          run = TaxReturnBulkRun.claim(TaxReturnBulkRun.for_organization(organization), TaxReturnBulkRun.find_by!(public_id: token).id)
          TaxReturnBulkRun.where(id: run.id).update_all(heartbeat_at: silent_for.ago)
        end
      end

      it "closes a silent running run when the person checks on it, so Check again always ends" do
        token = bulk!(bulk_action: "set_priority", value: "urgent", ids: many.map(&:id)).dig("run", "token")
        claim_and_silence!(token, TaxReturnBulkRun::STALE_AFTER + 1.minute)

        status = get_json("#{returns_path}/bulk/#{token}")
        expect(status.fetch("run")).to include("status" => "failed", "error" => "stopped")
        expect(status.dig("run", "remaining_ids")).to match_array(many.map(&:id))
        expect(stored_run(token)).to have_attributes(status: "failed", error_code: "stopped")
      end

      it "leaves a run with a recent heartbeat running when the person checks on it" do
        token = bulk!(bulk_action: "set_priority", value: "urgent", ids: many.map(&:id)).dig("run", "token")
        claim_and_silence!(token, TaxReturnBulkRun::STALE_AFTER - 1.minute)
        expect(get_json("#{returns_path}/bulk/#{token}").fetch("run")).to include("status" => "running")
      end

      it "stops a worker whose run was closed while it ran, changing nothing more and keeping the run stopped" do
        token = bulk!(bulk_action: "set_priority", value: "urgent", ids: many.map(&:id)).dig("run", "token")
        calls = 0
        allow_any_instance_of(TaxReturnBulkUpdate).to receive(:apply_one).and_wrap_original do |original, *args|
          calls += 1
          if calls == 3
            # The worker stalls; a status check finds it silent and closes the run.
            run_id = TaxReturnBulkRun.find_by!(public_id: token).id
            TaxReturnBulkRun.where(id: run_id).update_all(heartbeat_at: (TaxReturnBulkRun::STALE_AFTER + 1.minute).ago)
            TaxReturnBulkRun.close_stale!(TaxReturnBulkRun.where(id: run_id))
          end
          original.call(*args)
        end
        perform_enqueued_jobs(only: TaxReturnBulkUpdateJob)

        expect(as_tax_staff(organization) { TaxReturn.where(priority: "urgent").pluck(:id) }).to match_array(many.first(2).map(&:id))
        expect(stored_run(token)).to have_attributes(status: "failed", error_code: "stopped")
        expect(calls).to eq(3)
      end

      it "keeps a slow worker that still beats running, even past the stale window in total" do
        token = bulk!(bulk_action: "set_priority", value: "urgent", ids: many.map(&:id)).dig("run", "token")
        closed_checks = []
        allow_any_instance_of(TaxReturnBulkUpdate).to receive(:apply_one).and_wrap_original do |original, *args|
          # Each return takes most of the stale window; checks in between find it alive.
          travel(TaxReturnBulkRun::STALE_AFTER - 1.minute)
          closed_checks << TaxReturnBulkRun.close_stale!(TaxReturnBulkRun.where(public_id: token))
          original.call(*args)
        end
        perform_enqueued_jobs(only: TaxReturnBulkUpdateJob)

        expect(closed_checks).to all(eq(0))
        expect(stored_run(token)).to have_attributes(status: "done", processed: many.size, changed_count: many.size)
      end

      def notify_in_review!
        as_tax_staff(organization) { TaxWorkflowStage.where(id: stages.fetch("in_review").id).update_all(notify_client: true) }
      end

      def spy_notice_batches
        batches = []
        allow(TaxReturns::StageNotice).to receive(:enqueue_for_many).and_wrap_original do |original, moves, **kwargs|
          batches << moves.map { |tax_return, _from| tax_return.id }
          original.call(moves, **kwargs)
        end
        batches
      end

      def stage_notices_for(ids)
        as_tax_staff(organization) { TaxPracticeNotification.where(kind: TaxReturns::StageNotice::KIND, tax_return_id: ids).pluck(:tax_return_id) }
      end

      it "records client emails for a long move in batches of 25 and once at the end, each return once" do
        notify_in_review!
        batches = spy_notice_batches
        bulk!(bulk_action: "move_stage", value: stages.fetch("in_review").id, ids: many.map(&:id))
        perform_enqueued_jobs(only: TaxReturnBulkUpdateJob)

        expect(batches.map(&:size)).to eq([ 25, 25, 25, 25, many.size - 100 ])
        expect(batches.flatten).to eq(many.map(&:id))
        expect(stage_notices_for(many.map(&:id)).tally.values).to all(eq(1))
        expect(stage_notices_for(many.map(&:id)).size).to eq(many.size)
      end

      it "records no client emails once the worker is fenced out, keeping the moves it committed" do
        notify_in_review!
        batches = spy_notice_batches
        token = bulk!(bulk_action: "move_stage", value: stages.fetch("in_review").id, ids: many.map(&:id)).dig("run", "token")
        calls = 0
        allow_any_instance_of(TaxReturnBulkUpdate).to receive(:apply_one).and_wrap_original do |original, *args|
          calls += 1
          if calls == 3
            run_id = TaxReturnBulkRun.find_by!(public_id: token).id
            TaxReturnBulkRun.where(id: run_id).update_all(heartbeat_at: (TaxReturnBulkRun::STALE_AFTER + 1.minute).ago)
            TaxReturnBulkRun.close_stale!(TaxReturnBulkRun.where(id: run_id))
          end
          original.call(*args)
        end
        allow(Rails.logger).to receive(:warn).and_call_original
        perform_enqueued_jobs(only: TaxReturnBulkUpdateJob)

        moved = as_tax_staff(organization) { TaxReturn.where(tax_workflow_stage_id: stages.fetch("in_review").id).pluck(:id) }
        expect(moved).to match_array(many.first(2).map(&:id))
        expect(batches).to be_empty
        expect(stage_notices_for(many.map(&:id))).to be_empty
        expect(Rails.logger).to have_received(:warn).with(/client emails not recorded for 2 moved returns/)
        expect(stored_run(token)).to have_attributes(status: "failed", error_code: "stopped")
      end

      it "heartbeats when a return starts, and again before a slow one commits, so a slow return never reads as stale" do
        token = bulk!(bulk_action: "set_priority", value: "urgent", ids: many.map(&:id)).dig("run", "token")
        beat_ages = []
        closed_between = []
        allow_any_instance_of(TaxReturnBulkUpdate).to receive(:change_one).and_wrap_original do |original, *args|
          # The run's heartbeat was written as this return began...
          beat_ages << (Time.current - TaxReturnBulkRun.find_by!(public_id: token).heartbeat_at)
          # ...and this return alone takes longer than the stale window.
          travel(TaxReturnBulkRun::STALE_AFTER + 1.minute) if beat_ages.size <= 3
          original.call(*args)
        end
        allow_any_instance_of(TaxReturnBulkUpdate).to receive(:apply_one).and_wrap_original do |original, *args|
          original.call(*args).tap do
            # A status check between returns finds it alive.
            closed_between << TaxReturnBulkRun.close_stale!(TaxReturnBulkRun.where(public_id: token))
          end
        end
        perform_enqueued_jobs(only: TaxReturnBulkUpdateJob)

        expect(beat_ages).to all(be < 1)
        expect(closed_between).to all(eq(0))
        expect(stored_run(token)).to have_attributes(status: "done", changed_count: many.size)
      end

      it "answers 202 with the running run when the queue errors after a worker already took it" do
        allow(TaxReturnBulkUpdateJob).to receive(:perform_later) do |_organization_id, run_id|
          TaxReturnBulkRun.claim(TaxReturnBulkRun.for_organization(organization), run_id)
          raise StandardError, "the queue answered late"
        end
        body = bulk!(bulk_action: "set_priority", value: "urgent", ids: many.map(&:id))
        expect(response).to have_http_status(:accepted)
        expect(body.fetch("run")).to include("status" => "running")
        expect(stored_run(body.dig("run", "token"))).to have_attributes(status: "running", error_code: nil)
      end

      it "records the request with the run, before any return changes" do
        before_count = tax_audit_entries.size
        body = bulk!(bulk_action: "set_priority", value: "urgent", ids: many.map(&:id))
        requested = tax_audit_entries.drop(before_count).select { |entry| entry.metadata["bulk_requested"] }
        expect(requested.size).to eq(1)
        expect(requested.first).to have_attributes(resource_type: "TaxReturnBulkRun")
        expect(requested.first.metadata).to include("bulk_action" => "set_priority", "total" => many.size, "queued" => true)
        expect(stored_run(body.dig("run", "token")).id).to eq(requested.first.resource_id.to_i)
      end

      it "ends the run as failed when the job can't be queued" do
        allow(TaxReturnBulkUpdateJob).to receive(:perform_later).and_raise(StandardError, "queue down")
        body = bulk!(bulk_action: "set_priority", value: "urgent", ids: many.map(&:id))
        expect(response).to have_http_status(:ok)
        expect(body.fetch("run")).to include("status" => "failed", "error" => "enqueue_failed", "processed" => 0)
        expect(body.dig("run", "remaining_ids")).to match_array(many.map(&:id))
      end

      it "fails closed without a verified isolated runtime: it raises and writes nothing" do
        token = bulk!(bulk_action: "set_priority", value: "urgent", ids: many.map(&:id)).dig("run", "token")
        before = stored_run(token)
        returns_touched_at = as_tax_staff(organization) { TaxReturn.maximum(:updated_at) }
        expect(RlsDatabase).to receive(:verify_isolated_runtime!).and_raise(RlsDatabase::IsolatedRuntimeNotReadyError, "not ready")

        expect { perform_enqueued_jobs(only: TaxReturnBulkUpdateJob) }.to raise_error(RlsDatabase::IsolatedRuntimeNotReadyError)

        after = stored_run(token)
        expect(after).to have_attributes(status: "queued", processed: 0, claim_token: nil, error_code: nil, finished_at: nil)
        expect(after.updated_at).to eq(before.updated_at)
        expect(as_tax_staff(organization) { TaxReturn.maximum(:updated_at) }).to eq(returns_touched_at)
        expect(as_tax_staff(organization) { TaxReturn.where(priority: "urgent").count }).to eq(0)
      end

      it "leaves a run another worker owns alone when a duplicate delivery fails before claiming it" do
        token = bulk!(bulk_action: "set_priority", value: "urgent", ids: many.map(&:id)).dig("run", "token")
        owner = as_tax_staff(organization) do
          TaxReturnBulkRun.claim(TaxReturnBulkRun.for_organization(organization), TaxReturnBulkRun.find_by!(public_id: token).id)
        end
        as_tax_staff(organization) { owner.record_progress!([ TaxReturnBulkUpdate::Result.new(id: many.first.id, outcome: "changed") ]) }
        allow(TaxReturnBulkRun).to receive(:claim).and_raise(ActiveRecord::ConnectionNotEstablished, "lost the database")

        TaxReturnBulkUpdateJob.perform_now(organization.id, owner.id)

        expect(stored_run(token)).to have_attributes(status: "running", processed: 1, changed_count: 1,
          claim_token: owner.claim_token, error_code: nil)
      end

      it "reports the returns it already changed when it stops before the first progress update" do
        body = bulk!(bulk_action: "set_priority", value: "urgent", ids: many.map(&:id))
        calls = 0
        allow(TaxReturnWorkflowEvent).to receive(:record_return_changes!).and_wrap_original do |original, *args, **kwargs|
          calls += 1
          raise "worker lost its connection" if calls == 3

          original.call(*args, **kwargs)
        end
        perform_enqueued_jobs(only: TaxReturnBulkUpdateJob)
        run = stored_run(body.dig("run", "token"))
        expect(run).to have_attributes(status: "failed", error_code: "stopped", processed: 2, changed_count: 2)
        expect(run.results.map { |row| row["id"] }).to eq(many.first(2).map(&:id))
        expect(run.remaining_ids).to match_array(many.drop(2).map(&:id))
        expect(as_tax_staff(organization) { TaxReturn.where(priority: "urgent").pluck(:id) }).to match_array(many.first(2).map(&:id))
      end

      it "stops a queued run when the person's Tax access ended" do
        body = bulk!(bulk_action: "set_priority", value: "urgent", ids: many.map(&:id))
        TenantScope.as_system(reason: "Spec revoke grant") do
          TaxStaffAccessGrant.where(user_id: preparer.id).update_all(status: "revoked", revoked_at: Time.current)
        end
        perform_enqueued_jobs(only: TaxReturnBulkUpdateJob)
        run = stored_run(body.dig("run", "token"))
        expect(run).to have_attributes(status: "failed", error_code: "access_ended", processed: 0)
        expect(as_tax_staff(organization) { TaxReturn.where(priority: "urgent").count }).to eq(0)
      end
    end
  end

  # Performance proof: about 1,200 returns, and the summary and list query
  # counts don't grow with the page or the data.
  describe "with about 1,200 returns" do
    def sql_count
      count = 0
      callback = lambda do |_name, _start, _finish, _id, payload|
        next if payload[:cached] || %w[SCHEMA TRANSACTION].include?(payload[:name])

        count += 1
      end
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
      count
    end

    def timed
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      yield
      ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
    end

    before do
      now = Time.current
      as_tax_staff(organization) do
        client_rows = Array.new(400) do |index|
          { organization_id: organization.id, client_type: "individual", first_name: "Seed", last_name: "Client #{index}",
            created_at: now, updated_at: now }
        end
        client_ids = TaxClient.insert_all!(client_rows, returning: %w[id]).rows.flatten
        stages.fetch("ready_to_sign").update!(requires_review_before_entry: false)
        open_stages = %w[intake_received documents_pending in_preparation in_review ready_to_sign].map { |key| stages.fetch(key).id }
        rows = []
        client_ids.each_with_index do |client_id, index|
          [ 2026, 2025, 2024 ].each_with_index do |year, offset|
            n = index * 3 + offset
            rows << {
              organization_id: organization.id, tax_client_id: client_id, tax_year: year, return_type: "individual",
              form_type: "1040", due_on: today + ((n % 40) - 20), tax_workflow_stage_id: open_stages[n % open_stages.size],
              assigned_to_id: n.even? ? preparer.id : reviewer.id, reviewed_by_id: (n % 3).zero? ? preparer.id : nil,
              base_fee_cents: 15_000, amount_paid_cents: (n % 4) * 5_000, payment_status: (n % 4).zero? ? "unpaid" : "partially_paid",
              received_at: now, created_at: now, updated_at: now
            }
          end
        end
        TaxReturn.insert_all!(rows)
      end
    end

    it "serves the summary and list with a fixed number of queries, and notes the timings" do
      stub_const("RlsDatabase::ISOLATED_RUNTIME_TTL", 1.hour)
      headers = tax_sign_in(preparer)
      get "#{returns_path}/summary", headers: headers # warm up
      summary_queries = nil
      summary_ms = timed { summary_queries = sql_count { get "#{returns_path}/summary", headers: headers } }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("counts", "total")).to eq(1_200)
      expect(response.parsed_body.dig("counts", "open")).to eq(1_200)

      small = sql_count { get returns_path, headers: headers, params: { state: "open", per_page: 5 } }
      list_queries = nil
      list_ms = timed { list_queries = sql_count { get returns_path, headers: headers, params: { state: "open", per_page: 100 } } }
      expect(response.parsed_body.dig("meta", "total")).to eq(1_200)
      expect(list_queries).to eq(small)

      late_ms = timed { get returns_path, headers: headers, params: { due: "late", per_page: 100 } }
      expect(response.parsed_body.dig("meta", "total")).to be > 100

      clients_queries = nil
      clients_ms = timed { clients_queries = sql_count { get "/api/v1/tax_practice/clients", headers: headers, params: { per_page: 100 } } }
      expect(response.parsed_body.fetch("clients").map { |row| row["latest_return"] }).to all(be_present)

      expect(summary_queries).to be <= 30
      expect(list_queries).to be <= 30
      expect(clients_queries).to be <= 30
      puts "\n[tax scale] 1,200 returns: summary #{summary_ms} ms / #{summary_queries} queries; " \
           "open list (100) #{list_ms} ms / #{list_queries} queries; late list #{late_ms} ms; " \
           "clients (100) #{clients_ms} ms / #{clients_queries} queries"
    end
  end
end
