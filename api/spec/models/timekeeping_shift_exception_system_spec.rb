# frozen_string_literal: true

require "rails_helper"

# Piece 1b: "system" is the 12-hour automatic close, for a long-break review only, with nobody on record.
RSpec.describe TimekeepingShiftException, "system channel" do
  def errors_for(**attributes)
    row = described_class.new(
      authority_kind: "worker_report", exception_type: "long_break_review", capture_channel: "system",
      metadata: { "break_id" => "1" }, **attributes
    )
    row.valid?
    row.errors
  end

  it "needs no person for the automatic close's long-break review, and reads as System" do
    errors = errors_for
    expect(errors[:actor_user]).to be_empty
    expect(errors[:capture_channel]).to be_empty
    expect(errors[:exception_type]).to be_empty
    expect(described_class.new(capture_channel: "system").actor_label).to eq("System")
  end

  it "refuses system for anything but a long-break review, and with a person, link or kiosk on it" do
    expect(errors_for(exception_type: "meal_waiver", worker_consented: true)[:exception_type])
      .to include("must be long_break_review for a system exception")
    expect(errors_for(actor_user_id: 1)[:actor_user]).to include("must be blank for a system exception")
    expect(errors_for(employee_account_link_id: 1)[:employee_account_link]).to include("must be blank for a system exception")
    expect(errors_for(kiosk_device_id: 1)[:kiosk_device]).to include("must be blank for non-kiosk exceptions")
  end

  it "still needs a person on every other channel but the kiosk" do
    expect(errors_for(capture_channel: "manual_recovery")[:actor_user]).to include("can't be blank")
  end

  it "has plain words for every channel in Activity History" do
    expect(Timekeeping::ActivityHistory::CHANNEL_LABELS.keys).to include(*described_class::CAPTURE_CHANNELS)
  end
end
