# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Forms tracker bulk W-9 invites", type: :request do
  include EmployeeLinkHelpers
  include W9SpecHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, name: "Example Builders") }
  let(:staff) { create(:user, company: company, role: :admin, clerk_id: "user_w9_bulk_staff") }
  let(:manager) { client_user("user_w9_bulk_manager") }
  let(:viewer) { client_user("user_w9_bulk_viewer", client_access_level: "viewer") }

  def client_user(clerk_id, owner: company, **attributes)
    create(:user, company: owner, role: :client, clerk_id: clerk_id, **attributes).tap do |user|
      CompanyAssignment.create!(user: user, company: owner)
    end
  end

  def base(actor, target = company)
    "/api/v1/#{actor.client? ? 'client' : 'admin'}/forms_tracker/#{target.id}"
  end

  def headers(actor, target = company)
    bearer(actor.clerk_id).merge("X-Company-Id" => target.id.to_s)
  end

  def data
    response.parsed_body.fetch("data")
  end

  def contractors(count, prefix: "contractor")
    Array.new(count) do |index|
      create(:employee, :contractor, company: company, first_name: "Contractor", last_name: format("Number %02d", index),
        email: "#{prefix}#{index}@example.test", phone: "671-555-#{format('%04d', index)}")
    end
  end

  def preview(actor, ids)
    post "#{base(actor)}/preview", headers: headers(actor), params: { employee_ids: ids, form_kind: "w9" }, as: :json
  end

  # Previews, then starts with the preview's key, as the review screen does.
  def start_w9(actor, ids, key: SecureRandom.uuid, confirmed: true, confirmation_key: nil)
    preview(actor, ids)
    confirmation_key ||= data["confirmation_key"] if response.successful?
    post "#{base(actor)}/batches", headers: headers(actor), as: :json,
      params: { employee_ids: ids, request_key: key, form_kind: "w9", email_binding_confirmed: confirmed,
                confirmation_key: confirmation_key }
  end

  def rows_for(actor)
    get base(actor), headers: headers(actor)
    expect(response).to have_http_status(:ok), response.body
    data["rows"].to_h { |row| [ [ row["employee_id"], row["form"] ], row ] }
  end

  around(:each, :guam_morning) do |example|
    morning = PayrollBusinessClock.today.in_time_zone(PayrollBusinessClock.zone).change(hour: 10)
    travel_to(morning) { example.run }
  end

  before do
    stub_w9_fingerprint_key!
    TenantScope.with_company(company.id) { enable_w9_digital!(company, staff) }
    create_approved_w9_ceremony!
    allow(W9Notifications::InviteEmail).to receive(:deliver_invite).and_wrap_original do |_original, invite:, token:|
      expect(token).to be_present
      invite.update_columns(delivery_status: "sent")
      :sent
    end
    allow(MfaPolicy).to receive(:recently_verified_second_factor?).and_return(true)
  end

  it "sends W-9 links to a batch of contractors after the sender confirms their masked emails" do
    people = contractors(3)
    preview(manager, people.map(&:id))
    expect(response).to have_http_status(:ok)
    expect(data).to include("form_kind" => "w9", "email_confirmation_required" => true, "daily_remaining" => 200)
    expect(data["recipients"].map { |row| row["masked_email"] }).to eq(%w[c••••@example.test] * 3)
    expect(data["confirmation_key"]).to match(/\A\d+\.[0-9a-f]{64}\z/)
    expect(response.body).not_to include("contractor0@example.test")

    start_w9(manager, people.map(&:id))
    expect(response).to have_http_status(:accepted)
    expect(data).to include("form_kind" => "w9", "status" => "running")
    batch = OnboardingFormBatch.find(data["id"])
    expect(batch.sends.pluck(:recipient_email_digest)).to all(match(/\A[0-9a-f]{64}\z/))

    # While it runs, each row says it's going out and is held from another batch.
    rows = rows_for(manager)
    expect(rows[[ people.first.id, "w9" ]]).to include("request_line" => "Sending…", "awaiting_worker" => true)
    expect(rows[[ people.first.id, "w9" ]]["open_request_on"]).to be_present
    expect(rows[[ people.first.id, "w9" ]]["next_action"]).not_to start_with("Send")

    perform_enqueued_jobs
    expect(batch.reload).to have_attributes(status: "finished")
    expect(OnboardingForms::Batch.counts(batch)).to include(sent: 3, queued: 0)
    invites = EmployeeW9Invite.where(company: company).order(:id)
    expect(invites.map(&:employee_id)).to match_array(people.map(&:id))
    expect(invites).to all(have_attributes(status: "pending", invited_by_id: manager.id, email_binding_confirmed_by_id: manager.id))
    expect(batch.sends.map(&:employee_w9_invite_id)).to match_array(invites.map(&:id))
    expect(batch.sends).to all(have_attributes(channel: "w9_link", wording: "w9_required", status: "sent"))
    expect(AuditLog.where(company_id: company.id, action: "onboarding_form#batch_started").last.metadata)
      .to include("form_kind" => "w9", "email_binding_confirmed" => true)
    expect(AuditLog.where(company_id: company.id, action: "onboarding_form#w9_invite_sent").count).to eq(3)

    # After it, the rows show the open link and the batch reads W-9.
    rows = rows_for(manager)
    expect(rows[[ people.first.id, "w9" ]]).to include("awaiting_worker" => true, "request_line" => start_with("W-9 link sent"),
      "send_block" => nil, "default_selected" => false)
    expect(data["batch"]).to include("form_kind" => "w9", "status" => "finished")
    expect(data["daily_remaining_w9"]).to eq(197)
    expect(data["permissions"]).to include("can_send_w9" => true)
  end

  it "leaves people out with their reasons" do
    ready = contractors(1).first
    no_email = create(:employee, :contractor, company: company, email: nil)
    bounced = create(:employee, :contractor, company: company, email: "bounced@example.test")
    open_link = create(:employee, :contractor, company: company, email: "open.link@example.test")
    on_file = create(:employee, :contractor, company: company, email: "on.file@example.test")
    on_file.update_columns(w9_on_file: true)
    w2 = create(:employee, company: company, email: "w2.worker@example.test")
    TenantScope.with_company(company.id) do
      [ [ bounced, "revoked", "bounced" ], [ open_link, "pending", "delivered" ] ].each do |person, status, delivery|
        EmployeeW9Invite.create!(company: company, employee: person, invited_by: staff, recipient_email: person.email,
          email_binding_confirmed_at: Time.current, email_binding_confirmed_by: staff, token_digest: SecureRandom.hex(32),
          status: "pending", expires_at: 7.days.from_now).update_columns(status: status, delivery_status: delivery,
            revoke_reason: (status == "revoked" ? "reissued" : nil), revoked_at: (Time.current if status == "revoked"))
      end
    end

    ids = [ ready, no_email, bounced, open_link, on_file, w2 ].map(&:id)
    preview(manager, ids)
    expect(response).to have_http_status(:ok)
    expect(data["recipients"].map { |row| row["employee_id"] }).to eq([ ready.id ])
    reasons = data["excluded"].to_h { |row| [ row["employee_id"], [ row["reason_code"], row["reason"] ] ] }
    expect(reasons[no_email.id]).to eq([ "no_email", "Add email first" ])
    expect(reasons[bounced.id]).to eq([ "bounced", "Email bounced or was marked spam" ])
    expect(reasons[open_link.id].first).to eq("already_asked")
    expect(reasons[open_link.id].last).to start_with("W-9 link already sent")
    expect(reasons[on_file.id]).to eq([ "on_file", "W-9 already on file" ])
    expect(reasons[w2.id]).to eq([ "not_contractor", "Not an active contractor" ])

    start_w9(manager, ids)
    expect(response).to have_http_status(:accepted)
    batch = OnboardingFormBatch.find(data["id"])
    expect(batch.exclusions.map { |row| row["reason_code"] })
      .to contain_exactly("no_email", "bounced", "already_asked", "on_file", "not_contractor")
    perform_enqueued_jobs
    expect(EmployeeW9Invite.where(employee: [ no_email, bounced, on_file, w2 ], status: "pending")).to be_empty
    expect(EmployeeW9Invite.where(employee: open_link).count).to eq(1)
  end

  it "needs the sender's confirmation of the exact addresses reviewed" do
    people = contractors(2)
    start_w9(manager, people.map(&:id), confirmed: false)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to eq(OnboardingForms::W9Batch::CONFIRM_FIRST)

    # An address changed after the review: the key no longer matches.
    preview(manager, people.map(&:id))
    key = data["confirmation_key"]
    people.first.update_columns(email: "changed@example.test")
    post "#{base(manager)}/batches", headers: headers(manager), as: :json,
      params: { employee_ids: people.map(&:id), request_key: SecureRandom.uuid, form_kind: "w9",
                email_binding_confirmed: true, confirmation_key: key }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to eq(OnboardingForms::W9Batch::CHANGED_SINCE_REVIEW)

    # Another sender's key isn't this sender's confirmation.
    preview(staff, people.map(&:id))
    post "#{base(manager)}/batches", headers: headers(manager), as: :json,
      params: { employee_ids: people.map(&:id), request_key: SecureRandom.uuid, form_kind: "w9",
                email_binding_confirmed: true, confirmation_key: data["confirmation_key"] }
    expect(response).to have_http_status(:unprocessable_content)
    expect(OnboardingFormBatch.count + EmployeeW9Invite.count).to eq(0)
  end

  it "skips anyone whose address changed after the batch started" do
    people = contractors(2)
    start_w9(manager, people.map(&:id))
    batch = OnboardingFormBatch.find(data["id"])
    people.first.update_columns(email: "someone.else@example.test")
    perform_enqueued_jobs

    changed = batch.sends.find_by(employee: people.first)
    expect(changed).to have_attributes(status: "skipped", reason_code: "email_changed",
      message: OnboardingForms::W9Batch::EMAIL_CHANGED)
    expect(EmployeeW9Invite.where(employee: people.first)).to be_empty
    expect(EmployeeW9Invite.where(employee: people.second).count).to eq(1)
  end

  it "binds each send to the address in the confirmed plan, never one edited after the key was checked" do
    people = contractors(2)
    target = people.first
    allow(OnboardingForms::W9Batch).to receive(:verify_confirmation!).and_wrap_original do |original, *args, **kwargs|
      original.call(*args, **kwargs).tap do
        # An edit that commits after the key matched, before the sends are recorded.
        Employee.where(id: target.id).update_all(email: "edited.after.review@example.test")
      end
    end
    start_w9(manager, people.map(&:id))
    expect(response).to have_http_status(:accepted)
    batch = OnboardingFormBatch.find(data["id"])
    expected = OnboardingForms::W9Batch.email_digest(company.id, target.id, "contractor0@example.test")
    expect(batch.sends.find_by(employee: target).recipient_email_digest).to eq(expected)

    perform_enqueued_jobs
    expect(batch.sends.find_by(employee: target)).to have_attributes(status: "skipped", reason_code: "email_changed")
    expect(EmployeeW9Invite.where(employee: target)).to be_empty
    expect(EmployeeW9Invite.where(recipient_email: "edited.after.review@example.test")).to be_empty
    expect(EmployeeW9Invite.where(employee: people.second).count).to eq(1)
  end

  it "refuses a review more than 30 minutes old" do
    people = contractors(1)
    preview(manager, people.map(&:id))
    key = data["confirmation_key"]
    travel(OnboardingForms::W9Batch::KEY_LIFETIME + 1.minute) do
      post "#{base(manager)}/batches", headers: headers(manager), as: :json,
        params: { employee_ids: people.map(&:id), request_key: SecureRandom.uuid, form_kind: "w9",
                  email_binding_confirmed: true, confirmation_key: key }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq(OnboardingForms::W9Batch::REVIEW_EXPIRED)
    end
    # A key whose time was moved forward no longer matches.
    forged = key.sub(/\A\d+/) { |issued| (issued.to_i + 600).to_s }
    post "#{base(manager)}/batches", headers: headers(manager), as: :json,
      params: { employee_ids: people.map(&:id), request_key: SecureRandom.uuid, form_kind: "w9",
                email_binding_confirmed: true, confirmation_key: forged }
    expect(response.parsed_body["error"]).to eq(OnboardingForms::W9Batch::CHANGED_SINCE_REVIEW)
    expect(OnboardingFormBatch.where(company: company)).to be_empty
  end

  it "replays a start only as the same form kind" do
    people = contractors(1)
    key = SecureRandom.uuid
    start_w9(manager, people.map(&:id), key: key)
    expect(response).to have_http_status(:accepted)
    post "#{base(manager)}/batches", headers: headers(manager), as: :json, params: { employee_ids: people.map(&:id), request_key: key }
    expect(response).to have_http_status(:unprocessable_content)
    expect(OnboardingFormBatch.where(company: company).count).to eq(1)
  end

  it "never replaces a single W-9 link sent after the batch started" do
    people = contractors(2)
    start_w9(manager, people.map(&:id))
    batch = OnboardingFormBatch.find(data["id"])
    single = TenantScope.with_company(company.id) do
      EmployeeW9Invite.create!(company: company, employee: people.first, invited_by: staff, recipient_email: people.first.email,
        email_binding_confirmed_at: Time.current, email_binding_confirmed_by: staff, token_digest: SecureRandom.hex(32),
        status: "pending", expires_at: 7.days.from_now)
    end
    perform_enqueued_jobs

    expect(batch.sends.find_by(employee: people.first)).to have_attributes(status: "skipped", reason_code: "already_asked",
      employee_w9_invite_id: nil)
    expect(single.reload).to have_attributes(status: "pending")
    expect(EmployeeW9Invite.where(employee: people.first).count).to eq(1)
    expect(batch.sends.find_by(employee: people.second)).to have_attributes(status: "sent")
  end

  it "checks for an open link again under the contractor's lock" do
    person = contractors(1).first
    TenantScope.with_company(company.id) do
      EmployeeW9Invite.create!(company: company, employee: person, invited_by: staff, recipient_email: person.email,
        email_binding_confirmed_at: Time.current, email_binding_confirmed_by: staff, token_digest: SecureRandom.hex(32),
        status: "pending", expires_at: 7.days.from_now)
      expect do
        W9InviteService.create!(company: company, employee: person, actor: manager, recipient_email: person.email,
          email_binding_confirmed: true, skip_if_open: true)
      end.to raise_error(W9InviteService::Error) { |error| expect(error.code).to eq("w9_link_open") }
    end
    expect(EmployeeW9Invite.where(employee: person).pluck(:status)).to eq(%w[pending])
  end

  it "counts a delivered or delayed email as sent" do
    allow(W9Notifications::InviteEmail).to receive(:deliver_invite).and_wrap_original do |_original, invite:, token:|
      expect(token).to be_present
      invite.update_columns(delivery_status: "delivered")
      :delivered
    end
    people = contractors(1)
    start_w9(manager, people.map(&:id))
    batch = OnboardingFormBatch.find(data["id"])
    perform_enqueued_jobs
    expect(batch.sends.first).to have_attributes(status: "sent", email_status: "delivered")
    expect(batch.sends.first.sent_at).to be_present
  end

  it "reads a send finished as unconfirmed as sent once its email's result comes in" do
    people = contractors(1)
    start_w9(manager, people.map(&:id))
    batch = OnboardingFormBatch.find(data["id"])
    send = batch.sends.first
    send.update_columns(status: "failed", reason_code: "unconfirmed", message: "synthetic unconfirmed", sent_at: nil)
    OnboardingForms::W9Batch.record_result!(send, batch, "sent")
    expect(send.reload).to have_attributes(status: "sent", reason_code: nil, message: nil, email_status: "sent")
    expect(send.sent_at).to be_present
  end

  it "closes a link the batch issued even when its email was skipped" do
    people = contractors(1)
    start_w9(manager, people.map(&:id))
    batch = OnboardingFormBatch.find(data["id"])
    send = batch.sends.first
    OnboardingForms::W9Batch.deliver!(send, batch)
    invite = EmployeeW9Invite.find(send.reload.employee_w9_invite_id)
    send.update_columns(status: "skipped", email_status: "skipped", sent_at: nil)

    post "#{base(manager)}/batches/#{batch.id}/cancel", headers: headers(manager), as: :json
    expect(response).to have_http_status(:ok)
    expect(invite.reload).to have_attributes(status: "revoked", revoke_reason: "cancelled")
    expect(send.reload.status).to eq("revoked")
  end

  it "runs W-9 batches on their own job class, and W-4 batches on theirs" do
    start_w9(manager, contractors(1).map(&:id))
    expect(OnboardingFormW9BatchJob).to have_been_enqueued.with(company.id, data["id"])
    w4_batch = OnboardingFormBatch.create!(company: company, form_kind: "w4", request_key: SecureRandom.uuid, status: "finished",
      started_by: staff, selected_count: 1, started_at: Time.current, finished_at: Time.current)
    expect(OnboardingForms::Batch.job_for(w4_batch)).to eq(OnboardingFormBatchJob)
    expect(OnboardingForms::Batch.job_for(OnboardingFormBatch.find(data["id"]))).to eq(OnboardingFormW9BatchJob)
    # The W-9 job never works a W-4 batch.
    OnboardingFormBatch.where(id: data["id"]).update_all(status: "finished", finished_at: Time.current)
    w4_batch.update_columns(status: "running", finished_at: nil)
    expect(OnboardingForms::Batch).not_to receive(:process!)
    OnboardingFormW9BatchJob.perform_now(company.id, w4_batch.id)
  end

  describe "while a deploy rolls out" do
    let(:cache) { ActiveSupport::Cache::MemoryStore.new }

    before do
      allow(Rails).to receive(:cache).and_return(cache)
      allow(OnboardingForms::W9BulkReadiness).to receive(:active?).and_return(true)
    end

    it "refuses bulk W-9 until both web and worker have run this code for 15 minutes" do
      people = contractors(1)
      rows = rows_for(manager) # marks the web
      expect(data["w9_unavailable"]).to eq(OnboardingForms::W9BulkReadiness::NOT_READY)
      expect(rows[[ people.first.id, "w9" ]]["send_block"]).to eq(OnboardingForms::W9BulkReadiness::NOT_READY)
      preview(manager, people.map(&:id))
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq(OnboardingForms::W9BulkReadiness::NOT_READY)

      OnboardingFormCancelRevocationJob.perform_now # marks the worker
      travel(OnboardingForms::W9BulkReadiness::GRACE - 1.minute) do
        preview(manager, people.map(&:id))
        expect(response).to have_http_status(:unprocessable_content)
      end
      travel(OnboardingForms::W9BulkReadiness::GRACE + 1.minute) do
        allow(MfaPolicy).to receive(:recently_verified_second_factor?).and_return(true)
        start_w9(manager, people.map(&:id))
        expect(response).to have_http_status(:accepted)
      end
    end

    it "never holds W-4 bulk invites" do
      enable_employee_app!(company)
      allow(EmployeeLinks::InviteEmail).to receive(:deliver).and_return(:sent)
      employee = create(:employee, company: company, email: "w4.during.deploy@example.test")
      post "#{base(manager)}/batches", headers: headers(manager), as: :json,
        params: { employee_ids: [ employee.id ], request_key: SecureRandom.uuid }
      expect(response).to have_http_status(:accepted)
    end
  end

  it "refuses 51 people, and keeps its own 200-a-day cap apart from W-4's", :guam_morning do
    start_w9(manager, contractors(51).map(&:id))
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to eq("Select between 1 and 50 people.")

    # A day of W-4 invites leaves W-9's cap alone.
    4.times do |index|
      OnboardingFormBatch.create!(company: company, form_kind: "w4", request_key: SecureRandom.uuid, status: "finished",
        started_by: staff, selected_count: 50, started_at: Time.current - index.minutes, finished_at: Time.current)
    end
    person = create(:employee, :contractor, company: company, email: "capped@example.test")
    preview(manager, [ person.id ])
    expect(data["daily_remaining"]).to eq(200)
    get base(manager), headers: headers(manager)
    expect(data).to include("daily_remaining" => 0, "daily_remaining_w9" => 200)

    # Three W-9 batches of 50 and 50 single W-9 links use it up.
    3.times do |index|
      OnboardingFormBatch.create!(company: company, form_kind: "w9", request_key: SecureRandom.uuid, status: "finished",
        started_by: staff, selected_count: 50, started_at: Time.current - index.minutes, finished_at: Time.current)
    end
    singles = Array.new(50) { |index| create(:employee, :contractor, company: company, email: "single#{index}@example.test") }
    TenantScope.with_company(company.id) do
      singles.each do |single|
        EmployeeW9Invite.create!(company: company, employee: single, invited_by: staff, recipient_email: single.email,
          email_binding_confirmed_at: Time.current, email_binding_confirmed_by: staff, token_digest: SecureRandom.hex(32),
          status: "pending", expires_at: 7.days.from_now)
      end
    end
    start_w9(manager, [ person.id ])
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to eq("This company has 0 bulk W-9 sends left today (200 a day in bulk). " \
      "Send single W-9s from the contractor's page.")
  end

  it "needs the sender's fresh second factor" do
    allow(MfaPolicy).to receive(:recently_verified_second_factor?).and_return(false)
    allow(MfaPolicy).to receive(:second_factor_enrolled?).and_return(true)
    start_w9(manager, contractors(1).map(&:id))
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.dig("clerk_error", "metadata", "reverification", "level")).to eq("second_factor")
    expect(OnboardingFormBatch.count).to eq(0)
  end

  it "runs one batch at a time across W-4 and W-9" do
    OnboardingFormBatch.create!(company: company, form_kind: "w4", request_key: SecureRandom.uuid, status: "running",
      started_by: staff, started_by_staff: true, selected_count: 1, started_at: Time.current)
    start_w9(manager, contractors(1).map(&:id))
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to eq(OnboardingForms::Batch::ALREADY_RUNNING)
  end

  it "cancels unsent rows and closes the W-9 links already sent" do
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on!(company, "hr.checklists", actor: staff, expected_id: nil)
      ModuleSwitch.turn_on!(company, ModuleSwitch::FORM_REQUESTS_KEY, actor: staff, expected_id: nil,
        checks: { "manager_two_step" => "Synthetic managers set up", "manager_walkthrough" => "Synthetic walkthrough passed" },
        session_claims: second_factor_claims(staff))
    end
    people = contractors(2)
    start_w9(manager, people.map(&:id))
    batch = OnboardingFormBatch.find(data["id"])
    first = batch.sends.order(:id).first
    OnboardingForms::W9Batch.deliver!(first, batch)
    invite = EmployeeW9Invite.find(first.reload.employee_w9_invite_id)
    request = OnboardingFormRequest.find_by!(employee_w9_invite_id: invite.id)
    expect(request).to be_open

    post "#{base(manager)}/batches/#{batch.id}/cancel", headers: headers(manager), as: :json
    expect(response).to have_http_status(:ok)
    expect(data).to include("status" => "cancelled", "form_kind" => "w9")
    expect(data["counts"]).to include("revoked" => 1, "cancelled" => 1)
    expect(invite.reload).to have_attributes(status: "revoked", revoke_reason: "cancelled")
    expect(request.reload).to have_attributes(status: "cancelled", cancel_reason: "sender_cancelled")
    perform_enqueued_jobs
    expect(EmployeeW9Invite.where(employee: people.second)).to be_empty

    rows = rows_for(manager)
    expect(rows[[ people.first.id, "w9" ]]).to include("request_line" => start_with("W-9 link closed"), "awaiting_worker" => false,
      "send_block" => nil)
    expect(rows[[ people.second.id, "w9" ]]).to include("request_line" => "Request cancelled", "send_block" => nil)
  end

  it "retries a W-9 link close that failed during the cancel" do
    people = contractors(1)
    start_w9(manager, people.map(&:id))
    batch = OnboardingFormBatch.find(data["id"])
    send = batch.sends.first
    OnboardingForms::W9Batch.deliver!(send, batch)
    invite = EmployeeW9Invite.find(send.reload.employee_w9_invite_id)
    calls = 0
    allow(OnboardingForms::W9Batch).to receive(:revoke_invite!).and_wrap_original do |original, *args, **kwargs, &block|
      calls += 1
      raise ActiveRecord::LockWaitTimeout, "synthetic lock wait" if calls == 1

      original.call(*args, **kwargs, &block)
    end

    post "#{base(manager)}/batches/#{batch.id}/cancel", headers: headers(manager), as: :json
    expect(response).to have_http_status(:ok)
    expect(send.reload).to have_attributes(status: "revoke_pending")
    expect(invite.reload).to have_attributes(status: "pending")
    expect(rows_for(manager)[[ people.first.id, "w9" ]]["request_line"]).to start_with("Batch cancelled. Closing this W-9 link")

    travel(OnboardingForms::CancelRevocation::RETRY_AFTER + 1.minute) do
      expect(OnboardingForms::CancelRevocation.retry_due!).to eq(1)
    end
    expect(send.reload).to have_attributes(status: "revoked")
    expect(invite.reload).to have_attributes(status: "revoked", revoke_reason: "cancelled")
  end

  it "stops warning about a link the cancel couldn't close once it has closed another way" do
    people = contractors(1)
    start_w9(manager, people.map(&:id))
    batch = OnboardingFormBatch.find(data["id"])
    send = batch.sends.first
    OnboardingForms::W9Batch.deliver!(send, batch)
    invite = EmployeeW9Invite.find(send.reload.employee_w9_invite_id)
    allow(OnboardingForms::W9Batch).to receive(:revoke_invite!).and_raise(ActiveRecord::LockWaitTimeout, "synthetic lock wait")
    stub_const("OnboardingForms::CancelRevocation::MAX_ATTEMPTS", 1)

    post "#{base(manager)}/batches/#{batch.id}/cancel", headers: headers(manager), as: :json
    expect(data["counts"]).to include("revoke_failed" => 1)
    expect(rows_for(manager)[[ people.first.id, "w9" ]]["request_line"]).to include("couldn't be closed")

    # A newer link from the contractor's page closes the old one (reissued).
    invite.update_columns(status: "revoked", revoke_reason: "reissued", revoked_at: Time.current)
    rows = rows_for(manager)
    expect(data["batch"]["counts"]).to include("revoke_failed" => 0, "revoked" => 1)
    expect(data["batch"]["results"].first).to include("status" => "revoked",
      "message" => "W-9 link closed after the batch was cancelled")
    expect(rows[[ people.first.id, "w9" ]]["request_line"]).to start_with("W-9 link closed")
    expect(send.reload.status).to eq("revoke_failed") # read-time only: nothing wrote
  end

  it "drops an old bulk failure once a newer W-9 link has been used" do
    people = contractors(1)
    start_w9(manager, people.map(&:id))
    batch = OnboardingFormBatch.find(data["id"])
    allow(W9InviteService).to receive(:create!).and_raise(W9InviteService::Error, "Synthetic refusal")
    perform_enqueued_jobs
    expect(rows_for(manager)[[ people.first.id, "w9" ]]["request_line"]).to eq("W-9 link not sent (Synthetic refusal)")

    # Later a single link from the contractor's page is signed: the link completes.
    travel 1.hour do
      TenantScope.with_company(company.id) do
        EmployeeW9Invite.create!(company: company, employee: people.first, invited_by: staff, recipient_email: people.first.email,
          email_binding_confirmed_at: Time.current, email_binding_confirmed_by: staff, token_digest: SecureRandom.hex(32),
          status: "pending", expires_at: 7.days.from_now).update_columns(status: "completed", completed_at: Time.current)
      end
      expect(rows_for(manager)[[ people.first.id, "w9" ]]["request_line"]).to be_nil
    end
    expect(batch.reload.sends.first.status).to eq("skipped")
  end

  it "keeps a W-9 signed before the cancel" do
    people = contractors(1)
    start_w9(manager, people.map(&:id))
    batch = OnboardingFormBatch.find(data["id"])
    send = batch.sends.first
    OnboardingForms::W9Batch.deliver!(send, batch)
    EmployeeW9Invite.find(send.reload.employee_w9_invite_id).update_columns(status: "completed", completed_at: Time.current)

    post "#{base(manager)}/batches/#{batch.id}/cancel", headers: headers(manager), as: :json
    expect(response).to have_http_status(:ok)
    expect(send.reload).to have_attributes(status: "sent", message: "Signed the W-9 before the batch was cancelled.")
  end

  it "refuses read-only viewers and other companies" do
    people = contractors(1)
    preview(viewer, people.map(&:id))
    expect(response).to have_http_status(:forbidden)
    post "#{base(viewer)}/batches", headers: headers(viewer), as: :json,
      params: { employee_ids: people.map(&:id), request_key: SecureRandom.uuid, form_kind: "w9", email_binding_confirmed: true }
    expect(response).to have_http_status(:forbidden)

    # A manager of another company can't reach this tracker.
    other = create(:company, name: "Other Example Co")
    outsider = client_user("user_w9_bulk_outsider", owner: other)
    post "#{base(outsider)}/preview", headers: headers(outsider), params: { employee_ids: people.map(&:id), form_kind: "w9" }, as: :json
    outside_preview = response.status
    post "#{base(outsider)}/batches", headers: headers(outsider), as: :json,
      params: { employee_ids: people.map(&:id), request_key: SecureRandom.uuid, form_kind: "w9", email_binding_confirmed: true }
    expect([ outside_preview, response.status ]).to all(be_in([ 403, 404 ]))

    # From their own tracker, this company's contractors aren't theirs to send.
    TenantScope.with_company(other.id) do
      enable_w9_digital!(other, create(:user, company: other, role: :admin, clerk_id: "user_w9_bulk_other_staff"))
    end
    post "#{base(outsider, other)}/preview", headers: headers(outsider, other),
      params: { employee_ids: people.map(&:id), form_kind: "w9" }, as: :json
    expect(response).to have_http_status(:ok)
    expect(data["recipients"]).to be_empty
    expect(data["excluded"].first).to include("reason_code" => "not_contractor", "name" => "Worker")
    expect(response.body).not_to include(people.first.last_name)
    expect(OnboardingFormBatch.count + EmployeeW9Invite.count).to eq(0)
  end

  it "says why when digital W-9 isn't on, and refuses the preview" do
    TenantScope.with_company(company.id) do
      latest = CompanyModuleSwitch.where(company: company, key: W9Digital::KEY).order(id: :desc).first
      ModuleSwitch.turn_off!(company, W9Digital::KEY, actor: staff, expected_id: latest.id, reason: "Synthetic off")
    end
    person = contractors(1).first
    rows = rows_for(manager)
    expect(rows[[ person.id, "w9" ]]["send_block"]).to start_with("Digital W-9 isn't turned on")
    expect(data["w9_unavailable"]).to start_with("Digital W-9 isn't turned on")

    preview(manager, [ person.id ])
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to start_with("Digital W-9 isn't turned on")
  end

  it "refuses an unknown form kind" do
    post "#{base(manager)}/preview", headers: headers(manager), params: { employee_ids: [ 1 ], form_kind: "1099" }, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to eq("Choose W-4 or W-9 invites.")
  end
end
