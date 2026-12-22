# frozen_string_literal: true

require "rails_helper"

RSpec.describe TaxIntakeOfficeNetwork do
  def office?(ip, raw)
    described_class.office?(ip, env: { described_class::ENV_KEY => raw })
  end

  it "matches single addresses and CIDR ranges, IPv4 and IPv6" do
    raw = "203.0.113.10, 198.51.100.0/29 ,2001:db8:1234::/48"

    expect(office?("203.0.113.10", raw)).to be(true)
    expect(office?("198.51.100.7", raw)).to be(true)
    expect(office?("2001:db8:1234:5::1", raw)).to be(true)
    expect(office?("203.0.113.11", raw)).to be(false)
    expect(office?("198.51.100.8", raw)).to be(false)
    expect(office?("2001:db8:1235::1", raw)).to be(false)
  end

  it "ignores ranges wider than /24 or /48 and invalid entries, and counts them" do
    raw = "0.0.0.0/0, 203.0.113.0/23, ::/0, not-an-ip, 192.0.2.5"
    env = { described_class::ENV_KEY => raw }

    expect(office?("203.0.113.1", raw)).to be(false)
    expect(office?("8.8.8.8", raw)).to be(false)
    expect(office?("192.0.2.5", raw)).to be(true)
    expect(described_class.rejected_count(env: env)).to eq(4)
    expect(described_class.configured_count(env: env)).to eq(1)
  end

  it "treats a blank setting, a blank address or a bad address as not an office" do
    expect(office?("203.0.113.10", nil)).to be(false)
    expect(office?("203.0.113.10", " , ")).to be(false)
    expect(office?(nil, "203.0.113.10")).to be(false)
    expect(office?("garbage", "203.0.113.10")).to be(false)
  end
end
