# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Employee app group invites", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, name: "Example Bakery") }
  let(:staff) { create(:user, company: company, role: :admin, clerk_id: "user_batch_staff") }
  let(:manager) { client_user("user_batch_manager") }
  let(:viewer) { client_user("user_batch_viewer", client_access_level: "viewer") }

  def client_user(clerk_id, **attributes)
    create(:user, company: company, role: :client, clerk_id: clerk_id, **attributes).tap do |user|
      CompanyAssignment.create!(user: user, company: company)
    end
  end

  def rollout_path(actor)
    "/api/v1/#{actor.client? ? 'client' : 'admin'}/employee_app_rollout/#{company.id}"
  end

  def headers(actor)
    bearer(actor.clerk_id).merge("X-Company-Id" => company.id.to_s)
  end

  def start(actor, ids, path: "invite", key: SecureRandom.uuid, delivery: "email")
    post "#{rollout_path(actor)}/#{path}", headers: headers(actor),
      params: { employee_ids: ids, delivery: delivery, request_key: key }.compact, as: :json
  end

  def progress(actor, id)
    get "#{rollout_path(actor)}/batches/#{id}", headers: headers(actor)
  end

  def data
    response.parsed_body.fetch("data")
  end

  def workers(count)
    Array.new(count) do |index|
      create(:employee, company: company, first_name: "Worker", last_name: format("Number %02d", index),
        email: "worker#{index}@example.test", phone: "671-555-#{format('%04d', index)}")
    end
  end

  before do
    enable_employee_app!(company)
    allow(EmployeeLinks::InviteEmail).to receive(:deliver).and_return(:sent)
  end

  it "invites more than one slice in the background and shows each person's result" do
    people = workers(30)

    start(manager, people.map(&:id))
    expect(response).to have_http_status(:accepted)
    expect(data).to include("operation" => "invite", "state" => "running", "total" => 30, "done" => 0, "started_by" => manager.name)
    expect(EmployeeLinks::InviteEmail).not_to have_received(:deliver)
    expect(EmployeeAppInviteBatchJob).to have_been_enqueued.with(company.id, data["id"])

    batch_id = data["id"]
    perform_enqueued_jobs
    expect(EmployeeLinks::InviteEmail).to have_received(:deliver).exactly(EmployeeAppInviteBatch::SLICE_SIZE).times
    progress(manager, batch_id)
    expect(data).to include("state" => "running", "done" => EmployeeAppInviteBatch::SLICE_SIZE)

    perform_enqueued_jobs
    progress(manager, batch_id)
    expect(data).to include("state" => "finished", "done" => 30, "sent" => 30, "problems" => 0)
    expect(data["results"].map { |row| row["id"] }).to eq(people.map(&:id))
    expect(data["results"].first).to eq("id" => people.first.id, "name" => people.first.display_name, "outcome" => "sent")
    expect(EmployeeLinks::InviteEmail).to have_received(:deliver).exactly(30).times
    expect(EmployeeAccountLink.where(company: company, status: "invited").count).to eq(30)
    expect(AuditLog.where(company: company, action: "employee_links#invited").pluck(:user_id).uniq).to eq([ manager.id ])

    get rollout_path(manager), headers: headers(manager)
    expect(data["invite_batch"]).to include("id" => batch_id, "state" => "finished")
    expect(data["people"].map { |person| person["state"] }.uniq).to eq([ "invited" ])
  end

  it "never sends twice for a repeated click, a second group while one runs, or a rerun job" do
    people = workers(2)
    key = SecureRandom.uuid

    start(manager, people.map(&:id), key: key)
    expect(response).to have_http_status(:accepted)
    batch_id = data["id"]
    start(manager, people.map(&:id), key: key)
    expect(response).to have_http_status(:ok)
    expect(data["id"]).to eq(batch_id)

    start(staff, people.map(&:id), path: "resend")
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to eq(EmployeeAppInviteBatch::ALREADY_RUNNING)

    # The replay queued the not-yet-started group again; the second run finds nothing left.
    expect(enqueued_jobs.count { |job| job[:job] == EmployeeAppInviteBatchJob }).to eq(2)
    perform_enqueued_jobs
    EmployeeAppInviteBatchJob.perform_now(company.id, batch_id)
    expect(EmployeeLinks::InviteEmail).to have_received(:deliver).twice
    progress(manager, batch_id)
    expect(data).to include("state" => "finished", "done" => 2)
    expect(AuditLog.where(company: company, action: EmployeeAppInviteBatch::FINISHED).count).to eq(1)
  end

  it "skips a person whose invite was already reissued after the group started" do
    person = workers(1).first
    start(manager, [ person.id ])
    batch_id = data["id"]
    # The job died after inviting this person but before recording it.
    EmployeeLinks::Invite.call(employee: person, actor: manager, delivery: "email")

    perform_enqueued_jobs
    progress(manager, batch_id)
    expect(data["results"].sole).to include("outcome" => "already_sent", "message" => EmployeeAppInviteBatch::ALREADY_SENT)
    expect(EmployeeLinks::InviteEmail).to have_received(:deliver).once
  end

  it "resends open email invites and leaves printed codes, locks and closed invites alone" do
    emailed, coded, locked, signed_up = workers(4)
    [ emailed, locked, signed_up ].each { |person| EmployeeLinks::Invite.call(employee: person, actor: staff, delivery: "email") }
    EmployeeLinks::Invite.call(employee: coded, actor: staff, delivery: "code")
    EmployeeAccountLink.where(employee: [ emailed, coded, locked, signed_up ]).update_all(last_invited_at: 2.hours.ago)
    locked.employee_account_links.sole.update!(activation_locked_at: Time.current, activation_locked_until: 1.hour.from_now)
    signed_up.employee_account_links.sole.update!(status: "revoked", revoked_at: Time.current, revoked_reason: "worker_deactivated")
    first_generation = emailed.employee_account_links.sole.invite_generation

    perform_enqueued_jobs { start(manager, [ emailed, coded, locked, signed_up ].map(&:id), path: "resend") }
    progress(manager, data["id"])
    expect(data).to include("operation" => "resend", "state" => "finished", "sent" => 1, "problems" => 3)
    expect(data["results"].map { |row| [ row["id"], row["outcome"] ] }).to eq([
      [ emailed.id, "sent" ], [ coded.id, "error" ], [ locked.id, "error" ], [ signed_up.id, "error" ]
    ])
    expect(data["results"][1]["message"]).to eq("This person has a printed sign-up code. Cornerstone resends those.")
    expect(emailed.employee_account_links.sole.invite_generation).to eq(first_generation + 1)
    expect(coded.employee_account_links.sole.invite_delivery).to eq("code")
    expect(AuditLog.where(company: company, action: "employee_links#invite_resent").pluck(:record_id))
      .to eq([ emailed.employee_account_links.sole.id ])

    # Starting the same resend again (say, after a stall) skips who just got one.
    perform_enqueued_jobs { start(manager, [ emailed.id ], path: "resend") }
    progress(manager, data["id"])
    expect(data).to include("sent" => 0, "problems" => 0, "already_sent" => 1)
    expect(data["results"].sole).to include("outcome" => "already_sent", "message" => EmployeeAppInviteBatch::RECENTLY_SENT)
    expect(emailed.employee_account_links.sole.invite_generation).to eq(first_generation + 1)
  end

  it "stops an older stalled group once a newer one starts" do
    first, second = workers(2)
    start(manager, [ first.id, second.id ])
    older = data["id"]
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear

    travel(EmployeeAppInviteBatch::STALLED_AFTER + 1.minute) do
      progress(manager, older)
      expect(data["state"]).to eq("stopped")
      start(manager, [ first.id ])
      expect(response).to have_http_status(:accepted)
      newer = data["id"]

      EmployeeAppInviteBatchJob.perform_now(company.id, older)
      progress(manager, older)
      expect(data["results"].map { |row| row["message"] }.uniq).to eq([ EmployeeAppInviteBatch::SUPERSEDED ])
      perform_enqueued_jobs
      progress(manager, newer)
      expect(data).to include("state" => "finished", "sent" => 1)
    end
    expect(EmployeeLinks::InviteEmail).to have_received(:deliver).once
  end

  it "queues a lost group again on a replay or when someone looks at it" do
    person = workers(1).first
    key = SecureRandom.uuid
    start(manager, [ person.id ], key: key)
    batch_id = data["id"]
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear

    start(manager, [ person.id ], key: key)
    expect(response).to have_http_status(:ok)
    expect(EmployeeAppInviteBatchJob).to have_been_enqueued.with(company.id, batch_id)
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear

    progress(manager, batch_id)
    expect(EmployeeAppInviteBatchJob).not_to have_been_enqueued
    travel(EmployeeAppInviteBatch::NUDGE_AFTER + 1.second) do
      progress(manager, batch_id)
      expect(EmployeeAppInviteBatchJob).to have_been_enqueued.with(company.id, batch_id)
    end
  end

  it "shows a client Cornerstone's group without staff names or staff-only reasons" do
    login_match, missing = workers(2)
    allow(EmployeeLinks::Invite).to receive(:call).and_call_original
    allow(EmployeeLinks::Invite).to receive(:call).with(hash_including(employee: login_match))
      .and_raise(EmployeeLinks::Error, "Email belongs to an existing payroll login for Sample Person (admin)")
    missing.update_columns(email: nil)

    perform_enqueued_jobs { start(staff, [ login_match.id, missing.id ]) }
    batch_id = data["id"]
    progress(staff, batch_id)
    expect(data["started_by"]).to eq(staff.name)
    expect(data["results"].first["message"]).to include("Sample Person")

    [ manager, viewer ].each do |client|
      progress(client, batch_id)
      expect(data["started_by"]).to eq("Cornerstone")
      expect(data["results"].map { |row| row["message"] }).to eq([
        EmployeeAppInviteBatch::CLIENT_HIDDEN_ERROR, "Email is required to send an email invite"
      ])
      get rollout_path(client), headers: headers(client)
      expect(response.body).not_to include("Sample Person")
    end
  end

  it "lets viewers watch progress but not start a group, and refuses bad requests" do
    person = workers(1).first
    start(manager, [ person.id ])
    batch_id = data["id"]

    progress(viewer, batch_id)
    expect(response).to have_http_status(:ok)
    get rollout_path(viewer), headers: headers(viewer)
    expect(data).to include("can_manage_invites" => false)
    expect(data.dig("invite_batch", "id")).to eq(batch_id)
    %w[invite resend].each do |path|
      start(viewer, [ person.id ], path: path)
      expect(response).to have_http_status(:forbidden)
    end

    perform_enqueued_jobs
    start(manager, [ person.id ], key: nil)
    expect(response.parsed_body["error"]).to eq("Refresh the page and try again.")
    start(manager, [])
    expect(response.parsed_body["error"]).to eq("Select at least one employee.")
    start(manager, Array.new(EmployeeAppInviteBatch::MAX_SIZE + 1) { |index| index + 1 })
    expect(response.parsed_body["error"]).to eq("Select up to #{EmployeeAppInviteBatch::MAX_SIZE} employees at a time.")
    start(manager, [ person.id ], path: "resend", delivery: "code")
    expect(response.parsed_body["error"]).to eq("Group resends go by email.")
    progress(manager, 0)
    expect(response).to have_http_status(:not_found)
    expect(enqueued_jobs).to be_empty
  end

  it "gives each active employee one plain status and flags who needs attention" do
    set_up, invited, ready, no_email, locked, turned_off, expired_unused = workers(7)
    no_email.update_columns(email: nil)
    EmployeeLinks::Invite.call(employee: set_up, actor: staff, delivery: "email")
    login = create(:user, company: company, role: :portal_employee, clerk_id: "user_batch_employee", email: set_up.email)
    set_up.employee_account_links.sole.update!(status: "active", user: login, activated_at: Time.current)
    EmployeeLinks::Invite.call(employee: invited, actor: staff, delivery: "email")
    EmployeeLinks::Invite.call(employee: locked, actor: staff, delivery: "email")
    locked.employee_account_links.sole.update!(activation_locked_at: Time.current, activation_locked_until: 1.hour.from_now)
    EmployeeLinks::Invite.call(employee: turned_off, actor: staff, delivery: "email")
    turned_off.employee_account_links.sole.update!(status: "revoked", revoked_at: Time.current, revoked_reason: "worker_deactivated")
    EmployeeLinks::Invite.call(employee: expired_unused, actor: staff, delivery: "email")
    expired_unused.employee_account_links.sole.update!(status: "revoked", revoked_at: Time.current, revoked_reason: "invite_expired")
    create(:employee, company: company, status: "inactive", email: "left@example.test")

    get rollout_path(manager), headers: headers(manager)
    people = data["people"].index_by { |person| person["id"] }
    expect(people.size).to eq(7)
    expect(people.transform_values { |person| person["state"] }).to eq(
      set_up.id => "set_up", invited.id => "invited", ready.id => "not_invited", no_email.id => "missing_email",
      locked.id => "locked", turned_off.id => "turned_off", expired_unused.id => "not_invited"
    )
    expect(people.select { |_, person| person["needs_attention"] }.keys).to contain_exactly(no_email.id, locked.id)
    expect(people[no_email.id]).to include("email_problem" => "missing", "can_invite" => false)
    expect(people[ready.id]).to include("can_invite" => true, "can_resend" => false, "contact_revision" => ready.contact_revision)
    expect(people[invited.id]).to include("can_resend" => true, "can_invite" => false, "invite_delivery" => "email")
    expect(people[turned_off.id]).to include("can_invite" => false)
    expect(people[expired_unused.id]).to include("can_invite" => true)
  end

  it "marks a client manager's own record only where Cornerstone reviews their own changes" do
    own, other = workers(2)
    manager.update!(email: own.email)

    get rollout_path(manager), headers: headers(manager)
    expect(data["people"].map { |person| person["own_record"] }).to eq([ false, false ])

    allow_any_instance_of(CompanyFeatures).to receive(:client_managed_employee_lifecycle?).and_return(true)
    get rollout_path(manager), headers: headers(manager)
    expect(data["people"].to_h { |person| [ person["id"], person["own_record"] ] }).to eq(own.id => true, other.id => false)
    get rollout_path(staff), headers: headers(staff)
    expect(data["people"].map { |person| person["own_record"] }).to eq([ false, false ])
  end
end
