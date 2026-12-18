require "rails_helper"

# Round 6 of Checks & payments Phase B: every request that prints, renders a
# PDF, marks printed (one or a batch) or edits a standalone check carries,
# per check, the number the page showed and the saved version it showed it
# at. The server reads each check again under the check write lock and past
# Rails' query cache, and refuses the whole request (409 check_changed) on
# any difference, before anything is written, rendered or audited. A request
# without what was reviewed is 422.
RSpec.describe "Non-employee check reviewed state", :check_write_guard, type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let!(:company) { create(:company, next_check_number: 3146, check_stock_type: "bottom_check") }
  let!(:admin_user) do
    User.create!(company:, email: "reviewed-state-admin@example.com", name: "Reviewed Admin", role: "admin", active: true)
  end
  let!(:other_admin) do
    User.create!(company:, email: "reviewed-state-other@example.com", name: "Other Admin", role: "admin", active: true)
  end
  let(:acting_user) { admin_user }

  before do
    allow_any_instance_of(Api::V1::Admin::NonEmployeeChecksController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::NonEmployeeChecksController).to receive(:current_user) { acting_user }
  end

  def standalone_check(**attrs)
    create(:non_employee_check, company:, pay_period: nil, payment_method: "check", check_type: "vendor",
      payment_period_type: "none", tax_year: nil, tax_month: nil, **attrs)
  end

  # The saved version as the page shows it: updated_at to the microsecond,
  # then the fingerprint of its preparation and printed date.
  def version_of(check)
    check.reload.review_version
  end

  def reviewed(check, number: check.reload.check_number, version: version_of(check))
    { expected_check_number: number.to_s, expected_version: version }
  end

  def reviewed_entry(check, number: check.reload.check_number, version: version_of(check))
    { id: check.id, check_number: number.to_s, version: version }
  end

  # A change made as another connection would make it: under the check write
  # lock, and written without clearing this connection's query cache, so a
  # cached read made before the lock would still show the old row.
  def concurrently(&change)
    ApplicationRecord.transaction(requires_new: true) do
      CheckWriteLock.lock!(company_id: company.id)
      ActiveRecord::Base.uncached(dirties: false, &change)
    end
  end

  def during(klass, method, &change)
    allow_any_instance_of(klass).to receive(method).and_wrap_original do |original, *args, **kwargs|
      original.call(*args, **kwargs).tap { change.call }
    end
  end

  describe "the payload" do
    it "carries each check's saved version to the microsecond" do
      check = standalone_check(check_number: "2400", payable_to: "Island Supply", amount: 12)

      get "/api/v1/admin/non_employee_checks/#{check.id}"

      version = response.parsed_body.dig("non_employee_check", "version")
      expect(version).to eq(version_of(check))
      expect(version).to start_with(check.updated_at.utc.iso8601(6))
    end
  end

  describe "Mark Printed" do
    let!(:check) { standalone_check(check_number: "2400", payable_to: "Island Supply", amount: 12) }

    def mark_printed(params)
      post "/api/v1/admin/non_employee_checks/#{check.id}/mark_printed", params:, as: :json
    end

    it "refuses a save inside the same millisecond as the reviewed one (the version is to the microsecond)" do
      shown = version_of(check)
      saved = check.updated_at
      check.update_columns(memo: "Edited", updated_at: saved.floor(3) + Rational(saved.usec % 1000 >= 500 ? 100 : 900, 1_000_000))
      expect(check.reload.updated_at.floor(3)).to eq(saved.floor(3))

      mark_printed(reviewed(check, number: "2400", version: shown))

      expect(response).to have_http_status(:conflict)
      expect(check.reload.printed_at).to be_nil
    end

    it "answers 409, not 422, when the reviewed number has since been cleared" do
      shown = reviewed(check)
      check.update!(check_number: nil)

      mark_printed(shown)

      expect(response).to have_http_status(:conflict)
      body = response.parsed_body
      expect(body).to include("code" => "check_changed")
      expect(body.fetch("changed")).to eq([ { "id" => check.id, "shown_number" => "2400", "current_number" => nil } ])
      expect(body.fetch("error")).to include("Check #2400 (its number was cleared)")
      expect(check.reload.printed_at).to be_nil
    end

    it "refuses a request that sends only the old millisecond updated_at (an old tab refreshes)" do
      post "/api/v1/admin/non_employee_checks/#{check.id}/mark_printed",
        params: { expected_check_number: "2400", expected_updated_at: check.updated_at.iso8601(3) }, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("Refresh the page")
      expect(check.reload.printed_at).to be_nil
    end
  end

  describe "Mark all printed" do
    let!(:first) { standalone_check(check_number: "2400", payable_to: "Island Supply", amount: 12) }
    let!(:second) { standalone_check(check_number: "2401", payable_to: "Reef Supply", amount: 20) }

    it "needs a reviewed number and version for every check in the batch" do
      post "/api/v1/admin/non_employee_checks/mark_all_printed", params: { ids: [ first.id, second.id ] }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)

      post "/api/v1/admin/non_employee_checks/mark_all_printed",
        params: { ids: [ first.id, second.id ], reviewed: [ reviewed_entry(first) ] }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)

      expect([ first, second ].map { |check| check.reload.printed_at }).to all(be_nil)
    end

    it "refuses the whole batch when one check was renumbered since it was reviewed, and writes nothing" do
      shown = [ reviewed_entry(first), reviewed_entry(second) ]
      second.update!(check_number: "2402")

      expect {
        post "/api/v1/admin/non_employee_checks/mark_all_printed", params: { ids: [ first.id, second.id ], reviewed: shown }, as: :json
      }.not_to change(AuditLog, :count)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("changed")).to eq([ { "id" => second.id, "shown_number" => "2401", "current_number" => "2402" } ])
      expect([ first, second ].map { |check| check.reload.printed_at }).to all(be_nil)
    end

    it "refuses a pay run's batch when a check nobody reviewed joined it" do
      pay_period = create(:pay_period, company:)
      [ first, second ].each { |check| check.update_columns(pay_period_id: pay_period.id, payment_period_type: "pay_period") }
      shown = [ reviewed_entry(first) ]

      post "/api/v1/admin/non_employee_checks/mark_all_printed", params: { pay_period_id: pay_period.id, reviewed: shown }, as: :json

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("changed")).to eq([ { "id" => second.id, "shown_number" => nil, "current_number" => "2401" } ])
      expect(first.reload.printed_at).to be_nil
    end

    it "marks the batch when every check is as reviewed" do
      post "/api/v1/admin/non_employee_checks/mark_all_printed",
        params: { ids: [ first.id, second.id ], reviewed: [ reviewed_entry(first), reviewed_entry(second) ] }, as: :json

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("marked_printed")).to eq(2)
    end
  end

  describe "check PDFs" do
    let!(:check) { standalone_check(check_number: "2400", payable_to: "Island Supply", amount: 12) }
    let!(:line_item) { NonEmployeeCheckLineItem.create!(non_employee_check: check, description: "November supplies", amount: 12, position: 0) }

    it "needs the reviewed number and version for a single PDF" do
      get "/api/v1/admin/non_employee_checks/#{check.id}/check_pdf"

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("Refresh the page")
    end

    it "refuses a single PDF of a number other than the one shown, before rendering it" do
      shown = reviewed(check)
      check.update!(check_number: "2401")
      expect_any_instance_of(NonEmployeeCheckGenerator).not_to receive(:generate)

      get "/api/v1/admin/non_employee_checks/#{check.id}/check_pdf", params: shown

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("changed")).to eq([ { "id" => check.id, "shown_number" => "2400", "current_number" => "2401" } ])
    end

    it "needs the reviewed state of every check in a batch PDF" do
      post "/api/v1/admin/non_employee_checks/batch_pdf", params: { ids: [ check.id ] }, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "refuses a batch PDF when one check changed since it was reviewed" do
      second = standalone_check(check_number: "2402", payable_to: "Reef Supply", amount: 20)
      shown = [ reviewed_entry(check), reviewed_entry(second) ]
      second.update!(memo: "Edited after review")

      post "/api/v1/admin/non_employee_checks/batch_pdf", params: { ids: [ check.id, second.id ], reviewed: shown }, as: :json

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("changed")).to eq([ { "id" => second.id, "shown_number" => "2402", "current_number" => "2402" } ])
    end

    # P1-1: the release check used to read the check's line items and
    # supersession through the query cache, so a change committed by another
    # connection while the PDF rendered was hidden by the copy read before it.
    it "sees a line item changed by another connection while the PDF rendered (the query cache can't hide it)" do
      shown = reviewed(check)
      during(NonEmployeeCheckGenerator, :generate) do
        concurrently { NonEmployeeCheckLineItem.where(id: line_item.id).update_all(description: "Changed elsewhere") }
      end

      get "/api/v1/admin/non_employee_checks/#{check.id}/check_pdf", params: shown

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "check_changed")
      expect(response.parsed_body.fetch("error")).to include("changed while its PDF was being prepared")
    end

    it "sees a renumber by another connection while a batch rendered" do
      shown = [ reviewed_entry(check) ]
      during(NonEmployeeCheckGenerator, :generate) do
        concurrently { NonEmployeeCheck.where(id: check.id).update_all(check_number: "2405", updated_at: Time.current) }
      end

      post "/api/v1/admin/non_employee_checks/batch_pdf", params: { ids: [ check.id ], reviewed: shown }, as: :json

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("changed")).to eq([ { "id" => check.id, "shown_number" => "2400", "current_number" => "2405" } ])
    end

    it "releases both PDFs when nothing changed" do
      get "/api/v1/admin/non_employee_checks/#{check.id}/check_pdf", params: reviewed(check)
      expect(response).to have_http_status(:ok)

      post "/api/v1/admin/non_employee_checks/batch_pdf", params: { ids: [ check.id ], reviewed: [ reviewed_entry(check) ] }, as: :json
      expect(response).to have_http_status(:ok)
    end
  end

  describe "editing" do
    let!(:check) { standalone_check(check_number: "2400", payable_to: "Island Supply", amount: 12, memo: "Supplies") }

    def edit(attrs, **top)
      patch "/api/v1/admin/non_employee_checks/#{check.id}", params: { non_employee_check: attrs, **top }, as: :json
    end

    it "needs the reviewed number and version" do
      edit({ memo: "New memo" })

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("Refresh the page")
      expect(check.reload.memo).to eq("Supplies")
    end

    # P1-4: the modal sends the whole form, number included. A memo edit
    # from a form opened before someone renumbered #2400 to #2401 used to
    # put #2400 back without a word.
    it "refuses a stale edit instead of reverting a renumber, and records nothing" do
      shown = reviewed(check)
      check.update!(check_number: "2401")

      expect {
        edit({ memo: "New memo", check_number: "2400", payable_to: "Island Supply", amount: 12 }, **shown)
      }.not_to(change { [ AuditLog.count, NonEmployeeCheckEdit.count ] })

      expect(response).to have_http_status(:conflict)
      body = response.parsed_body
      expect(body.fetch("changed")).to eq([ { "id" => check.id, "shown_number" => "2400", "current_number" => "2401" } ])
      expect(body.dig("non_employee_check", "check_number")).to eq("2401")
      expect(check.reload.check_number).to eq("2401")
      expect(check.memo).to eq("Supplies")
    end

    it "saves an edit of the check as reviewed" do
      edit({ memo: "New memo" }, **reviewed(check))

      expect(response).to have_http_status(:ok)
      expect(check.reload.memo).to eq("New memo")
      version = response.parsed_body.dig("non_employee_check", "version")
      expect(version).to eq(version_of(check))
      expect(version).to start_with(check.updated_at.utc.iso8601(6))
    end
  end

  describe "possible-duplicate answers" do
    let(:payment) do
      { payable_to: "Island Supply", amount: 75, check_type: "vendor", payment_method: "check",
        payment_period_type: "none", payment_date: "2026-12-18" }
    end
    let!(:existing) { standalone_check(payable_to: "Island Supply", amount: 75, payment_date: Date.new(2026, 12, 18)) }

    def create_payment(**top)
      post "/api/v1/admin/non_employee_checks", params: { non_employee_check: payment, **top }, as: :json
    end

    def asked_token
      create_payment
      expect(response).to have_http_status(:conflict)
      response.parsed_body.fetch("duplicate_token")
    end

    def answer(token)
      create_payment(duplicate_override_reason: "Second invoice", duplicate_override_token: token)
    end

    it "asks again when the match changed materially after the question (here: it got a number)" do
      token = asked_token
      existing.update!(check_number: "2410")

      expect { answer(token) }.not_to change(NonEmployeeCheck, :count)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("asked_again" => true)
    end

    it "asks again when the match was prepared after the question" do
      token = asked_token
      existing.update_columns(prepared_at: Time.current, prepared_source_updated_at: existing.updated_at)

      expect { answer(token) }.not_to change(NonEmployeeCheck, :count)

      expect(response).to have_http_status(:conflict)
    end

    it "asks again when someone else sends the answer" do
      token = asked_token
      allow_any_instance_of(Api::V1::Admin::NonEmployeeChecksController).to receive(:current_user).and_return(other_admin)

      expect { answer(token) }.not_to change(NonEmployeeCheck, :count)

      expect(response).to have_http_status(:conflict)
    end

    it "asks again once the answer is more than 15 minutes old" do
      token = asked_token

      travel 16.minutes do
        expect { answer(token) }.not_to change(NonEmployeeCheck, :count)
      end

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("asked_again" => true)
    end

    it "saves with the answer the same person gave for the matches as they still are" do
      token = asked_token

      expect { answer(token) }.to change(NonEmployeeCheck, :count).by(1)

      expect(response).to have_http_status(:created)
    end

    # P2-7: an edit of an older undated payment is compared on its own
    # effective date (the day it was made), not today.
    it "compares an edit of an older undated payment against its own date" do
      made = Time.zone.parse("2026-11-03 01:00:00")
      older = travel_to(made) { standalone_check(payable_to: "Island Supply", amount: 40, payment_date: nil) }
      twin = travel_to(made) { standalone_check(payable_to: "Island Supply", amount: 75, payment_date: nil, check_number: "2420") }
      existing.update_columns(payment_date: Date.new(2026, 12, 18))

      travel_to(Time.zone.parse("2026-12-18 02:00:00")) do
        patch "/api/v1/admin/non_employee_checks/#{older.id}", params: { non_employee_check: { amount: 75 }, **reviewed(older) }, as: :json
      end

      expect(response).to have_http_status(:conflict)
      body = response.parsed_body
      expect(body).to include("code" => "possible_duplicate_payment")
      expect(body.fetch("matches").map { |match| match.fetch("id") }).to eq([ twin.id ])
      expect(older.reload.amount.to_d).to eq(40)
    end
  end
end
