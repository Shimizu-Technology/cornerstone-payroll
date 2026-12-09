# frozen_string_literal: true

require "rails_helper"

# p2.10: a company without native time still sees connected time-tracking
# corrections that are approved but not yet confirmed by the source.
RSpec.describe PayrollSourceFreshness, "connected corrections awaiting delivery" do
  include_context "exact source correction fixtures"

  it "lists an unconfirmed connected correction even when native sealing does not apply" do
    disposition = confirm
    receipt = disposition.time_tracking_correction_receipt
    corrective_run = disposition.corrective_payroll_item.pay_period
    expect(receipt.delivered_at).to be_nil

    payload = described_class.new(corrective_run).status_payload

    expect(payload).to include("applies" => false, "state" => "not_applicable", "awaiting_delivery_count" => 1)
    expect(payload["accepted_corrections_awaiting_delivery"]).to contain_exactly(include(
      "source" => "connected_time_tracking", "id" => receipt.id, "status" => "pending",
      "employee_names" => [ employee.full_name ]
    ))

    receipt.update!(delivered_at: Time.current)
    expect(described_class.new(corrective_run).status_payload).to include("awaiting_delivery_count" => 0)
  end
end
