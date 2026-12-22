# frozen_string_literal: true

require "rails_helper"

RSpec.describe "AIRE lock reopen endpoints", type: :request do
  include_context "aire cutoff change fixture"

  let(:base) { "/api/v1/admin/pay_periods/#{pay_period.id}/aire_payroll_calendar" }
  let(:old_batch_id) { "AIRE-PAY-20261022-OLD000000001" }
  let(:calendar) { pay_period.aire_payroll_calendar_period }

  def sign_in(user)
    allow_any_instance_of(Api::V1::Admin::AirePayrollCalendarsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::AirePayrollCalendarsController).to receive(:current_company).and_return(company)
    allow_any_instance_of(Api::V1::Admin::AirePayrollCalendarsController).to receive(:current_user).and_return(user)
  end

  before do
    allow(AirePayrollEvent).to receive(:dispatch_one!)
    allow(AirePayrollCalendarPublication).to receive(:dispatch_one!)
    allow(AirePayrollCalendarSourceRefreshJob).to receive(:perform_later)
    publication = publish_delivered_calendar!
    travel_to(guam.local(2026, 10, 22, 18))
    payload = {
      "schema_version" => "1.0", "event_id" => SecureRandom.uuid, "event_type" => "payroll_batch.finalized",
      "occurred_at" => (policy_cutoff + 1.minute).iso8601, "source" => "aire_services",
      "payroll_period" => publication.payload.except("schema_version").merge(
        "external_pay_period_id" => calendar.external_pay_period_id, "status" => "finalized", "cutoff_state" => "finalized",
        "payroll_batch_id" => old_batch_id
      ),
      "payroll_batch" => {
        "id" => old_batch_id, "checksum" => Digest::SHA256.hexdigest(old_batch_id), "schema_version" => "2.0",
        "start_date" => "2026-10-01", "end_date" => "2026-10-15", "cutoff_at" => policy_cutoff.iso8601,
        "finalized_at" => (policy_cutoff + 1.minute).iso8601, "summary" => {}, "issues" => {}
      }
    }
    event = AirePayrollEvents::Receiver.new(payload: payload, shared_secret: source.shared_secret,
      idempotency_key: payload.fetch("event_id")).call.event
    event.update_columns(verification_status: "verified", verified_at: Time.current, next_verification_attempt_at: nil)
    sign_in(org_admin)
  end

  def reopen_params
    { cutoff_at: guam.local(2026, 10, 27, 17).iso8601, reason: "Give managers more time to approve shifts", request_id: SecureRandom.uuid,
      expected_payroll_batch_id: old_batch_id }
  end

  it "reopens the lock and refuses a retry once AIRE refused it" do
    post "#{base}/reopen_lock", params: reopen_params, as: :json
    expect(response).to have_http_status(:created)
    expect(response.parsed_body.dig("aire_payroll_calendar", "lock_reopen", "history", 0, "state")).to eq("pending")

    publication = calendar.reload.latest_publication
    reject_delivery!(publication, "Hours were already claimed", status: 409)
    post "#{base}/retry_delivery", as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("error")).to match(/refused this reopen/)
    expect(AirePayrollCalendarPublication).not_to have_received(:dispatch_one!).with(publication.id)
    # AIRE's own reason stays on the publication for the card and history.
    expect(publication.reload.last_error).to eq("TimeTracking::Client::Error: Hours were already claimed")
    expect(publication.rejection_message).to eq("Hours were already claimed")
  end

  it "refuses a retry once the old batch was added to a pay run" do
    post "#{base}/reopen_lock", params: reopen_params, as: :json
    publication = calendar.reload.latest_publication
    publication.update_columns(delivery_status: "failed", delivery_attempts: 1, last_error: "Net::ReadTimeout")
    create(:time_tracking_import, :finalized_aire_batch, pay_period: pay_period, time_tracking_source: source,
      external_batch_id: old_batch_id, status: "applied", applied_at: Time.current)

    post "#{base}/retry_delivery", as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("error")).to match(/already added to a pay run/)
  end

  it "answers 409 when the lock changed since the dialog opened" do
    post "#{base}/reopen_lock", params: reopen_params.merge(expected_payroll_batch_id: "AIRE-PAY-SOMETHING-ELSE"), as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("error")).to eq("This lock changed since you opened it. Reload the page and check it again.")
    expect(AirePayrollCutoffOverride.where(action: "reopen")).to be_empty
  end

  it "refuses a manager" do
    sign_in(create(:user, company: company, organization: company.organization, role: "manager"))
    post "#{base}/reopen_lock", params: reopen_params, as: :json
    expect(response).to have_http_status(:forbidden)
    expect(AirePayrollCutoffOverride.where(action: "reopen")).to be_empty
  end

  it "answers 422, not 500, when change_cutoff is sent a reopen" do
    post "#{base}/change_cutoff", params: { lock_action: "reopen", cutoff_at: guam.local(2026, 10, 27, 17).iso8601,
      reason: "Try the other endpoint" }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(AirePayrollCutoffOverride.where(action: "reopen")).to be_empty
  end

  it "re-checks under the pay period and source locks before re-queueing, refuses a committed pay run, and stops retrying it" do
    post "#{base}/reopen_lock", params: reopen_params, as: :json
    publication = calendar.reload.latest_publication
    publication.update_columns(delivery_status: "failed", delivery_attempts: 1, last_error: "Net::ReadTimeout",
      next_delivery_attempt_at: 6.hours.from_now, delivery_enqueued_until: 1.minute.from_now)
    allow_any_instance_of(PayPeriod).to receive(:can_edit?).and_return(false)

    travel 1.minute
    post "#{base}/retry_delivery", as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body.fetch("error")).to match(/already committed/)
    # Not re-queued, and no scheduled retry is left to keep it reading as pending.
    expect(publication.reload).to have_attributes(delivery_status: "failed", next_delivery_attempt_at: nil,
      delivery_enqueued_until: nil, last_error: /already committed/)
    expect(AirePayrollCutoffOverride.find_by!(action: "reopen").reopen_state).to eq("blocked")
    expect(AirePayrollCalendarPublication).not_to have_received(:dispatch_one!).with(publication.id)
  end

  it "answers 200 with the delivered state when an in-flight send delivered the reopen while the retry waited for its locks" do
    post "#{base}/reopen_lock", params: reopen_params, as: :json
    publication = calendar.reload.latest_publication
    publication.update_columns(delivery_status: "failed", delivery_attempts: 1, last_error: "Net::ReadTimeout",
      next_delivery_attempt_at: 6.hours.from_now)
    # The send this request queued behind finishes and records the delivery.
    allow_any_instance_of(AirePayrollCalendarPublication).to receive(:lock!).and_wrap_original do |original, *args|
      AirePayrollCalendarPublication.where(id: original.receiver.id)
        .update_all(delivery_status: "delivered", delivered_at: Time.current, next_delivery_attempt_at: nil, last_error: nil)
      original.call(*args)
    end

    post "#{base}/retry_delivery", as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("aire_payroll_calendar")).to include("cutoff_delivery")
    expect(publication.reload).to have_attributes(delivery_status: "delivered", next_delivery_attempt_at: nil)
    expect(AirePayrollCalendarPublication).not_to have_received(:dispatch_one!).with(publication.id)
  end
end
