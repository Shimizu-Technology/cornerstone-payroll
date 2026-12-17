# frozen_string_literal: true

require "rails_helper"

# Where a sign-in phone may be from: config/phone_sign_in_regions.yml, turned
# on by PHONE_SIGN_IN_REGIONS (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md).
RSpec.describe PhoneSignInRegions do
  it "places US, Guam and Northern Mariana Islands numbers, and turns on only the US and Guam by default" do
    expect(described_class.region_for("+12125550123")).to eq("US")
    expect(described_class.region_for("+16715550123")).to eq("GU")
    expect(described_class.region_for("+16705550123")).to eq("MP")
    # 656 is Tampa (an 813 overlay), not Canada.
    expect(described_class.region_for("+16565550123")).to eq("US")
    expect(described_class.enabled(env: {})).to eq(%w[GU US])
    expect(described_class.labels(env: {})).to eq([ "Guam", "United States" ])
    %w[+12125550123 +16715550123].each { |phone| expect(described_class.allowed?(phone, env: {})).to be(true) }
    expect(described_class.allowed?("+16705550123", env: {})).to be(false)
    expect(described_class.allowed?("+16705550123", env: { "PHONE_SIGN_IN_REGIONS" => "US,GU,MP" })).to be(true)
  end

  it "refuses the rest of +1 (Canada, the Caribbean, Puerto Rico, toll-free, service codes) and other countries" do
    %w[+14165550123 +18765550123 +17875550123 +18005550123 +18825550123 +15005550123 +15225550123 +17005550123
       +16335550123 +14115550123 +12125550 +447946095800 6715550123].each do |phone|
      expect(described_class.allowed?(phone, env: {})).to be(false), phone
    end
  end

  it "turns regions on and off from PHONE_SIGN_IN_REGIONS, ignoring unknown codes" do
    env = { "PHONE_SIGN_IN_REGIONS" => " gu, ZZ " }
    expect(described_class.enabled(env: env)).to eq(%w[GU])
    expect(described_class.allowed?("+16715550123", env: env)).to be(true)
    expect(described_class.allowed?("+12125550123", env: env)).to be(false)
    expect(described_class.allowed?("+16705550123", env: env)).to be(false)
  end
end
