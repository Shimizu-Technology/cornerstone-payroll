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

  def firm_unapprove!
    PayPeriodLifecycleService.new(pay_period: period.reload, actor: staff).unapprove!(reason: "Making the client's change")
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
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to eq("This request was already taken back.")
    expect(review.change_request_open?).to be(true)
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
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to eq("This payroll is already approved, so there's no request to take back.")
      expect(approved.reload).to be_approved
    end

    it "refuses a draft with no request on it" do
      take_back
      plain = review
      take_back(plain.id)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to eq("There's no change request to take back on this draft.")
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

    it "says the firm has started when a newer draft is out, and keeps that draft" do
      asked = review
      firm_unapprove!
      @actor = staff
      post "#{admin}/run_payroll", params: { employee_ids: [ employee.id ], hours: { employee.id.to_s => { regular: 82, overtime: 0 } } }, as: :json
      expect(response).to have_http_status(:ok), response.body
      staff_approve
      newer = review
      expect(newer.revision).to be > asked.revision

      take_back(asked.id)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to eq("error" => started_message,
        "code" => "change_already_started")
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

    it "refuses a stale or unknown draft id" do
      asked = review
      take_back(-1)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("code")).to eq("stale_payroll_review_revision")
      expect_unchanged(asked)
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
