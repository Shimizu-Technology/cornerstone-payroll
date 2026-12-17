# frozen_string_literal: true

require "rails_helper"

# p5.04 (#901): a retained remote receipt is checked offline exactly as the
# client's historical check does, without building a TimeTracking::Client, for
# a source that is now turned off. And the historical readers keep working
# with AIRE detached, with no client.
RSpec.describe Timekeeping::Retirement::OfflineReceiptVerifier, :detached_check_corrections do
  let(:fixture) { JSON.parse(File.read(Rails.root.join("spec/fixtures/payroll_obligation_correction_v1.json"))) }
  let(:attributes) do
    { source_type: "custom", remote_source_identifier: "aire_services", source_protocol: "shimizu_time_payroll",
      source_protocol_version: "1.0", expected_source_instance_id: fixture.dig("request", "obligation_correction", "source_instance_id"),
      identity_verified_at: Time.current, source_capabilities: %w[payroll_obligation_correction_v1] }
  end
  let(:live_source) { create(:time_tracking_source, **attributes) }
  let(:detached_source) { create(:time_tracking_source, **attributes, active: false) }
  let(:link_class) { Struct.new(:accepted_receipt, :payload, :original_allocation, keyword_init: true) }

  def offline(response, request = fixture.fetch("request"))
    link = link_class.new(accepted_receipt: response, payload: request,
      original_allocation: Struct.new(:time_tracking_source).new(detached_source))
    described_class.verify_retained_remote!(link)
  rescue described_class::Error
    :refused
  end

  def online(response, request = fixture.fetch("request"))
    TimeTracking::Client.new(live_source).validate_financial_correction_receipt!(response, expected: request, historical: true)
  rescue TimeTracking::Client::Error
    :refused
  end

  def mutations
    base = fixture.fetch("response")
    variants = { "as sealed" => base }
    %w[external_pay_period_id external_payroll_item_id source_line_key source_user_uuid status event_id].each do |key|
      variants["wrong #{key}"] = base.deep_dup.tap { |response| response["entry_processing"][key] = "wrong" }
    end
    variants["wrong hours"] = base.deep_dup.tap { |response| response["entry_processing"]["total_hours"] = "99.00" }
    variants["metadata nil"] = base.deep_dup.tap { |response| response["entry_processing"]["metadata"] = nil }
    variants["wrong digest"] = base.deep_dup.tap { |response| response["obligation_correction"]["request_digest"] = "wrong" }
    variants["wrong command"] = base.deep_dup.tap { |response| response["obligation_correction"]["command"] = {} }
    variants["bad binding"] = base.deep_dup.tap { |response| response["obligation_correction"]["binding_id"] = "0" }
    variants["other installation"] = base.deep_dup.tap { |response| response["integration"]["source_instance_id"] = SecureRandom.uuid }
    variants["no descriptor"] = base.deep_dup.tap { |response| response["integration"]["capabilities"] = [] }
    variants
  end

  it "agrees with the client's historical check on every variant, without building a client" do
    expected = mutations.transform_values { |response| online(response) }
    expect(expected.fetch("as sealed")).to be(true)
    expect(expected.except("as sealed").values).to all(eq(:refused))

    allow(TimeTracking::Client).to receive(:new).and_raise("TimeTracking::Client must not be built while AIRE is detached")
    expect(mutations.transform_values { |response| offline(response) }).to eq(expected)
  end

  it "refuses a receipt that was never accepted" do
    link = instance_double(TimeTrackingFinancialCorrectionLink, accepted?: false)
    expect { described_class.verify!(link) }.to raise_error(described_class::Error, /never accepted/)
  end

  describe "historical readers with AIRE detached" do
    let!(:check) { build_legacy_check! }

    it "read status, receipts and time evidence with no client and no HTTP" do
      allow(TimeTracking::Client).to receive(:new).and_raise("TimeTracking::Client must not be built while AIRE is detached")
      allow(Net::HTTP).to receive(:start).and_raise("no HTTP while AIRE is detached")

      expect(TimeTracking::AllocationStatusSummary.call(check.import.reload)).to be_a(Hash)
      expect { PaymentCancellationSyncState.for(check.item) }.not_to raise_error
      TimeTrackingEmployeeMapping.create!(company: check.company, time_tracking_source: check.source, employee: check.employee,
        source_user_id: "91", source_user_uuid: check.allocation.source_user_uuid)
      evidence = EmployeeHoursEvidence.new(employee: check.employee, actor: check.admin).call
      expect(evidence[:status]).to eq("unavailable")
      expect(check.item.aire_payroll_entry_acknowledgements.map(&:status)).to eq(%w[payment_prepared payment_issued])
    end

    it "refuses an exact-line correction against the detached source before building a client" do
      enable_detached_gate!
      allow(TimeTracking::Client).to receive(:new).and_raise("TimeTracking::Client must not be built while AIRE is detached")
      service = TimeTracking::ExactLineCorrectionService.new(import: check.import, actor: check.admin, source_user_id: "91",
        source_time_entry_id: "41", line_key: "flight:41")
      expect { service.send(:fetch_remote_proof) }.to raise_error(ArgumentError, /availability changed/)
    end

    it "refuses manual allocation work on the detached source before any request" do
      allow(TimeTracking::Client).to receive(:new).and_raise("TimeTracking::Client must not be built while AIRE is detached")
      expect do
        TimeTracking::ManualAllocationService.new(pay_period: check.period, source: check.source, actor: check.admin).create!(
          payroll_item_id: check.item.id, source_time_entry_id: "77", source_time_entry_version: 0,
          source_user_uuid: check.allocation.source_user_uuid, regular_hours: 1, overtime_hours: 0,
          original_work_date: check.period.start_date, note: "Synthetic manual hours")
      end.to raise_error(TimeTracking::ManualAllocationService::Error, /active time-tracking source/)
    end
  end
end
