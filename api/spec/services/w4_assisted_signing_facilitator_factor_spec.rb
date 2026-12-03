# frozen_string_literal: true

require "rails_helper"

RSpec.describe W4AssistedSigning, ".facilitator_second_factor_required?" do
  before { allow(MfaPolicy).to receive(:enabled?).and_return(false) }

  it "requires a second factor for real companies in every deployment, including staging" do
    allow(StagingOutboundPolicy).to receive(:staging?).and_return(true)

    expect(described_class.facilitator_second_factor_required?(instance_double(Company, demo?: false))).to be(true)
  end

  it "lets demo companies use a recent first factor while MFA is off" do
    demo = instance_double(Company, demo?: true)

    expect(described_class.facilitator_second_factor_required?(demo)).to be(false)
  end
end
