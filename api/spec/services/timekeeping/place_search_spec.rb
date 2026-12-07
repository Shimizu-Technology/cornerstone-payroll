# frozen_string_literal: true

require "rails_helper"
require "webmock/rspec"

RSpec.describe Timekeeping::PlaceSearch do
  let(:endpoint) { %r{\Ahttps://nominatim\.openstreetmap\.org/search\?} }

  around do |example|
    saved = ENV.to_h.slice(described_class::PROVIDER_ENV, "DEPLOYMENT_ENV")
    example.run
  ensure
    [ described_class::PROVIDER_ENV, "DEPLOYMENT_ENV" ].each { |key| ENV[key] = saved[key] }
  end

  it "sends only the query to the fixed provider host and returns clean results" do
    stub = stub_request(:get, endpoint)
      .with(query: hash_including("q" => "Tamuning Guam", "format" => "jsonv2", "limit" => "5"),
        headers: { "User-Agent" => described_class::USER_AGENT })
      .to_return(status: 200, body: [
        { "display_name" => "  Tamuning,   Guam ", "lat" => "13.4878", "lon" => "144.7811" },
        { "display_name" => "Bad", "lat" => "999", "lon" => "1" },
        "junk"
      ].to_json)

    expect(described_class.search("  Tamuning   Guam ")).to eq([ { label: "Tamuning, Guam", latitude: 13.4878, longitude: 144.7811 } ])
    expect(stub).to have_been_requested.once
  end

  it "turns provider errors, timeouts and bad bodies into a typed failure" do
    stub_request(:get, endpoint).to_return(status: 503)
    expect { described_class.search("Hagatna") }.to raise_error(described_class::Error) { |error| expect(error.code).to eq("place_search_failed") }

    stub_request(:get, endpoint).to_timeout
    expect { described_class.search("Hagatna") }.to raise_error(described_class::Error) { |error| expect(error.code).to eq("place_search_failed") }

    stub_request(:get, endpoint).to_return(status: 200, body: "{not json")
    expect { described_class.search("Hagatna") }.to raise_error(described_class::Error) { |error| expect(error.code).to eq("place_search_failed") }
  end

  it "makes no request when switched off, in staging, or for a bad query" do
    ENV[described_class::PROVIDER_ENV] = "off"
    expect { described_class.search("Hagatna") }.to raise_error(described_class::Error) { |error| expect(error.code).to eq("place_search_unavailable") }

    ENV.delete(described_class::PROVIDER_ENV)
    ENV["DEPLOYMENT_ENV"] = "staging"
    expect { described_class.search("Hagatna") }.to raise_error(StagingOutboundPolicy::Blocked)

    ENV.delete("DEPLOYMENT_ENV")
    expect { described_class.search("ab") }.to raise_error(described_class::Error) { |error| expect(error.code).to eq("invalid_query") }
    expect { described_class.search("x" * 201) }.to raise_error(described_class::Error)
    expect(a_request(:get, endpoint)).not_to have_been_made
  end

  it "shares one per-minute budget across every caller" do
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    stub_request(:get, endpoint).to_return(status: 200, body: "[]")

    described_class::RATE_LIMIT_PER_MINUTE.times { |index| described_class.search("place #{index}") }
    expect { described_class.search("one more place") }
      .to raise_error(described_class::Error) { |error| expect(error.code).to eq("place_search_rate_limited") }
    # A cached answer costs nothing.
    expect(described_class.search("place 0")).to eq([])
  end
end
