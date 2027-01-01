# frozen_string_literal: true

require "rails_helper"

# Automatic client status emails (TaxReturns::StageNotice): what a stage
# move records and the return's Client emails endpoints.
RSpec.describe "Api::V1::TaxPractice::TaxReturnClientEmails", type: :request do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:preparer) do
    create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_tce_preparer", name: "Pat Preparer")
  end
  let(:returns_path) { "/api/v1/tax_practice/returns" }
  let!(:stages) { as_tax_staff(organization) { TaxWorkflowStage.seed_defaults!(organization).index_by(&:platform_default_key) } }
  let!(:client) do
    as_tax_staff(organization) do
      TaxClient.create!(organization: organization, client_type: "individual", first_name: "Avery", last_name: "Sample",
        email: "avery.sample@example.test")
    end
  end
  let!(:tax_return) do
    as_tax_staff(organization) do
      TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2026, stage: stages.fetch("in_preparation"))
    end
  end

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
    release_email! if released
  end

  # Most examples send from a practice whose Tax email is released; the hold has its own examples.
  let(:released) { true }

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def headers
    tax_sign_in(preparer)
  end

  def move(stage, **params)
    post "#{returns_path}/#{tax_return.id}/transition", headers: headers, as: :json,
      params: { tax_workflow_stage_id: stage.id }.merge(params)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def notices
    as_tax_staff(organization) { TaxPracticeNotification.where(tax_return_id: tax_return.id).order(:id).to_a }
  end

  def release_email!
    ENV["TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS"] = organization.id.to_s
    ENV["PORTAL_EMAIL_NOTIFICATIONS_ENABLED"] = "true"
    ENV["PORTAL_EMAIL_TRANSPORT"] = "capture"
  end

  it "records one waiting email for a move to an emailing stage and schedules its delivery after the hold" do
    freeze_time do
      body = nil
      expect { body = move(stages.fetch("documents_pending")) }
        .to have_enqueued_job(TaxStageNoticeDeliveryJob).at(TaxReturns::StageNotice::HOLD.from_now)
      email = body.fetch("client_email")
      expect(email).to include("status" => "pending", "subject" => "We need more information for your tax return",
        "deliver_after" => TaxReturns::StageNotice::HOLD.from_now.iso8601)
      expect(email.to_json).not_to include("avery.sample")

      notice = notices.sole
      expect(notice).to have_attributes(kind: "return_update", channel: "email", status: "pending", tax_client_id: client.id,
        recipient_email: "avery.sample@example.test", created_by_id: preparer.id)
      expect(notice.metadata).to include("stage_notice" => true, "to_stage_id" => stages.fetch("documents_pending").id,
        "from_stage_id" => stages.fetch("in_preparation").id, "template" => "documents_pending")
      expect(notice.dedupe_key).to start_with("stage-entry-")
    end
  end

  it "gives an open return a new version for each change to an email its page lists, and only for those" do
    opened = lambda do
      get "#{returns_path}/#{tax_return.id}", headers: headers, params: { refresh: true }
      response.parsed_body.fetch("return").slice("version", "client_emails_version", "client_email_waiting").values
    end
    change = ->(**attributes) { as_tax_staff(organization) { TaxPracticeNotification.find(notices.last.id).update!(attributes) } }
    seen = [ opened.call ]
    move(stages.fetch("documents_pending"))
    seen << opened.call
    [ { attempts: 1, failure_reason: "The mail server didn't answer" }, { status: "failed" }, { status: "pending" }, { status: "sent" } ].each do |attributes|
      change.call(**attributes)
      seen << opened.call
    end
    as_tax_staff(organization) do
      TaxReturns::DocumentRequestNotice.enqueue(tax_return.reload, actor: preparer,
        requests: [ TaxDocumentRequest.create!(organization: organization, tax_client: client, tax_return: tax_return, label: "W-2", asked_at: Time.current) ])
    end
    seen << opened.call
    change.call(status: "skipped", skip_reason: "staff_skipped")
    seen << opened.call
    expect(seen.map(&:last)).to eq([ false, true, true, false, true, false, true, false ])
    expect(seen.map(&:first).uniq.size).to eq(8)
    expect(seen.map(&:second).uniq.size).to eq(8)

    # What the page doesn't list: a note staff keep, and another return's email.
    as_tax_staff(organization) do
      other = TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2025, stage: stages.fetch("in_preparation"))
      notices.last.dup.tap { |notice| notice.assign_attributes(tax_return: other, dedupe_key: "stage-entry-other") }.save!
      TaxPracticeNotification.create!(organization: organization, tax_client: client, tax_return: tax_return, kind: "reminder", channel: "in_app", subject: "Call them")
    end
    expect(opened.call).to eq(seen.last)
  end

  it "never emails for an internal stage" do
    expect { move(stages.fetch("in_review")) }.not_to have_enqueued_job(TaxStageNoticeDeliveryJob)
    expect(notices).to be_empty
  end

  it "records a staff skip without scheduling anything" do
    body = nil
    expect { body = move(stages.fetch("documents_pending"), skip_client_email: true) }
      .not_to have_enqueued_job(TaxStageNoticeDeliveryJob)
    expect(body.dig("client_email", "status")).to eq("skipped")
    expect(notices.sole).to have_attributes(status: "skipped", skip_reason: "staff_skipped")
  end

  describe "a skip for an email nobody agreed to (real_skip_reason)" do
    def skipped(**params)
      move(stages.fetch("documents_pending"), skip_client_email: true, **params).fetch("client_email")
    end

    it "records staff's choice when the email could have gone, and schedules nothing" do
      email = nil
      expect { email = skipped(real_skip_reason: true) }.not_to have_enqueued_job(TaxStageNoticeDeliveryJob)
      expect(email).to include("status" => "skipped", "skip_reason" => "staff_skipped")
    end

    it "records the client's missing address before staff's choice, and only when asked to" do
      as_tax_staff(organization) { client.update!(email: nil) }
      expect(skipped(real_skip_reason: true)).to include("status" => "skipped", "skip_reason" => "no_email_on_file",
        "skip_label" => "The client has no email address on file")
      move(stages.fetch("in_preparation"))
      # Without real_skip_reason it is staff's choice, as it always was.
      expect(skipped).to include("skip_reason" => "staff_skipped")
    end

    it "records the reasons only the preview and the delivery know" do
      allow(TaxReturns::DocumentRequestNotice).to receive(:covers?).and_return(true)
      expect(skipped(real_skip_reason: true)).to include("skip_reason" => "document_request_covers_it")
    end

    it "never turns an email on, or off, by itself" do
      expect(move(stages.fetch("documents_pending"), real_skip_reason: true).fetch("client_email")).to include("status" => "pending")
    end

    context "when the practice's Tax email is still on hold" do
      let(:released) { false }

      it "records the hold before staff's choice, and audits it" do
        expect(skipped(real_skip_reason: true)).to include("skip_reason" => "email_on_hold")
        expect(tax_audit_entries.map(&:action)).to include("tax_stage_notice#held")
      end
    end
  end

  it "sends only the latest email when the return moves again inside the hold, emailing stage or not" do
    move(stages.fetch("documents_pending"))
    move(stages.fetch("intake_received"))
    first, second = notices
    expect(first).to have_attributes(status: "skipped", skip_reason: "replaced_by_later_move")
    expect(second).to have_attributes(status: "pending", subject: "We received your documents")

    move(stages.fetch("in_preparation"))
    expect(notices.map(&:status)).to eq(%w[skipped skipped])
    expect(notices.last.skip_reason).to eq("replaced_by_later_move")
  end

  it "records one email per stage entry however often it is enqueued, and a new one only after leaving and re-entering" do
    move(stages.fetch("documents_pending"))
    again = as_tax_staff(organization) do
      reloaded = TaxReturn.find(tax_return.id)
      TaxReturns::StageNotice.enqueue_for(reloaded, from: stages.fetch("in_preparation"), to: stages.fetch("documents_pending"),
        actor: preparer)
    end
    expect(again.id).to eq(notices.sole.id)
    expect(notices.sole.status).to eq("pending")

    move(stages.fetch("in_preparation"))
    move(stages.fetch("documents_pending"))
    expect(notices.map(&:status)).to eq(%w[skipped pending])
    expect(notices.map(&:dedupe_key).uniq.size).to eq(2)
  end

  it "records why the client won't be emailed: client set to no email, return set to no email, or no address" do
    as_tax_staff(organization) { client.update!(notification_preference: "none") }
    move(stages.fetch("documents_pending"))
    expect(notices.last).to have_attributes(status: "skipped", skip_reason: "client_emails_off")

    as_tax_staff(organization) { client.update!(notification_preference: "email", email: nil) }
    move(stages.fetch("intake_received"))
    expect(notices.last).to have_attributes(status: "skipped", skip_reason: "no_email_on_file", recipient_email: nil)

    as_tax_staff(organization) { client.update!(email: "avery.sample@example.test") }
    patch "#{returns_path}/#{tax_return.id}/client_emails/settings", headers: headers, as: :json, params: { client_emails_off: true }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("client_emails_off" => true)
    move(stages.fetch("documents_pending"))
    expect(notices.last).to have_attributes(status: "skipped", skip_reason: "return_emails_off")
  end

  it "records the email as skipped when the client's own portal login says don't email" do
    as_tax_staff(organization) do
      user = create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_tce_portal")
      TaxClientAccountLink.create!(organization: organization, tax_client: client, user: user, relationship: "self",
        status: "active", notification_preference: "none", accepted_at: Time.current)
    end
    move(stages.fetch("documents_pending"))
    expect(notices.sole).to have_attributes(status: "skipped", skip_reason: "client_portal_emails_off")
    get "#{returns_path}/#{tax_return.id}/client_emails", headers: headers
    expect(response.parsed_body).to include("client_wants_email" => false)
  end

  context "when the practice's Tax email is still on hold" do
    let(:released) { false }

    it "records the email as skipped at once, schedules nothing, and audits the hold" do
      body = nil
      expect { body = move(stages.fetch("documents_pending")) }.not_to have_enqueued_job(TaxStageNoticeDeliveryJob)
      expect(body.dig("client_email", "status")).to eq("skipped")
      expect(notices.sole).to have_attributes(status: "skipped", skip_reason: "email_on_hold")
      expect(tax_audit_entries.map(&:action)).to include("tax_stage_notice#held")
    end
  end

  describe "races" do
    def call_enqueue(from:, to:)
      as_tax_staff(organization) do
        TaxReturns::StageNotice.enqueue_for(TaxReturn.find(tax_return.id), from: from, to: to, actor: preparer)
      end
    end

    it "records nothing for a stale caller whose return has already moved on, and keeps the valid email waiting" do
      move(stages.fetch("documents_pending"))
      move(stages.fetch("intake_received"))
      valid = notices.last
      expect(valid).to have_attributes(status: "pending", subject: "We received your documents")

      # A late caller still thinks the return just entered "documents pending".
      stale = nil
      expect { stale = call_enqueue(from: stages.fetch("in_preparation"), to: stages.fetch("documents_pending")) }
        .not_to(change { notices.size })
      expect(stale).to be_nil
      expect(valid.reload.status).to eq("pending")
    end

    it "returns the same waiting email to a second caller for one stage entry without skipping it" do
      first = move(stages.fetch("documents_pending")).fetch("client_email")
      second = nil
      expect { second = call_enqueue(from: stages.fetch("in_preparation"), to: stages.fetch("documents_pending")) }
        .not_to have_enqueued_job(TaxStageNoticeDeliveryJob)
      expect(second.id).to eq(first.fetch("id"))
      expect(notices.sole).to have_attributes(status: "pending", skip_reason: nil)
    end
  end

  describe "bulk moves (enqueue_for_many)" do
    let(:to) { stages.fetch("documents_pending") }
    let(:second_client) do
      as_tax_staff(organization) do
        TaxClient.create!(organization: organization, client_type: "individual", first_name: "Blair", last_name: "Example",
          email: "blair.example@example.test")
      end
    end
    let(:other) do
      as_tax_staff(organization) do
        TaxReturn.create!(organization: organization, tax_client: second_client, tax_year: 2026, stage: stages.fetch("in_preparation"))
      end
    end

    # Moves the returns like a bulk action does, then records their emails.
    def bulk_move(returns)
      as_tax_staff(organization) do
        returns.each do |item|
          reloaded = TaxReturn.find(item.id)
          reloaded.update!(stage: to)
          TaxReturnWorkflowEvent.record_return_changes!(reloaded, actor: preparer)
        end
        moves = returns.map { |item| [ TaxReturn.find(item.id), stages.fetch("in_preparation") ] }
        TaxReturns::StageNotice.enqueue_for_many(moves, to: to, actor: preparer)
      end
    end

    it "records every return with one batch of delivery jobs" do
      expect(ActiveJob).to receive(:perform_all_later).once.and_call_original
      results = nil
      expect { results = bulk_move([ tax_return, other ]) }.to have_enqueued_job(TaxStageNoticeDeliveryJob).exactly(2).times
      expect(results.map(&:status)).to eq(%w[pending pending])
    end

    it "locks the returns in one id-ordered query and answers in the caller's order" do
      locks = []
      callback = ->(*, payload) { locks << payload[:sql] if payload[:sql].match?(/FROM "tax_returns".*FOR UPDATE/m) }
      results = nil
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        # Higher id first: a second bulk move listing them the other way round must lock in the same order.
        results = bulk_move([ other, tax_return ])
      end
      expect(locks.size).to eq(1)
      expect(locks.sole).to match(/ORDER BY "tax_returns"\."id" ASC/)
      expect(results.map(&:tax_return_id)).to eq([ other.id, tax_return.id ])
    end

    it "records an address the notification table can't take as skipped, and still records the rest" do
      # TaxClient accepts this address; the email table doesn't.
      as_tax_staff(organization) { second_client.update!(email: "user@localhost") }
      results = bulk_move([ tax_return, other ])
      expect(results.map(&:status)).to eq(%w[pending skipped])
      expect(results.last).to have_attributes(skip_reason: "email_address_unusable")
    end

    it "records a row that fails to save as skipped without undoing the batch or the move" do
      allow(TaxPracticeNotification).to receive(:create!).and_wrap_original do |original, **attributes|
        if attributes[:tax_return].id == other.id && attributes[:status] == "pending"
          raise ActiveRecord::StatementInvalid, "simulated failure"
        end

        original.call(**attributes)
      end
      results = bulk_move([ tax_return, other ])
      expect(results.map(&:status)).to eq(%w[pending skipped])
      expect(results.last).to have_attributes(skip_reason: "not_recorded", recipient_email: nil)
      expect(as_tax_staff(organization) { TaxReturn.find(other.id).tax_workflow_stage_id }).to eq(to.id)
    end

    # The stage moves only, without recording any email.
    def move_only(returns)
      as_tax_staff(organization) do
        returns.uniq(&:id).each do |item|
          reloaded = TaxReturn.find(item.id)
          reloaded.update!(stage: to)
          TaxReturnWorkflowEvent.record_return_changes!(reloaded, actor: preparer)
        end
      end
    end

    def enqueue_many(entries)
      as_tax_staff(organization) do
        moves = entries.map { |item| item && [ TaxReturn.find(item.id), stages.fetch("in_preparation") ] }
        TaxReturns::StageNotice.enqueue_for_many(moves.map { |move| move || [ nil, nil ] }, to: to, actor: preparer)
      end
    end

    def stored_notices
      as_tax_staff(organization) { TaxPracticeNotification.where(kind: TaxReturns::StageNotice::KIND).order(:id).to_a }
    end

    it "keeps the returns after a row whose database error aborted its savepoint" do
      # Created last, so the bad row comes before it in id order.
      later = as_tax_staff(organization) do
        TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2025, stage: stages.fetch("in_preparation"))
      end
      allow(TaxPracticeNotification).to receive(:create!).and_wrap_original do |original, **attributes|
        # A real database error: without its own savepoint, every later statement in the batch would fail.
        TaxPracticeNotification.connection.execute("SELECT 1/0") if attributes[:tax_return].id == other.id && attributes[:status] == "pending"
        original.call(**attributes)
      end
      expect(Rails.error).to receive(:report).with(an_instance_of(ActiveRecord::StatementInvalid), hash_including(handled: true)).once
      move_only([ tax_return, other, later ])
      results = nil
      expect { results = enqueue_many([ tax_return, other, later ]) }.to have_enqueued_job(TaxStageNoticeDeliveryJob).exactly(2).times

      expect(results.map(&:status)).to eq(%w[pending skipped pending])
      expect(stored_notices.map { |notice| [ notice.tax_return_id, notice.status, notice.skip_reason ] }).to contain_exactly(
        [ tax_return.id, "pending", nil ], [ other.id, "skipped", "not_recorded" ], [ later.id, "pending", nil ]
      )
    end

    it "answers an empty list with no notices and no delivery jobs" do
      expect(ActiveJob).not_to receive(:perform_all_later)
      expect(as_tax_staff(organization) { TaxReturns::StageNotice.enqueue_for_many([], to: to, actor: preparer) }).to eq([])
      expect(stored_notices).to be_empty
    end

    it "gives a return listed twice one notice at both places, one delivery job and no error report" do
      move_only([ tax_return, other ])
      expect(Rails.error).not_to receive(:report)
      results = nil
      expect { results = enqueue_many([ tax_return, other, tax_return ]) }.to have_enqueued_job(TaxStageNoticeDeliveryJob).exactly(2).times

      expect(results.map(&:tax_return_id)).to eq([ tax_return.id, other.id, tax_return.id ])
      expect(results.first.id).to eq(results.last.id)
      expect(stored_notices.map(&:tax_return_id)).to contain_exactly(tax_return.id, other.id)
    end

    it "decides each return by its own client in a mixed batch, and leaves a missing entry empty" do
      same_client = as_tax_staff(organization) do
        TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2025, stage: stages.fetch("in_preparation"))
      end
      as_tax_staff(organization) { second_client.update!(notification_preference: "none") }
      move_only([ tax_return, other, same_client ])
      results = enqueue_many([ tax_return, other, nil, same_client ])

      expect(results[2]).to be_nil
      expect(results.compact.map { |notice| [ notice.tax_return_id, notice.status, notice.skip_reason ] }).to eq([
        [ tax_return.id, "pending", nil ], [ other.id, "skipped", "client_emails_off" ], [ same_client.id, "pending", nil ]
      ])
      expect(results.compact.map(&:recipient_email)).to eq([ "avery.sample@example.test", "blair.example@example.test", "avery.sample@example.test" ])
    end

    it "finds the organization from the first return present when the list starts with an empty entry" do
      move_only([ tax_return ])
      results = nil
      expect { results = enqueue_many([ nil, tax_return ]) }.to have_enqueued_job(TaxStageNoticeDeliveryJob).once
      expect(results.first).to be_nil
      expect(results.last).to have_attributes(tax_return_id: tax_return.id, status: "pending")
    end

    it "answers a list of only empty entries with one empty answer each and no delivery jobs" do
      expect(ActiveJob).not_to receive(:perform_all_later)
      results = as_tax_staff(organization) { TaxReturns::StageNotice.enqueue_for_many([ [ nil, nil ], [ nil, nil ] ], to: to, actor: preparer) }
      expect(results).to eq([ nil, nil ])
      expect(stored_notices).to be_empty
    end

    it "skips a waiting \"we need more from you\" email when a later bulk move takes the return elsewhere" do
      move(stages.fetch("documents_pending"))
      waiting = notices.sole
      expect(waiting).to have_attributes(status: "pending", subject: "We need more information for your tax return")

      as_tax_staff(organization) do
        reloaded = TaxReturn.find(tax_return.id)
        reloaded.update!(stage: stages.fetch("intake_received"))
        TaxReturnWorkflowEvent.record_return_changes!(reloaded, actor: preparer)
        TaxReturns::StageNotice.enqueue_for_many([ [ reloaded, stages.fetch("documents_pending") ] ],
          to: stages.fetch("intake_received"), actor: preparer)
      end
      expect(as_tax_staff(organization) { waiting.reload }).to have_attributes(status: "skipped", skip_reason: "replaced_by_later_move")
      expect(notices.last).to have_attributes(status: "pending", subject: "We received your documents")
    end
  end

  it "still answers 200 for a move when the delivery job can't be queued after commit" do
    allow(ActiveJob).to receive(:perform_all_later).and_raise(StandardError, "queue unavailable")
    expect(Rails.error).to receive(:report).with(an_instance_of(StandardError), hash_including(handled: true)).at_least(:once)
    body = move(stages.fetch("documents_pending"))
    expect(body.dig("return", "stage", "id")).to eq(stages.fetch("documents_pending").id)
    # The sweep picks the waiting email up later.
    expect(notices.sole).to have_attributes(status: "pending")
  end

  it "honours \"Don't email me\" from a business owner's portal login at the client's address" do
    business = as_tax_staff(organization) do
      TaxClient.create!(organization: organization, client_type: "business", business_name: "Example Harbor LLC",
        email: "owner@example.test")
    end
    owner = create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_tce_owner")
    as_tax_staff(organization) do
      TaxClientAccountLink.create!(organization: organization, tax_client: business, user: owner, relationship: "business_owner",
        authorization_basis: "entity_officer", invited_email: "Owner@Example.test", status: "active",
        notification_preference: "none", accepted_at: Time.current)
      expect(TaxReturns::StageNotice.portal_email_choice(business)).to eq("none")
      expect(TaxReturns::StageNotice.recipient_skip_reason(TaxReturn.new(client_emails_off: false), business, client_must_act: true))
        .to eq("client_portal_emails_off")
      # An officer invited at another address doesn't speak for this one.
      business.update!(email: "office@example.test")
      expect(TaxReturns::StageNotice.portal_email_choice(business)).to eq("email")
    end
  end

  describe "a client who only wants emails when there is something to do" do
    let(:portal_user) { create(:user, organization: organization, company: nil, role: :tax_client, clerk_id: "user_tce_portal") }

    before do
      as_tax_staff(organization) do
        TaxClientAccountLink.create!(organization: organization, tax_client: client, user: portal_user, relationship: "self",
          status: "active", notification_preference: "action_needed", accepted_at: Time.current)
      end
    end

    it "emails for a stage with something to do or a ready return, by its portal action and never its name" do
      as_tax_staff(organization) do
        # A firm's own names: the quiet one has no portal action, the other one does.
        stages.fetch("intake_received").update!(name: "Ready to sign (not yet)")
        stages.fetch("ready_to_sign").update!(name: "Step five", requires_review_before_entry: false)
      end
      move(stages.fetch("intake_received"))
      expect(notices.last).to have_attributes(status: "skipped", skip_reason: "client_portal_action_only")
      %w[documents_pending ready_to_sign].each do |key|
        move(stages.fetch(key))
        expect(notices.last).to have_attributes(status: "pending", skip_reason: nil)
      end
    end

    it "tells staff before the move, and on the return" do
      get "#{returns_path}/#{tax_return.id}/client_emails/preview", headers: headers,
        params: { tax_workflow_stage_id: stages.fetch("intake_received").id }
      expect(response.parsed_body.fetch("preview")).to include("will_email" => false, "skip_reason" => "client_portal_action_only",
        "skip_label" => "The client only wants emails when they need to do something or their return is ready")
      get "#{returns_path}/#{tax_return.id}/client_emails", headers: headers
      expect(response.parsed_body).to include("client_wants_email" => true, "client_wants_action_emails_only" => true)
    end
  end

  describe "preview" do
    let(:released) { false }

    def preview(stage)
      get "#{returns_path}/#{tax_return.id}/client_emails/preview", headers: headers, params: { tax_workflow_stage_id: stage.id }
      expect(response).to have_http_status(:ok), response.body
      response.parsed_body.fetch("preview")
    end

    it "shows the subject staff will send, and why not when it can't go" do
      expect(preview(stages.fetch("in_review"))).to include("will_email" => false, "subject" => nil)
      expect(preview(stages.fetch("ready_to_sign"))).to include("will_email" => false, "skip_reason" => "email_on_hold",
        "subject" => "Your tax return is ready for your review and signature")

      release_email!
      expect(preview(stages.fetch("ready_to_sign"))).to include("will_email" => true, "skip_reason" => nil, "hold_minutes" => 5)

      as_tax_staff(organization) { tax_return.update!(base_fee_cents: 15_000) }
      expect(preview(stages.fetch("ready_for_pickup"))).to include("subject" => "Your tax return is ready: balance due")

      as_tax_staff(organization) { client.update!(notification_preference: "none") }
      expect(preview(stages.fetch("ready_to_sign"))).to include("will_email" => false, "skip_reason" => "client_emails_off",
        "skip_label" => "The client is set to no email")
    end
  end

  describe "history and stopping an email" do
    it "lists the return's client emails without addresses and stops one still waiting" do
      move(stages.fetch("documents_pending"))
      get "#{returns_path}/#{tax_return.id}/client_emails", headers: headers
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body).to include("client_emails_off" => false, "client_wants_email" => true, "client_has_email" => true)
      expect(body.fetch("client_emails").sole).to include("status" => "pending")
      expect(body.to_json).not_to include("example.test")

      id = notices.sole.id
      post "#{returns_path}/#{tax_return.id}/client_emails/#{id}/skip", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("email")).to include("status" => "skipped", "skip_reason" => "staff_skipped",
        "skip_label" => "Staff chose not to email the client")
      expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", resource_type: "TaxPracticeNotification")

      post "#{returns_path}/#{tax_return.id}/client_emails/#{id}/skip", headers: headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("code")).to eq("client_email_already_settled")
    end

    it "refuses another return's email and an invalid switch value" do
      other = as_tax_staff(organization) do
        TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2025, stage: stages.fetch("in_preparation"))
      end
      move(stages.fetch("documents_pending"))
      post "#{returns_path}/#{other.id}/client_emails/#{notices.sole.id}/skip", headers: headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("code")).to eq("client_email_not_found")
      expect(notices.sole.status).to eq("pending")

      patch "#{returns_path}/#{tax_return.id}/client_emails/settings", headers: headers, as: :json, params: { client_emails_off: "" }
      expect(response).to have_http_status(:unprocessable_content)
    end
  end
end
