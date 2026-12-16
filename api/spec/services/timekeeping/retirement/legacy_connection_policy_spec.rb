# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::Retirement::LegacyConnectionPolicy do
  include ActiveJob::TestHelper
  include PeriodOwnershipFenceHelpers

  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company) }
  let(:source) { create(:time_tracking_source, company: company, source_type: "aire_services") }
  let(:period) { create(:pay_period, company: company) }
  let(:calendar) { create(:aire_payroll_calendar_period, company: company, time_tracking_source: source, pay_period: period) }
  let(:publication) { create(:aire_payroll_calendar_publication, aire_payroll_calendar_period: calendar) }
  let(:batch) { create(:time_tracking_import, :finalized_aire_batch, pay_period: period, time_tracking_source: source) }
  let(:ack) { AirePayrollAcknowledgement.record!(time_tracking_import: batch, status: "committed", occurred_at: Time.current) }
  let(:audits) { AuditLog.where(company_id: company.id, action: described_class::JOB_ACTION) }
  let(:event) do
    AirePayrollEvent.create!(aire_payroll_calendar_period: calendar, aire_payroll_calendar_publication: publication,
      time_tracking_source: source, event_id: SecureRandom.uuid, event_type: AirePayrollEvent::EVENT_TYPE,
      occurred_at: Time.current, payload: {}, payload_checksum: "a" * 64, payroll_batch_id: SecureRandom.uuid,
      payroll_batch_checksum: "b" * 64, verification_status: "failed")
  end

  [ [ 1, 15 ], [ 16, 31 ] ].each do |first, last|
    it "delivers the unchanged active December #{first}–#{last} batch once behind a January ownership fence" do
      close = create(:pay_period, company: company, start_date: Date.new(2026, 12, first), end_date: Date.new(2026, 12, last),
        pay_date: Date.new(2026, 12, last) + 6)
      import = create(:time_tracking_import, :finalized_aire_batch, time_tracking_source: source, pay_period: close)
      row = AirePayrollAcknowledgement.record!(time_tracking_import: import, status: "committed", occurred_at: Time.current)
      force_fence!(company, actor, state: "native_active", effective_on: Date.new(2027, 1, 1))
      client = instance_double(TimeTracking::Client)
      expect(TimeTracking::Client).to receive(:new).with(source).once.and_return(client)
      expect(client).to receive(:record_payroll_batch_processing_event).once.with(
        batch_id: import.external_batch_id, event_id: row.event_id, status: "committed", occurred_at: row.occurred_at.iso8601,
        external_pay_period_id: close.id.to_s, metadata: { company_id: company.id, pay_period_start: close.start_date.iso8601,
          pay_period_end: close.end_date.iso8601, pay_date: close.pay_date.iso8601 })
      expect { AirePayrollAcknowledgementDispatchJob.perform_now }.to have_enqueued_job(AirePayrollStatusSyncJob).with(row.id)
      2.times { AirePayrollStatusSyncJob.perform_now(row.id) }
      expect(row.reload.delivered_at).to be_present
      expect(import.reload.source_processing_status).to eq("committed")
      expect(audits).to be_empty
    end
  end

  it "does not reserve, enqueue, retry, mutate or acknowledge detached work, including a failed event with no timer" do
    originals = [ ack, publication, event, source ].map(&:attributes)
    source.update!(active: false)
    originals[-1] = source.reload.attributes
    expect(TimeTracking::Client).not_to receive(:new)
    2.times do
      AirePayrollCalendarDispatchJob.perform_now
      AirePayrollAcknowledgementDispatchJob.perform_now
      expect(AirePayrollCalendarPublication.dispatch_one!(publication.id)).to be_falsey
      expect(AirePayrollEvent.dispatch_one!(event.id)).to be_falsey
      expect(AirePayrollEvents::Verifier.new(event_id: event.id).call[:status]).to eq("retired")
      expect(AirePayrollCalendar::Delivery.new(publication_id: publication.id).call[:status]).to eq("retired")
      AirePayrollStatusSyncJob.perform_now(ack.id)
      AirePayrollCalendarSourceRefreshJob.perform_now(source.id)
    end
    expect(enqueued_jobs).to be_empty
    expect([ ack, publication, event, source ].map { |record| record.reload.attributes }).to eq(originals)
    expect(audits.pluck(:metadata).tally).to eq({ "disposition" => "pending_work_preserved" } => 3, { "disposition" => "retired" } => 1)
  end

  it "does not defer a retired job forever while connected payroll is paused, and resumes the same work after restoration" do
    id = ack.id
    source.update!(active: false)
    allow(ConnectedPayrollMode).to receive(:enabled?).and_return(false)
    2.times { AirePayrollStatusSyncJob.perform_now(id) }
    expect(enqueued_jobs).to be_empty
    expect(audits.count).to eq(1)
    source.update!(active: true)
    expect { AirePayrollStatusSyncJob.perform_now(id) }.to have_enqueued_job(AirePayrollStatusSyncJob).with(id)
    allow(ConnectedPayrollMode).to receive(:enabled?).and_return(true)
    client = instance_double(TimeTracking::Client)
    expect(TimeTracking::Client).to receive(:new).with(source).once.and_return(client)
    expect(client).to receive(:record_payroll_batch_processing_event).with(hash_including(event_id: ack.event_id)).once
    2.times { AirePayrollStatusSyncJob.perform_now(id) }
    expect(ack.reload.delivered_at).to be_present
    expect(audits.count).to eq(1)
  end

  it "dispatches another company's live calendar in the same tick when a retired row's audit fails" do
    retired = publication
    source.update!(active: false)
    live = create(:aire_payroll_calendar_publication)
    allow(described_class).to receive(:stop?).and_call_original
    allow(described_class).to receive(:stop?).with(retired).and_raise(StandardError, "private detail")
    expect(Rails.logger).to receive(:error).once.with("Retirement audit failed: StandardError")

    AirePayrollCalendarDispatchJob.perform_now

    expect(enqueued_jobs).to contain_exactly(hash_including(job: AirePayrollCalendarDeliveryJob, args: [ live.id ]))
    expect(live.reload.delivery_enqueued_until).to be_present
    expect(retired.reload.delivery_enqueued_until).to be_nil
    expect(audits).to be_empty
    allow(described_class).to receive(:stop?).with(retired).and_call_original
    AirePayrollCalendarDispatchJob.perform_now
    expect(audits.pluck(:record_id)).to eq([ retired.id ])
  end

  it "keeps the active connection eligible even when a retired backlog fills a batch and the company has a native fence" do
    stub_const("AirePayrollCalendarPublication::BATCH_SIZE", 1)
    stub_const("AirePayrollEvent::BATCH_SIZE", 1)
    event
    ack
    source.update!(active: false)
    live = create(:time_tracking_source, company: company, source_type: "aire_services")
    live_calendar = create(:aire_payroll_calendar_period, company: company, time_tracking_source: live)
    live_pub = create(:aire_payroll_calendar_publication, aire_payroll_calendar_period: live_calendar)
    live_event = event.dup
    live_event.update!(aire_payroll_calendar_period: live_calendar, aire_payroll_calendar_publication: live_pub,
      time_tracking_source: live, event_id: SecureRandom.uuid)
    force_fence!(company, actor, state: "native_active", generation: 1, effective_on: live_calendar.pay_period.end_date + 1)
    AirePayrollCalendarDispatchJob.perform_now
    expect(enqueued_jobs.map { |job| [ job[:job], job[:args] ] }).to contain_exactly(
      [ AirePayrollCalendarDeliveryJob, [ live_pub.id ] ], [ AirePayrollEventVerificationJob, [ live_event.id ] ])
    expect(audits.pluck(:record_id)).to contain_exactly(publication.id, event.id)
    expect(live_event.reload.verification_enqueued_until).to be_present
    expect(live_pub.reload.delivery_enqueued_until).to be_present
  end

  it "records each authenticated late event once without ambient actor, payload, request or credential data" do
    payload = build_aire_finalized_event(calendar_period: calendar, publication: publication, batch_payload: build_aire_batch_payload)
    source.update!(active: false)
    Current.user = actor
    Current.request_id = Current.ip_address = Current.user_agent = "private-request"
    expect(AirePayrollEvent).not_to receive(:dispatch_one!)
    receive_event = lambda do |secret|
      AirePayrollEvents::Receiver.new(payload: payload, shared_secret: secret, idempotency_key: payload.fetch("event_id")).call
    end
    refusals = AuditLog.where(action: described_class::INBOUND_ACTION)
    expect { receive_event.call("invalid") }.to raise_error(AirePayrollEvents::Receiver::UnauthorizedError)
    expect(refusals).to be_empty
    2.times do
      2.times { expect { receive_event.call(source.shared_secret) }.to raise_error(AirePayrollEvents::Receiver::UnauthorizedError) }
      payload["event_id"] = SecureRandom.uuid
    end
    expect(refusals.count).to eq(2)
    refusals.each do |row|
      expect(row.metadata).to match("disposition" => "refused", "event_sha256" => /\A[0-9a-f]{64}\z/)
      expect(row).to have_attributes(user_id: nil, actor_email: nil, ip_address: nil, request_id: nil,
        user_agent: nil, subject_name: nil, actor_type: "system_job", company_id: company.id)
    end
    expect(enqueued_jobs).to be_empty
    expect(AirePayrollEvent.count).to eq(0)
  end

  it "keeps history approval queued if a retirement disposition cannot be written" do
    operation = AireHistoryOperation.create!(company: company, time_tracking_source: source, actor: actor,
      kind: "approve", request_key: SecureRandom.uuid)
    source.update!(active: false)
    allow(AuditLog).to receive(:record!).and_raise("audit unavailable")
    expect { AireHistoryOperationJob.perform_now(operation.id) }.to raise_error("audit unavailable")
    expect(operation.reload).to have_attributes(status: "queued", finished_at: nil, error: nil)
  end

  it "keeps an unscheduled failed calendar in the drain until replaced" do
    publication.update!(delivery_status: "failed", next_delivery_attempt_at: nil)
    expect(Timekeeping::Retirement::PendingWork.counts(company)["calendar_publications"]).to eq(1)
    create(:aire_payroll_calendar_publication, aire_payroll_calendar_period: calendar, schedule_version: 2, delivery_status: "delivered")
    expect(Timekeeping::Retirement::PendingWork.counts(company)["calendar_publications"]).to eq(0)
  end

  context "with a real accounting outbox", :check_write_guard do
    include_context "exact source correction fixtures"

    it "retains the signed receipt and does not retry against a disabled source" do
      receipt = confirm.time_tracking_correction_receipt
      receipt.update!(enqueued_at: nil)
      original = receipt.reload.attributes
      clear_enqueued_jobs
      source.update!(active: false)
      expect(TimeTracking::Client).not_to receive(:new)
      2.times do
        TimeTrackingCorrectionReceipt.dispatch_pending!
        TimeTrackingCorrectionReceiptJob.perform_now(receipt.id)
      end
      expect(receipt.reload.attributes).to eq(original)
      expect(enqueued_jobs).to be_empty
      expect(audits.where(record_type: "TimeTrackingCorrectionReceipt").count).to eq(1)
      expect(Timekeeping::Retirement::PendingWork.counts(company)["correction_receipts"]).to eq(1)
    end
  end
end
