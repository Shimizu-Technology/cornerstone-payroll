# frozen_string_literal: true

require "rails_helper"

RSpec.describe W4SigningChannel do
  def signature(mode: "self_service", invite_id: nil, auth_level: "second_factor")
    EmployeeW4Signature.new(signing_mode: mode, employee_w4_invite_id: invite_id, auth_level: auth_level)
  end

  it "names each way a W-4 comes in" do
    expect(described_class.for_signature(signature(invite_id: 5))).to eq(described_class::EMAILED_LINK)
    expect(described_class.for_signature(signature(auth_level: "email_code"))).to eq(described_class::EMAILED_LINK)
    expect(described_class.for_signature(signature)).to eq(described_class::EMPLOYEE_APP)
    expect(described_class.for_signature(signature(mode: "assisted_in_person"))).to eq(described_class::ASSISTED)
    expect(described_class.for_signature(nil)).to eq(described_class::PAPER)
  end

  it "reads an election by its source, and names nothing for a record that wasn't a received form" do
    expect(described_class.for_election(EmployeeW4Election.new(source: "employee_esigned", employee_w4_signature: signature(invite_id: 5))))
      .to eq(described_class::EMAILED_LINK)
    expect(described_class.for_election(EmployeeW4Election.new(source: "paper"))).to eq(described_class::PAPER)
    %w[staff legacy_profile default_withholding agency_lock_in].each do |source|
      expect(described_class.for_election(EmployeeW4Election.new(source: source))).to be_nil
    end
  end
end
