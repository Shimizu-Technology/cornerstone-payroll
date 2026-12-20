# frozen_string_literal: true

require "rails_helper"

# A cancelled batch's invites close even when the process stops at the wrong
# moment: each send names its link before the email goes out, the cancel
# records what it owes in its own commit, and the sweep retries what's left.
RSpec.describe OnboardingForms::CancelRevocation do
  include EmployeeLinkHelpers
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  # Not a StandardError: the process stopping, which no rescue in the send path catches.
  class ProcessStopped < Exception; end # rubocop:disable Lint/InheritException

  let(:company) { create(:company, name: "Cancel Sweep Synthetic Co") }
  let(:manager) { create(:user, company: company, role: :admin) }
  let(:employee) { create(:employee, company: company, first_name: "Sweep", last_name: "Synthetic", email: "sweep.synthetic@example.test") }

  before do
    enable_employee_app!(company)
    allow(EmployeeLinks::InviteEmail).to receive(:deliver).and_return(:sent)
  end

  def start_batch
    batch, = as_staff_in(company) do
      OnboardingForms::Batch.start!(company: company, actor: manager, employee_ids: [ employee.id ], request_key: SecureRandom.uuid)
    end
    batch
  end

  def send_invite(send)
    as_staff_in(company) do
      OnboardingForms::W4Invite.call(employee: employee, actor: manager, batch_send: send, ignore_open_request: false)
    end
  end

  # The cancel commits, then the process stops before any revoke runs.
  def cancel_and_stop(batch)
    allow(described_class).to receive(:attempt!).and_return(:busy)
    as_staff_in(company) { OnboardingForms::Batch.cancel!(batch: batch, actor: manager) }
    allow(described_class).to receive(:attempt!).and_call_original
  end

  def sweep(at: 1.second.from_now)
    travel_to(at) { OnboardingFormCancelRevocationJob.perform_now }
  end

  it "closes an invite the cancel recorded but never revoked, once the sweep runs" do
    batch = start_batch
    send = batch.sends.first
    send_invite(send)
    link = EmployeeAccountLink.find(send.reload.employee_account_link_id)

    cancel_and_stop(batch)
    expect(send.reload).to have_attributes(status: "revoke_pending", revoke_attempts: 0)
    expect(send.revoke_due_at).to be_present
    expect(link.reload).to be_invited

    sweep
    expect(send.reload).to have_attributes(status: "revoked", revoke_due_at: nil,
      message: "Invite revoked when the batch was cancelled")
    expect(link.reload).to be_revoked
    audit = AuditLog.where(company_id: company.id, action: "employee_links#revoked", record_id: link.id).order(:id).last
    expect(audit).to be_present
    expect(audit.user_id).to be_nil
  end

  it "records the link on the send before the email, so a cancel after a crash still closes it" do
    batch = start_batch
    send = batch.sends.first
    allow(EmployeeLinks::InviteEmail).to receive(:deliver).and_raise(ProcessStopped)

    expect { send_invite(send) }.to raise_error(ProcessStopped)
    send.reload
    link = EmployeeAccountLink.find(send.employee_account_link_id)
    expect(send).to have_attributes(status: "queued", channel: "invite", invite_generation: link.invite_generation)
    expect(link).to be_invited

    as_staff_in(company) { OnboardingForms::Batch.cancel!(batch: batch, actor: manager) }
    expect(send.reload.status).to eq("revoked")
    expect(link.reload).to be_revoked
  end

  it "never sends a second invite when a stopped batch runs again" do
    batch = start_batch
    send = batch.sends.first
    allow(EmployeeLinks::InviteEmail).to receive(:deliver).and_raise(ProcessStopped)
    expect { send_invite(send) }.to raise_error(ProcessStopped)
    generation = send.reload.invite_generation

    allow(EmployeeLinks::InviteEmail).to receive(:deliver).and_return(:sent)
    expect(EmployeeLinks::Resend).not_to receive(:call)
    expect(EmployeeLinks::Invite).not_to receive(:call)
    perform_enqueued_jobs { OnboardingFormBatchJob.perform_now(company.id, batch.id) }

    expect(send.reload).to have_attributes(status: "failed", reason_code: "unconfirmed",
      message: OnboardingForms::Batch::UNCONFIRMED)
    expect(EmployeeAccountLink.find(send.employee_account_link_id).invite_generation).to eq(generation)
    expect(batch.reload.status).to eq("finished")
  end

  # Someone who already uses the app gets an email that opens the W-4, not an invite.
  def make_app_user!
    link = invite!(employee, actor: manager).link
    login = create(:user, role: :portal_employee, company: company)
    EmployeeAccountLink.where(id: link.id).update_all(status: "active", user_id: login.id, activated_at: Time.current)
    link.reload
  end

  it "never emails an app user twice when a batch stops after their email and runs again" do
    link = make_app_user!
    batch = start_batch
    send = batch.sends.first
    emails = 0
    allow(OnboardingForms::W4RequestEmail).to receive(:deliver) do
      emails += 1
      raise ProcessStopped # the email went; the process stopped before recording it
    end

    expect { send_invite(send) }.to raise_error(ProcessStopped)
    expect(send.reload).to have_attributes(status: "queued", channel: "app_request", employee_account_link_id: link.id,
      invite_generation: nil)

    perform_enqueued_jobs { OnboardingFormBatchJob.perform_now(company.id, batch.id) }
    expect(emails).to eq(1)
    expect(send.reload).to have_attributes(status: "failed", reason_code: "unconfirmed", message: OnboardingForms::Batch::UNCONFIRMED)
    expect(batch.reload.status).to eq("finished")
  end

  it "settles an app user's unconfirmed email when the batch is cancelled, and keeps their login" do
    link = make_app_user!
    batch = start_batch
    send = batch.sends.first
    allow(OnboardingForms::W4RequestEmail).to receive(:deliver).and_raise(ProcessStopped)
    expect { send_invite(send) }.to raise_error(ProcessStopped)
    expect(send.reload).to have_attributes(status: "queued", channel: "app_request")
    allow(EmployeeLinks::Close).to receive(:revoke!).and_call_original

    as_staff_in(company) { OnboardingForms::Batch.cancel!(batch: batch, actor: manager) }
    expect(send.reload).to have_attributes(status: "cancelled", reason_code: "unconfirmed",
      message: OnboardingForms::Batch::CANCELLED_UNCONFIRMED, revoke_due_at: nil)
    expect(link.reload).to be_active
    expect(EmployeeLinks::Close).not_to have_received(:revoke!)
    row = as_staff_in(company) { OnboardingForms::Tracker.new(company).row_for(employee.id, form: "w4") }
    expect(row.open_request).to be_nil
  end

  it "keeps a cancel's settled app-user row when the email's late result arrives" do
    link = make_app_user!
    batch = start_batch
    send = batch.sends.first
    allow(OnboardingForms::W4RequestEmail).to receive(:deliver) do
      # The cancel commits while this email is going out.
      as_staff_in(company) { OnboardingForms::Batch.cancel!(batch: batch, actor: manager) }
      :sent
    end

    send_invite(send)
    expect(send.reload).to have_attributes(status: "cancelled", reason_code: "unconfirmed", email_status: "sent",
      message: OnboardingForms::Batch::CANCELLED_UNCONFIRMED, sent_at: nil)
    expect(link.reload).to be_active
  end

  it "marks an invite sent when its email is confirmed after the sweep settled it" do
    batch = start_batch
    send = batch.sends.first
    allow(EmployeeLinks::InviteEmail).to receive(:deliver) do |link:, **|
      # A newer invite rotates the link, then the cancel settles this send,
      # all while this email is still going out.
      EmployeeAccountLink.where(id: link.id).update_all("invite_generation = invite_generation + 1")
      as_staff_in(company) { OnboardingForms::Batch.cancel!(batch: batch, actor: manager) }
      expect(send.reload).to have_attributes(status: "failed", sent_at: nil)
      :sent
    end

    send_invite(send)
    expect(send.reload).to have_attributes(status: "sent", email_status: "sent", message: a_string_including("newer invite"))
    expect(send.sent_at).to be_present
  end

  it "keeps the send time of an invite whose email is confirmed after the cancel revoked it" do
    batch = start_batch
    send = batch.sends.first
    allow(EmployeeLinks::InviteEmail).to receive(:deliver) do
      as_staff_in(company) { OnboardingForms::Batch.cancel!(batch: batch, actor: manager) }
      :sent
    end

    send_invite(send)
    expect(send.reload).to have_attributes(status: "revoked", email_status: "sent")
    expect(send.sent_at).to be_present
  end

  it "reads a failed revoke as superseded once a newer invite rotated the link" do
    batch = start_batch
    send = batch.sends.first
    send_invite(send)
    link = EmployeeAccountLink.find(send.reload.employee_account_link_id)
    allow(OnboardingForms::Batch).to receive(:revoke_open_invite!).and_raise(EmployeeLinks::Error, "Synthetic lock trouble")
    stub_const("OnboardingForms::CancelRevocation::MAX_ATTEMPTS", 1)
    as_staff_in(company) { OnboardingForms::Batch.cancel!(batch: batch, actor: manager) }
    expect(OnboardingForms::Batch.live_status(send.reload)).to eq("revoke_failed")

    as_staff_in(company) { EmployeeLinks::Resend.call(link: link.reload, actor: manager) }
    expect(link.reload).to be_invited
    expect(OnboardingForms::Batch.live_status(send.reload)).to eq("superseded")
    payload = OnboardingForms::Batch.payload(batch.reload, for_staff: true)
    expect(payload[:counts]).to include(revoke_failed: 0)
    expect(payload[:results].first).to include(status: "superseded", message: a_string_including("newer invite"))
    line = as_staff_in(company) { OnboardingForms::Tracker.new(company).row_for(employee.id, form: "w4").request_line }
    expect(line).to eq("Batch cancelled. A newer invite stays open.")
  end

  it "makes the sweep wait out the backoff even when its list is stale" do
    batch = start_batch
    send = batch.sends.first
    send_invite(send)
    allow(OnboardingForms::Batch).to receive(:revoke_open_invite!).and_raise(EmployeeLinks::Error, "Synthetic lock trouble")
    as_staff_in(company) { OnboardingForms::Batch.cancel!(batch: batch, actor: manager) }
    expect(send.reload).to have_attributes(status: "revoke_pending", revoke_attempts: 1)
    expect(send.revoke_due_at).to be > Time.current

    allow(OnboardingForms::Batch).to receive(:revoke_open_invite!).and_call_original
    # A list read before the backoff was recorded still names this send.
    allow(described_class).to receive(:due_send_ids).and_return([ send.id ])
    described_class.retry_due!
    expect(described_class.attempt!(send.id, sweep: true)).to eq(:not_due)
    expect(send.reload).to have_attributes(status: "revoke_pending", revoke_attempts: 1)

    # A direct try (the cancel's own) isn't held to the backoff.
    expect(described_class.attempt!(send.id)).to eq(:revoked)
  end

  it "keeps the tracker readable when an unconfirmed invite's link is activated after the revoke gave up" do
    batch = start_batch
    send = batch.sends.first
    allow(EmployeeLinks::InviteEmail).to receive(:deliver).and_raise(ProcessStopped)
    expect { send_invite(send) }.to raise_error(ProcessStopped)
    link = EmployeeAccountLink.find(send.reload.employee_account_link_id)
    allow(OnboardingForms::Batch).to receive(:revoke_open_invite!).and_raise(EmployeeLinks::Error, "Synthetic lock trouble")
    stub_const("OnboardingForms::CancelRevocation::MAX_ATTEMPTS", 1)
    as_staff_in(company) { OnboardingForms::Batch.cancel!(batch: batch, actor: manager) }
    expect(send.reload).to have_attributes(status: "revoke_failed", sent_at: nil)

    login = create(:user, role: :portal_employee, company: company)
    EmployeeAccountLink.where(id: link.id).update_all(status: "active", user_id: login.id, activated_at: 1.minute.from_now)
    lines = as_staff_in(company) { OnboardingForms::Tracker.new(company).rows.to_h { |row| [ row.employee.id, row.request_line ] } }
    expect(lines[employee.id]).to eq("Signed up, W-4 not started")
  end

  it "skips a send that isn't due before taking any lock" do
    batch = start_batch
    send = batch.sends.first
    send_invite(send)
    allow(OnboardingForms::Batch).to receive(:revoke_open_invite!).and_raise(EmployeeLinks::Error, "Synthetic lock trouble")
    as_staff_in(company) { OnboardingForms::Batch.cancel!(batch: batch, actor: manager) }
    expect(send.reload).to have_attributes(status: "revoke_pending", revoke_attempts: 1)
    allow(EmployeeLinks).to receive(:lock_company!).and_call_original

    expect(described_class.attempt!(send.id, sweep: true)).to eq(:not_due)
    expect(OnboardingForms::Batch).to have_received(:revoke_open_invite!).once # the cancel's own try only
    expect(EmployeeLinks).not_to have_received(:lock_company!)
    expect(send.reload.revoke_attempts).to eq(1)
  end

  it "drops a stale unconfirmed reason once the cancel takes the send, so a late result keeps the settled message" do
    batch = start_batch
    send = batch.sends.first
    allow(EmployeeLinks::InviteEmail).to receive(:deliver).and_raise(ProcessStopped)
    expect { send_invite(send) }.to raise_error(ProcessStopped)
    # A recovered run settled it as unconfirmed while the batch kept going.
    OnboardingForms::Batch.settle_queued_send!(send, status: "failed", message: OnboardingForms::Batch::UNCONFIRMED,
      reason_code: "unconfirmed")
    link = EmployeeAccountLink.find(send.reload.employee_account_link_id)
    EmployeeAccountLink.where(id: link.id).update_all("invite_generation = invite_generation + 1")

    cancel_and_stop(batch)
    expect(send.reload).to have_attributes(status: "revoke_pending", reason_code: nil)
    sweep
    expect(send.reload).to have_attributes(status: "failed", reason_code: nil, message: a_string_including("newer invite"))

    # The first run's email result arrives late: the settled message stays.
    invite = OnboardingForms::W4Invite.new(employee: employee, actor: manager, batch_send: send)
    send.update!(invite.send(:late_result, "sent"))
    expect(send.reload).to have_attributes(status: "sent", message: a_string_including("newer invite"))
  end

  it "gives an app user's email one provider key per send" do
    make_app_user!
    send = start_batch.sends.first
    allow(OnboardingForms::W4RequestEmail).to receive(:deliver).and_return(:sent)

    send_invite(send)
    expect(OnboardingForms::W4RequestEmail).to have_received(:deliver)
      .with(hash_including(idempotency_key: "onboarding-form-send-#{send.id}")).once
    expect(send.reload).to have_attributes(status: "sent", channel: "app_request")
  end

  it "sends an app user nothing when the cancel took the send first" do
    make_app_user!
    batch = start_batch
    send = batch.sends.first
    allow(OnboardingForms::W4RequestEmail).to receive(:deliver).and_return(:sent)
    as_staff_in(company) { OnboardingForms::Batch.cancel!(batch: batch, actor: manager) }

    send_invite(send)
    expect(OnboardingForms::W4RequestEmail).not_to have_received(:deliver)
    expect(send.reload).to have_attributes(status: "cancelled", employee_account_link_id: nil)
  end

  it "issues nothing for a send the cancel took first" do
    batch = start_batch
    send = batch.sends.first
    as_staff_in(company) { OnboardingForms::Batch.cancel!(batch: batch, actor: manager) }
    expect(send.reload.status).to eq("cancelled")

    expect { send_invite(send) }.not_to change(EmployeeAccountLink, :count)
    expect(EmployeeLinks::InviteEmail).not_to have_received(:deliver)
    expect(send.reload).to have_attributes(status: "cancelled", employee_account_link_id: nil)
  end

  it "leaves a newer generation of the link open" do
    batch = start_batch
    send = batch.sends.first
    send_invite(send)
    link = EmployeeAccountLink.find(send.reload.employee_account_link_id)
    cancel_and_stop(batch)
    as_staff_in(company) { EmployeeLinks::Resend.call(link: link.reload, actor: manager) }

    sweep
    expect(link.reload).to be_invited
    expect(send.reload).to have_attributes(status: "sent", revoke_due_at: nil, message: a_string_including("newer invite"))
  end

  it "leaves an activated link and its login alone" do
    batch = start_batch
    send = batch.sends.first
    send_invite(send)
    link = EmployeeAccountLink.find(send.reload.employee_account_link_id)
    cancel_and_stop(batch)
    login = create(:user, role: :portal_employee, company: company)
    EmployeeAccountLink.where(id: link.id).update_all(status: "active", user_id: login.id, activated_at: Time.current)

    sweep
    expect(link.reload).to be_active
    expect(login.reload).to be_active
    expect(send.reload).to have_attributes(status: "sent", message: a_string_including("Already signed up"))
  end

  it "revokes once, however many times it runs" do
    batch = start_batch
    send = batch.sends.first
    send_invite(send)
    cancel_and_stop(batch)
    allow(EmployeeLinks::Close).to receive(:revoke!).and_call_original

    sweep
    sweep
    expect(described_class.attempt!(send.id)).to eq(:not_owed)
    expect(EmployeeLinks::Close).to have_received(:revoke!).once
    expect(send.reload.status).to eq("revoked")
  end

  it "retries with a growing wait, then gives up, says so on the row and reports it" do
    batch = start_batch
    send = batch.sends.first
    send_invite(send)
    allow(OnboardingForms::Batch).to receive(:revoke_open_invite!).and_raise(EmployeeLinks::Error, "Synthetic lock trouble")
    allow(Rails.error).to receive(:report)
    as_staff_in(company) { OnboardingForms::Batch.cancel!(batch: batch, actor: manager) }

    send.reload
    expect(send).to have_attributes(status: "revoke_pending", revoke_attempts: 1)
    first_wait = send.revoke_due_at - send.updated_at
    expect(first_wait).to be_within(5).of(described_class::RETRY_AFTER)

    sweep(at: send.revoke_due_at - 1.second)
    expect(send.reload.revoke_attempts).to eq(1)

    sweep(at: send.revoke_due_at + 1.second)
    send.reload
    expect(send.revoke_attempts).to eq(2)
    expect(send.revoke_due_at - send.updated_at).to be > first_wait

    (described_class::MAX_ATTEMPTS - 2).times { sweep(at: send.reload.revoke_due_at + 1.second) }
    expect(send.reload).to have_attributes(status: "revoke_failed", revoke_due_at: nil, reason_code: "revoke_failed",
      revoke_attempts: described_class::MAX_ATTEMPTS, message: described_class::FAILED_MESSAGE)
    expect(Rails.error).to have_received(:report)
      .with(an_instance_of(described_class::GaveUp), hash_including(handled: true, severity: :error)).once
    expect(AuditLog.where(action: "onboarding_form#revoke_failed", record_id: send.id).count).to eq(1)

    # Given up: the sweep leaves it for a person.
    sweep(at: 1.week.from_now)
    expect(send.reload.revoke_attempts).to eq(described_class::MAX_ATTEMPTS)
  end

  it "shows a pending revoke on the batch and the tracker until it closes" do
    batch = start_batch
    send = batch.sends.first
    send_invite(send)
    cancel_and_stop(batch)

    payload = OnboardingForms::Batch.payload(batch.reload, for_staff: true)
    expect(payload[:counts]).to include(revoke_pending: 1, revoked: 0)
    expect(payload[:results].first).to include(status: "revoke_pending")
    line = as_staff_in(company) { OnboardingForms::Tracker.new(company).row_for(employee.id, form: "w4").request_line }
    expect(line).to start_with("Batch cancelled. Closing this invite")

    sweep
    expect(OnboardingForms::Batch.payload(batch.reload, for_staff: true)[:counts]).to include(revoke_pending: 0, revoked: 1)
  end

  it "keeps people and addresses out of the job's arguments and logs" do
    expect(OnboardingFormCancelRevocationJob.log_arguments).to be(false)
    batch = start_batch
    send = batch.sends.first
    send_invite(send)
    allow(OnboardingForms::Batch).to receive(:revoke_open_invite!).and_raise(EmployeeLinks::Error, "sweep.synthetic@example.test")
    logged = []
    allow(Rails.logger).to receive(:warn) { |message| logged << message }
    as_staff_in(company) { OnboardingForms::Batch.cancel!(batch: batch, actor: manager) }

    expect(logged.join).to include("send #{send.id}")
    expect(logged.join).not_to include("sweep.synthetic", "Sweep Synthetic")
  end
end
