# frozen_string_literal: true

require "rails_helper"
require "webmock/rspec"

# A password, then a text code, is two factors only while nobody can start a
# Clerk sign-in from the phone itself (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md §4).
RSpec.describe ClerkPhoneSignInGuard do
  let(:cache) { ActiveSupport::Cache::MemoryStore.new }
  let(:issuer) { "https://clerk.example.test" }

  # The shape Clerk's Frontend API environment returned on the development
  # instance with the §8 settings applied (Dec 17, 2026).
  def settings(phone_first: [], phone_second: [ "phone_code" ], identifier: false, password: true, mode: "restricted")
    { "sign_up" => { "mode" => mode }, "attributes" => {
      "phone_number" => { "enabled" => true, "used_for_first_factor" => identifier, "first_factors" => phone_first,
                          "used_for_second_factor" => phone_second.any?, "second_factors" => phone_second },
      "password" => { "enabled" => password }
    } }
  end

  before { Current.reset }

  it "passes only when the phone is no sign-in identifier, has no first factors, takes text codes as the second step, and passwords are on" do
    expect(described_class.settings_safe?(settings)).to be(true)
    expect(described_class.settings_safe?(settings(phone_first: [ "phone_code" ]))).to be(false)
    expect(described_class.settings_safe?(settings(phone_first: [ "reset_password_phone_code" ]))).to be(false)
    expect(described_class.settings_safe?(settings(phone_second: []))).to be(false)
    expect(described_class.settings_safe?(settings(identifier: true))).to be(false)
    expect(described_class.settings_safe?(settings(password: false))).to be(false)
    expect(described_class.settings_safe?(nil)).to be(false)
  end

  it "needs production to stay invite-only, but lets a development instance (staging, local) be open" do
    expect(described_class.settings_safe?(settings(mode: "public"))).to be(false)
    expect(described_class.settings_safe?(settings(mode: "public"), restricted: false)).to be(true)
    expect(described_class.safe?(issuer: issuer, cache: cache, fetch: ->(_) { settings(mode: "public") })).to be(false)
    Current.reset
    expect(described_class.safe?(issuer: "https://viable-wombat-55.clerk.accounts.dev", cache: cache,
      fetch: ->(_) { settings(mode: "public") })).to be(true)
  end

  it "remembers a pass, never a refusal or a failure, and refuses when it can't read Clerk" do
    calls = 0
    fetch = ->(_issuer) { calls += 1; calls == 1 ? nil : settings }

    expect(described_class.safe?(issuer: issuer, cache: cache, fetch: fetch)).to be(false)
    Current.reset
    expect(described_class.safe?(issuer: issuer, cache: cache, fetch: fetch)).to be(true)
    Current.reset
    expect(described_class.safe?(issuer: issuer, cache: cache, fetch: fetch)).to be(true)
    expect(calls).to eq(2)

    Current.reset
    expect(described_class.safe?(issuer: issuer, cache: cache, fetch: ->(_) { raise SocketError })).to be(true) # still cached
    Current.reset
    expect(described_class.safe?(issuer: "https://other.example.test", cache: cache, fetch: ->(_) { raise SocketError })).to be(false)
    Current.reset
    expect(described_class.safe?(issuer: nil, cache: cache, fetch: ->(_) { settings })).to be(false)
  end

  it "reads only an HTTPS Frontend API" do
    expect { described_class.fetch_user_settings("http://clerk.example.test") }.to raise_error(ArgumentError, /HTTPS/)
    expect(described_class.safe?(issuer: "http://clerk.example.test", cache: cache)).to be(false)
  end

  it "stops reading an answer larger than the cap" do
    stub_request(:get, "https://clerk.example.test/v1/environment").to_return(status: 200, body: "x" * (described_class::MAX_BYTES + 1))
    expect { described_class.fetch_user_settings("https://clerk.example.test") }.to raise_error(IOError, /too large/)
    expect(described_class.safe?(issuer: issuer, cache: cache)).to be(false)
  end

  it "answers once per request" do
    calls = 0
    fetch = ->(_issuer) { calls += 1; nil }
    3.times { described_class.safe?(issuer: issuer, cache: cache, fetch: fetch) }
    expect(calls).to eq(1)
  end
end
