# frozen_string_literal: true

require "rails_helper"

# Piece 2a: a client takes back a change request on a shared payroll draft.
RSpec.describe "Taking back a payroll change request", type: :request do
  let!(:company) { create(:company, client_payroll_approval_required: true) }
  let!(:staff) { create(:user, company: company, role: "manager") }
  let!(:client) { create(:user, company: company, role: "client", name: "Pat Manager") }
  let!(:period) { create(:pay_period, :calculated, company: company) }
  let!(:employee) { create(:employee, company: company) }
  let!(:item) { create(:payroll_item, company: company, employee: employee, pay_period: period, gross_pay: 1_200, net_pay: 1_100) }
  let(:base) { "/api/v1/client/pay_periods/#{period.id}" }
  let(:admin) { "/api/v1/admin/pay_periods/#{period.id}" }

  def review
    period.payroll_review_packages.current.first!
  end

  before do
    ensure_verified_test_tax_years(2024)
    company.organization.update!(name: "Tasa Bookkeeping")
    create(:company_assignment, user: client, company: company)
    create(:company_assignment, user: staff, company: company)
    PortalNotificationRecipient.create!(company: company, user: staff)
    @actor = staff
    @company_id = company.id
    allow_any_instance_of(ApplicationController).to receive(:current_user) { @actor }
    allow_any_instance_of(ApplicationController).to receive(:current_company_id) { @company_id }
    PayrollReview::RevisionService.new(pay_period: period, actor: staff).issue!
    staff_approve
  end

  def staff_approve
    @actor = staff
    post "#{admin}/approve"
    expect(response).to have_http_status(:ok), response.body
  end

  def ask_for_change(note = "Add two hours for Sam", id = review.id)
    @actor = client
    post "#{base}/request_changes", params: { revision_id: id, note: note }
    expect(response).to have_http_status(:ok), response.body
  end

  def take_back(id = review.id, as: client)
    @actor = as
    post "#{base}/take_back_change_request", params: { revision_id: id }
  end

  def client_approve(id = review.id)
    @actor = client
    post "#{base}/approve_review", params: { revision_id: id, acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT }
  end

  # The client reads this, so it names their own payroll firm.
  def started_message
    "Tasa Bookkeeping has already started on your change, so it can't be taken back here. " \
      "They'll share a new draft for you to look over. To stop the change, send them a message."
  end

  def newer_draft_message
    "Tasa Bookkeeping already shared a new draft of this payroll. Look over that one: you can approve it or ask for a change there."
  end

  def firm_unapprove!
    PayPeriodLifecycleService.new(pay_period: period.reload, actor: staff).unapprove!(reason: "Making the client's change")
  end

  # The firm makes the change: unapprove, recalculate with new hours, approve (shares a newer draft).
  def firm_shares_newer_draft!
    firm_unapprove!
    @actor = staff
    post "#{admin}/run_payroll", params: { employee_ids: [ employee.id ], hours: { employee.id.to_s => { regular: 82, overtime: 0 } } }, as: :json
    expect(response).to have_http_status(:ok), response.body
    staff_approve
    review
  end

  def expect_answer(status, code, error = nil)
    expect(response).to have_http_status(status), response.body
    expect(response.parsed_body.fetch("code")).to eq(code)
    expect(response.parsed_body.fetch("error")).to eq(error) if error
  end

  it "takes the request back, keeps it on its row, and shares the same payroll again" do
    ask_for_change
    asked = review
    expect(asked.change_request_open?).to be(true)
    @actor = client
    get base
    expect(response.parsed_body.fetch("pay_period")).to include("can_take_back_change_request" => true, "can_decide_payroll_review" => false)

    take_back(asked.id)
    expect(response).to have_http_status(:ok), response.body
    shared_again = review
    expect(response.parsed_body.dig("payroll_review", "id")).to eq(shared_again.id)
    expect(asked.reload).to have_attributes(
      status: "superseded", change_request_note: "Add two hours for Sam", changes_requested_by: client,
      change_request_withdrawn_by: client, change_request_withdrawn_at: be_present,
      supersession_reason: PayrollReviewPackage::TAKE_BACK_SUPERSESSION_REASON
    )
    expect(asked.change_request_open?).to be(false)
    expect(shared_again).to have_attributes(
      revision: asked.revision + 1, status: "pending", changes_requested_at: nil,
      calculation_checksum: asked.calculation_checksum, published_at: asked.published_at,
      generated_by_id: asked.generated_by_id, generated_at: asked.generated_at
    )
    expect(shared_again.shared_again_after_take_back?).to be(true)

    audit = AuditLog.find_by!(action: "payroll_review#change_request_withdrawn", record_id: asked.id)
    expect(audit.metadata).to include("shared_again_revision" => shared_again.revision, "notes" => "Add two hours for Sam")

    # The firm is told where it was told about the request.
    told = PortalNotificationEvent.find_by!(dedupe_key: "payroll_review_decided:#{asked.id}:take_back")
    expect(told.metadata).to include("decision" => "change_request_withdrawn")
    expect(told.deliveries.pluck(:user_id)).to include(staff.id)
    expect(PayRunActivityPhrase.call(audit, run_label: "this run")).to include("took back the change request on")

    # The firm's inbox row for the request now says it was taken back.
    row = ClientInboxQuery.new(user: staff, params: { kind: "payroll_review" }).page.fetch(:data).find { |entry| entry[:id] == asked.id }
    expect(row).to include(state: "change_request_withdrawn", state_label: "Request taken back", sender_name: "Pat Manager")
    expect(row[:title]).to start_with("Payroll change request taken back")

    # The client managers aren't told again that the same payroll is ready.
    @actor = staff
    expect { get admin }.not_to change { PortalNotificationEvent.where(event_type: "payroll_review_published").count }
    history = response.parsed_body.dig("pay_period", "payroll_review_history")
    expect(history.map { |row| row.values_at("revision", "change_request_open") }).to eq([ [ shared_again.revision, false ], [ asked.revision, false ] ])
    expect(history.last).to include("change_request_withdrawn_by_name" => "Pat Manager", "change_request_note" => "Add two hours for Sam")
  end

  it "lets the client approve after taking it back, and only then can the firm finish the payroll" do
    ask_for_change
    take_back
    expect(response).to have_http_status(:ok), response.body

    # The commit gate still blocks a payroll the client hasn't approved.
    @actor = staff
    post "#{admin}/commit"
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to include("Client approval is still required")
    expect(period.reload).to be_approved

    @actor = client
    get base
    expect(response.parsed_body.fetch("pay_period")).to include("can_decide_payroll_review" => true, "can_take_back_change_request" => false)
    client_approve
    expect(response).to have_http_status(:ok), response.body
    expect(review).to be_approved

    @actor = staff
    post "#{admin}/commit"
    expect(response).to have_http_status(:ok), response.body
    expect(period.reload).to be_committed
    @actor = client
    get base
    history = response.parsed_body.dig("pay_period", "payroll_review_history")
    expect(history.map { |row| row["status"] }).to eq(%w[approved superseded])
    expect(history.last).to include("changes_requested_by_name" => "Pat Manager", "change_request_withdrawn_by_name" => "Pat Manager")
  end

  it "lets the client ask again, and the history keeps each request and each take-back" do
    ask_for_change("First note")
    take_back
    expect(response).to have_http_status(:ok), response.body
    ask_for_change("Second note")
    take_back
    expect(response).to have_http_status(:ok), response.body
    ask_for_change("Third note")

    @actor = staff
    post "#{admin}/commit"
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to include("requested changes: Third note")

    rows = period.payroll_review_packages.order(:revision).to_a
    expect(rows.map { |row| [ row.change_request_note, row.change_request_withdrawn_at.present?, row.status ] }).to eq([
      [ "First note", true, "superseded" ], [ "Second note", true, "superseded" ], [ "Third note", false, "pending" ]
    ])
    expect(rows.map(&:calculation_checksum).uniq.size).to eq(1)
    expect(AuditLog.where(action: "payroll_review#changes_requested").count).to eq(3)
    expect(AuditLog.where(action: "payroll_review#change_request_withdrawn").count).to eq(2)

    @actor = client
    get base
    history = response.parsed_body.dig("pay_period", "payroll_review_history")
    expect(history.map { |row| row["change_request_note"] }).to eq([ "Third note", "Second note", "First note" ])
    expect(history.map { |row| row["status"] }).to eq(%w[changes_requested superseded superseded])
  end

  it "does it once for two clicks or a lost answer" do
    ask_for_change
    asked = review
    take_back(asked.id)
    expect(response).to have_http_status(:ok), response.body
    first_answer = response.parsed_body

    expect {
      take_back(asked.id)
      take_back(asked.id)
    }.not_to change { [ PayrollReviewPackage.count, AuditLog.where(action: "payroll_review#change_request_withdrawn").count,
      PortalNotificationEvent.count ] }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("payroll_review", "id")).to eq(first_answer.dig("payroll_review", "id"))

    # Once the client asked again, an old retry can't say it was taken back.
    ask_for_change("Second note")
    take_back(asked.id)
    expect_answer(:conflict, "change_request_taken_back", "This request was already taken back.")
    expect(review.change_request_open?).to be(true)
  end

  it "sends the firm's notice on a repeat click when the first one failed, and never twice" do
    ask_for_change
    asked = review
    key = "payroll_review_decided:#{asked.id}:take_back"
    allow(PortalNotifications).to receive(:record!).and_wrap_original do |original, **args|
      raise ActiveRecord::StatementInvalid, "notice store down" if args[:dedupe_key] == key && !@notices_back

      original.call(**args)
    end
    take_back(asked.id)
    expect(response).to have_http_status(:ok), response.body
    expect(PortalNotificationEvent.where(dedupe_key: key)).to be_empty

    @notices_back = true
    rows_and_audits = -> { [ PayrollReviewPackage.count, AuditLog.where(action: "payroll_review#change_request_withdrawn").count ] }
    before_retry = rows_and_audits.call
    expect {
      take_back(asked.id)
      take_back(asked.id)
    }.to change { PortalNotificationEvent.where(dedupe_key: key).count }.from(0).to(1)
    expect(rows_and_audits.call).to eq(before_retry)
    expect(response).to have_http_status(:ok), response.body
    expect(PortalNotificationEvent.find_by!(dedupe_key: key).metadata).to include("decision" => "change_request_withdrawn")
  end

  it "says it was already taken back once the client approved the same draft since" do
    ask_for_change
    asked = review
    take_back(asked.id)
    client_approve
    expect(response).to have_http_status(:ok), response.body
    take_back(asked.id)
    expect_answer(:conflict, "change_request_taken_back", "This request was already taken back.")
  end

  describe "refusals" do
    before { ask_for_change }

    def expect_unchanged(asked)
      expect(asked.reload).to have_attributes(status: "pending", change_request_withdrawn_at: nil)
      expect(review.id).to eq(asked.id)
    end

    it "refuses a view-only client" do
      viewer = create(:user, company: company, role: "client", client_access_level: "viewer")
      create(:company_assignment, user: viewer, company: company)
      asked = review
      @actor = viewer
      get base
      expect(response.parsed_body.fetch("pay_period")).to include("can_take_back_change_request" => false)
      take_back(asked.id, as: viewer)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("client_view_only")
      expect_unchanged(asked)

      # The service refuses too, whoever calls it.
      expect {
        PayrollReview::RevisionService.new(pay_period: period, actor: viewer).take_back_change_request!(revision_id: asked.id)
      }.to raise_error(PayrollReview::RevisionService::Error, PayrollReview::RevisionService::TAKE_BACK_VIEWER)
      expect_unchanged(asked)
    end

    it "refuses Clerk Sign in as" do
      asked = review
      allow_any_instance_of(ApplicationController).to receive(:support_session_request?).and_return(true)
      take_back(asked.id)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to eq("error" => SupportSessionRefusal::SIGNING_MESSAGE, "code" => "impersonated")
      expect_unchanged(asked)
    end

    it "refuses View As" do
      asked = review
      Current.set(view_as_grant: ViewAsGrant.new) do
        expect(PayrollReview::RevisionService.client_can_take_back?(asked, client)).to be(false)
        expect {
          PayrollReview::RevisionService.new(pay_period: period, actor: client).take_back_change_request!(revision_id: asked.id)
        }.to raise_error(PayrollReview::RevisionService::Error, SupportSessionRefusal::SIGNING_MESSAGE)
      end
      expect_unchanged(asked)
    end

    it "refuses another company's client and an employee" do
      asked = review
      other_company = create(:company, client_payroll_approval_required: true)
      outsider = create(:user, company: other_company, role: "client")
      create(:company_assignment, user: outsider, company: other_company)
      @company_id = other_company.id
      take_back(asked.id, as: outsider)
      expect(response).to have_http_status(:not_found)
      expect {
        PayrollReview::RevisionService.new(pay_period: period, actor: outsider).take_back_change_request!(revision_id: asked.id)
      }.to raise_error(PayrollReview::RevisionService::Error, /active client portal user assigned to this client/)

      @company_id = company.id
      worker = create(:user, company: company, role: "employee")
      take_back(asked.id, as: worker)
      expect(response).to have_http_status(:forbidden)
      expect_unchanged(asked)
    end

    it "refuses a payroll that is already approved" do
      take_back
      client_approve
      expect(response).to have_http_status(:ok), response.body
      approved = review
      take_back(approved.id)
      expect_answer(:conflict, "payroll_already_approved", "This payroll is already approved, so there's no request to take back.")
      expect(approved.reload).to be_approved
    end

    it "says the payroll is approved when the firm's newer draft was approved since" do
      asked = review
      newer = firm_shares_newer_draft!
      client_approve(newer.id)
      expect(response).to have_http_status(:ok), response.body
      take_back(asked.id)
      expect_answer(:conflict, "payroll_already_approved", "This payroll is already approved, so there's no request to take back.")
      expect(newer.reload).to be_approved
    end

    it "says the payroll is finalized once it is finished" do
      asked = review
      newer = firm_shares_newer_draft!
      client_approve(newer.id)
      @actor = staff
      post "#{admin}/commit"
      expect(response).to have_http_status(:ok), response.body
      take_back(asked.id)
      expect_answer(:conflict, "payroll_finalized", "This payroll is already finalized, so there's no request to take back.")
    end

    it "refuses a draft with no request on it" do
      take_back
      plain = review
      take_back(plain.id)
      expect_answer(:conflict, "no_change_request", "There's no change request to take back on this draft.")
    end

    it "says the firm has started when the payroll is back being edited, and undoes nothing" do
      asked = review
      firm_unapprove!
      take_back(asked.id)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to eq("error" => started_message,
        "code" => "change_already_started")
      expect(period.reload.status).not_to eq("approved")
      expect(asked.reload).to have_attributes(status: "superseded", change_request_withdrawn_at: nil, change_request_note: "Add two hours for Sam")
      expect(period.payroll_review_packages.current).to be_empty
    end

    it "points at the newer draft when the firm already shared one, and keeps that draft" do
      asked = review
      newer = firm_shares_newer_draft!
      expect(newer.revision).to be > asked.revision

      take_back(asked.id)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to eq("error" => newer_draft_message, "code" => "change_already_started")
      expect(response.body).not_to include("They'll share a new draft")
      expect(newer.reload).to have_attributes(status: "pending", superseded_at: nil)
      expect(asked.reload.change_request_withdrawn_at).to be_nil
    end

    it "checks again under the decision lock when the firm starts at the same moment" do
      asked = review
      # The firm's unapprove commits just before the client's take-back gets the lock.
      allow_any_instance_of(PayrollReview::RevisionService).to receive(:with_decision_lock).and_wrap_original do |original, *args, &block|
        firm_unapprove! if period.reload.approved?
        original.call(*args, &block)
      end
      take_back(asked.id)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("change_already_started")
      expect(asked.reload.change_request_withdrawn_at).to be_nil
      expect(AuditLog.where(action: "payroll_review#change_request_withdrawn")).to be_empty
    end

    it "refuses when the payroll changed after it was shared" do
      asked = review
      allow_any_instance_of(PayrollReview::RevisionService).to receive(:verify_current_checksum!)
        .and_raise(PayrollReview::RevisionService::StaleRevisionError, "Payroll changed")
      take_back(asked.id)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("error")).to eq(
        "This payroll changed after it was shared with you, so Tasa Bookkeeping will share a new draft for you to look over. Your request stays with them."
      )
      expect_unchanged(asked)
    end

    it "refuses when employee time changed after the firm approved" do
      asked = review
      allow_any_instance_of(PayrollSourceFreshness).to receive(:verify_for_client_approval!).and_raise(
        PayrollSourceFreshness::StaleError.new("payroll_source_changed",
          format(PayrollSourceFreshness::STALE_SOURCE_MESSAGE, stage: "Cornerstone approval"))
      )
      take_back(asked.id)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to eq("code" => "payroll_time_changed",
        "error" => PayrollReview::RevisionService::TimeChangedError::CLIENT_MESSAGE)
      expect_unchanged(asked)
    end

    it "refuses Sign in as on a payroll being edited with its own answer" do
      asked = review
      firm_unapprove!
      allow_any_instance_of(ApplicationController).to receive(:support_session_request?).and_return(true)
      take_back(asked.id)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to eq("error" => SupportSessionRefusal::SIGNING_MESSAGE, "code" => "impersonated")
      expect(asked.reload.change_request_withdrawn_at).to be_nil
    end

    it "reveals nothing about a payroll being edited unless the draft was shared with this company" do
      asked = review
      never_shared = period.payroll_review_packages.create!(asked.attributes.slice(*%w[company_id schema_version calculation_checksum
        source_manifest calculation_snapshot generated_by_id generated_at]).merge(revision: 99, status: "superseded",
        superseded_at: Time.current, supersession_reason: "Fixture draft never shared"))
      other_period = create(:pay_period, :calculated, company: company, start_date: period.start_date - 14, end_date: period.end_date - 14,
        pay_date: period.pay_date - 14)
      firm_unapprove!
      [ never_shared.id, -1, "abc" ].each do |id|
        take_back(id)
        expect(response).to have_http_status(:not_found)
        expect(response.parsed_body).to eq("error" => "Pay period not found")
      end
      post "/api/v1/client/pay_periods/#{other_period.id}/take_back_change_request", params: { revision_id: asked.id }
      expect(response).to have_http_status(:not_found)
    end

    it "refuses approving or overriding the retired row" do
      asked = review
      take_back(asked.id)
      client_approve(asked.id)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("code")).to eq("stale_payroll_review_revision")
      staff.update!(role: "org_admin")
      expect {
        PayrollReview::RevisionService.new(pay_period: period.reload, actor: staff).override!(revision_id: asked.id,
          acknowledgement: PayrollReviewPackage::OVERRIDE_ACKNOWLEDGEMENT, override_reason: "Client said go ahead by phone.")
      }.to raise_error(PayrollReview::RevisionService::StaleRevisionError)
      expect(asked.reload).to have_attributes(status: "superseded", approved_at: nil)
      expect(review).to be_pending
    end

    it "refuses a stale or unknown draft id" do
      asked = review
      take_back(-1)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("code")).to eq("stale_payroll_review_revision")
      expect_unchanged(asked)
    end
  end

  describe "access read again under the decision lock" do
    # The change lands after sign-in (the service holds the user object from
    # sign-in, still active and still a manager) and before the decision lock.
    let(:service) { PayrollReview::RevisionService.new(pay_period: period.reload, actor: client) }
    let(:refused) { /active client portal user assigned|client manager can take back|Client viewer/ }

    {
      "removed from the company" => -> { CompanyAssignment.where(user_id: client.id, company_id: company.id).delete_all },
      "deactivated" => -> { User.where(id: client.id).update_all(active: false, deactivated_at: Time.current) },
      "lowered to view-only" => -> { User.where(id: client.id).update_all(client_access_level: "viewer") },
      "moved to a staff role" => -> { User.where(id: client.id).update_all(role: "accountant") }
    }.each do |change, apply|
      it "refuses taking back for a manager #{change} since sign-in" do
        ask_for_change
        asked = review
        client.reload
        instance_exec(&apply)
        expect(client).to have_attributes(active: true, client_access_level: "manager")
        expect { service.take_back_change_request!(revision_id: asked.id) }.to raise_error(PayrollReview::RevisionService::Error, refused)
        expect(asked.reload).to have_attributes(status: "pending", change_request_withdrawn_at: nil)
      end

      it "refuses asking and approving for a manager #{change} since sign-in" do
        draft = review
        client.reload
        instance_exec(&apply)
        expect { service.request_changes!(revision_id: draft.id, note: "Add hours") }
          .to raise_error(PayrollReview::RevisionService::Error, refused)
        expect {
          service.approve!(approver: client, recorded_by: client, method: "client_portal",
            acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT, revision_id: draft.id)
        }.to raise_error(PayrollReview::RevisionService::Error, refused)
        expect(draft.reload).to have_attributes(status: "pending", changes_requested_at: nil)
      end
    end
  end

  describe "the firm unapproves for a request that was just taken back" do
    def unapprove(change_request_revision_id: nil)
      @actor = staff
      post "#{admin}/unapprove", params: { reason: "Making the client's change", change_request_revision_id: change_request_revision_id }.compact,
        as: :json
    end

    it "refuses in plain words and unapproves nothing" do
      ask_for_change
      asked = review
      take_back(asked.id)
      unapprove(change_request_revision_id: asked.id)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to eq("code" => "change_request_not_open",
        "error" => "Pat Manager took back this request, so the payroll is waiting for their approval again. Nothing was unapproved. " \
          "Reload to see where it stands.")
      expect(period.reload).to be_approved
      expect(review).to be_pending
    end

    it "says the client asked again when they did" do
      ask_for_change
      asked = review
      take_back(asked.id)
      ask_for_change("Second note")
      unapprove(change_request_revision_id: asked.id)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("error")).to start_with("Pat Manager took back this request and asked for a change again.")
      expect(period.reload).to be_approved
    end

    it "says the payroll is approved when the client approved it since" do
      ask_for_change
      asked = review
      take_back(asked.id)
      client_approve
      expect(response).to have_http_status(:ok), response.body
      unapprove(change_request_revision_id: asked.id)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("error"))
        .to start_with("Pat Manager took back this request, and the payroll has been approved since. Nothing was unapproved.")
      expect(review).to be_approved
    end

    it "unapproves for the open request, and without an id works as today" do
      ask_for_change
      unapprove(change_request_revision_id: review.id)
      expect(response).to have_http_status(:ok), response.body
      expect(period.reload).not_to be_approved
      staff_approve
      unapprove
      expect(response).to have_http_status(:ok), response.body
      expect(period.reload).not_to be_approved
    end
  end

  it "gives every reader the same answer once the request is taken back" do
    ask_for_change
    asked = review

    board_run = Struct.new(:pay_period, :company, :submission).new(period.reload, company, nil)
    board_stage = -> { FirmPayrollRunBoardQuery.new(user: staff).send(:stage_for, board_run, review) }
    expect(board_stage.call).to eq(%w[changes_requested cornerstone])
    expect { PayrollReview::RevisionService.new(pay_period: period).verify_required_approval! }
      .to raise_error(PayrollReview::RevisionService::Error, /requested changes/)
    @actor = client
    get "/api/v1/client/pay_periods", params: { status: "approved" }
    expect(response.parsed_body.fetch("pay_periods").sole).to include("client_review_status" => "changes_requested")

    take_back(asked.id)
    expect(response).to have_http_status(:ok), response.body
    shared_again = review

    @actor = client
    get "/api/v1/client/pay_periods", params: { status: "approved" }
    expect(response.parsed_body.fetch("pay_periods").sole).to include("client_review_status" => "pending", "can_decide_payroll_review" => true)
    get base
    expect(response.parsed_body.dig("pay_period", "payroll_review")).to include("status" => "pending", "change_request_open" => false)
    expect(ClientDashboardSummary.new(company: company, user: client).send(:pending_approvals).map(&:last)).to eq([ shared_again ])
    expect(PayrollReview::PackagePresenter.call(asked.reload)).to include(status: "superseded", change_request_open: false)
    expect(board_stage.call).to eq(%w[awaiting_approval approver])
    expect { PayrollReview::RevisionService.new(pay_period: period).verify_required_approval! }
      .to raise_error(PayrollReview::RevisionService::Error, /Client approval is still required/)
    expect(PayrollReview::RevisionService.new(pay_period: period.reload).send(:decision_package!, shared_again.id)).to eq(shared_again)
  end
end
