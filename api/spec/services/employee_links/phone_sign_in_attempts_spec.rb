# frozen_string_literal: true

require "rails_helper"

# Payroll's own limits on phone sign-in passwords, which Clerk doesn't limit
# (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md §3).
RSpec.describe EmployeeLinks::PhoneSignInAttempts do
  let(:cache) { ActiveSupport::Cache::MemoryStore.new }
  let(:now) { Time.utc(2026, 12, 18, 2, 10) }

  def take(phone: "+16715550123", ip: "203.0.113.5", device: nil, at: now)
    described_class.new(phone, ip: ip, device: device, cache: cache, now: at).take
  end

  it "gives one number ten tries from one network, and starts over the next hour" do
    expect(Array.new(11) { take }.tally).to eq(ok: 10, limited: 1)
    expect(take(ip: "203.0.113.6")).to eq(:ok)
    expect(take(at: now + 1.hour)).to eq(:ok)
    expect(described_class.new("x", ip: "203.0.113.5", now: now).retry_after).to eq(3000)
  end

  it "lets one network spend only ten of a number's fifty, so using them up takes more than four networks" do
    4.times { |n| 30.times { take(ip: "198.51.100.#{n}") } }
    expect(take(ip: "198.51.100.50")).to eq(:ok)
    9.times { take(ip: "198.51.100.50") }
    expect(take(ip: "198.51.100.51")).to eq(:limited)
  end

  it "limits one network across numbers, and everyone together" do
    expect(Array.new(101) { |n| take(phone: "+1671555#{1000 + n}") }.tally).to eq(ok: 100, limited: 1)

    stub_const("#{described_class}::GLOBAL_LIMIT", 103)
    expect(Rails.logger).to receive(:error).with(/Everyone's sign-in limit/).once
    expect(Array.new(6) { |n| take(phone: "+1671556#{1000 + n}", ip: "192.0.2.#{n}") }.tally).to eq(ok: 3, limited: 3)
    expect(take(ip: "192.0.2.99", device: "known")).to eq(:ok)
  end

  it "gives a known device its own ten, and a number's known devices fifty together" do
    expect(Array.new(11) { take(device: "a") }.tally).to eq(ok: 10, limited: 1)
    results = %w[b c d e f].flat_map { |device| Array.new(10) { take(device: device) } }
    expect(results.tally).to eq(ok: 40, limited: 10)
    expect(take).to eq(:ok)
  end

  it "counts on Solid Cache under a lock on the key, which a new hour's first tries need" do
    solid = instance_double(SolidCache::Store, increment: 1)
    allow(solid).to receive(:is_a?) { |type| type == SolidCache::Store }
    connection = instance_double(ActiveRecord::ConnectionAdapters::PostgreSQLAdapter)
    allow(connection).to receive(:transaction).and_yield
    entry = class_double(ActiveRecord::Base)
    allow(entry).to receive(:with_connection).and_yield(connection)
    stub_const("SolidCache::Entry", entry)
    expect(connection).to receive(:execute).with(/\ASELECT pg_advisory_xact_lock\(-?\d+\)\z/).exactly(4).times
    expect(described_class.new("+16715550123", ip: "203.0.113.5", cache: solid, now: now).take).to eq(:ok)
  end

  it "counts an IPv6 customer as one network, and an IPv4 address the same however it's written" do
    expect(described_class.network("2001:db8:1:2:aaaa::1")).to eq(described_class.network("2001:db8:1:ff:bbbb::9"))
    expect(described_class.network("2001:db8:1:100::1")).not_to eq(described_class.network("2001:db8:1:2::1"))
    expect(described_class.network("::ffff:203.0.113.5")).to eq("203.0.113.5")
    expect(described_class.network("nonsense")).to eq("nonsense")
  end

  it "shares its counts between processes using the same store, including simultaneous tries" do
    results = Array.new(30) { Thread.new { take } }.map(&:value)
    expect(results.tally).to eq(ok: 10, limited: 20)
  end

  it "refuses when the store is down, can't count, or belongs to one process in production" do
    allow(cache).to receive(:increment).and_return(nil)
    expect(take).to eq(:unavailable)
    allow(cache).to receive(:increment).and_raise(ActiveRecord::ConnectionNotEstablished)
    expect(take).to eq(:unavailable)

    allow(cache).to receive(:increment).and_call_original
    allow(Rails.env).to receive(:production?).and_return(true)
    expect(take).to eq(:unavailable)
  end

  it "keeps no phone number or address in its keys" do
    expect(cache).to receive(:increment).at_least(:once) do |key, *|
      expect(key).not_to match(/6715550123|203\.0\.113/)
      1
    end
    take
  end
end
