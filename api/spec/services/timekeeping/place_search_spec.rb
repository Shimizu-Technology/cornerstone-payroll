# frozen_string_literal: true

require "rails_helper"
require "webmock/rspec"

RSpec.describe Timekeeping::PlaceSearch do
  include ActiveSupport::Testing::TimeHelpers

  let(:endpoint) { %r{\Ahttps://nominatim\.openstreetmap\.org/search\?} }
  let(:google_endpoint) { "https://places.googleapis.com/v1/places:searchText" }

  around do |example|
    saved = ENV.to_h.slice(described_class::PROVIDER_ENV, described_class::GOOGLE_KEY_ENV, "DEPLOYMENT_ENV")
    ENV[described_class::PROVIDER_ENV] = "nominatim"
    ENV.delete(described_class::GOOGLE_KEY_ENV)
    ENV["DEPLOYMENT_ENV"] = "test"
    example.run
  ensure
    [ described_class::PROVIDER_ENV, described_class::GOOGLE_KEY_ENV, "DEPLOYMENT_ENV" ].each { |key| ENV[key] = saved[key] }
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

  it "defaults a blank provider setting to Nominatim" do
    ENV[described_class::PROVIDER_ENV] = ""

    expect(described_class.provider).to eq(:nominatim)
    expect(described_class.enabled?).to be(true)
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

  it "keeps Google completely disabled when selected without a server key" do
    ENV[described_class::PROVIDER_ENV] = "google"
    ENV.delete(described_class::GOOGLE_KEY_ENV)

    expect(described_class.enabled?).to be(false)
    expect(described_class.provider).to be_nil
    expect { described_class.search("Hagatna") }.to raise_error(described_class::Error) do |error|
      expect(error.code).to eq("place_search_unavailable")
      expect(error.message).to match(/drag the pin on the map/i)
      expect(error.message).to include("latitude and longitude")
    end
    expect(a_request(:post, google_endpoint)).not_to have_been_made
    expect(a_request(:get, endpoint)).not_to have_been_made
  end

  it "uses fixed-host Google Places Text Search with a Guam bias and returns the shared result shape" do
    ENV[described_class::PROVIDER_ENV] = "google"
    ENV[described_class::GOOGLE_KEY_ENV] = "server-only-test-key"
    stub = stub_request(:post, google_endpoint)
      .with(headers: { "X-Goog-Api-Key" => "server-only-test-key", "X-Goog-FieldMask" => "places.displayName,places.formattedAddress,places.location" })
      .to_return(status: 200, body: {
        places: [
          { formattedAddress: "Tamuning, Guam", displayName: { text: "Tamuning" }, location: { latitude: 13.48781234, longitude: 144.78112345 } },
          { formattedAddress: "Bad", location: { latitude: 200, longitude: 1 } }
        ]
      }.to_json)

    expect(described_class.provider).to eq(:google)
    expect(described_class.search("coffee shop")).to eq([
      { label: "Tamuning, Guam", latitude: 13.487812, longitude: 144.781123 }
    ])
    expect(stub).to have_been_requested.once
    expect(a_request(:post, google_endpoint).with { |request|
      body = JSON.parse(request.body)
      expect(body).to include("textQuery" => "coffee shop", "pageSize" => 5)
      expect(body.dig("locationBias", "circle", "center")).to eq("latitude" => 13.4443, "longitude" => 144.7937)
      expect(body.dig("locationBias", "circle", "radius")).to eq(50_000.0)
    }).to have_been_made.once
  end

  it "does not bias a Google query that names a region" do
    ENV[described_class::PROVIDER_ENV] = "google"
    ENV[described_class::GOOGLE_KEY_ENV] = "server-only-test-key"
    stub_request(:post, google_endpoint).to_return(status: 200, body: { places: [] }.to_json)

    expect(described_class.search("coffee shop, Honolulu Hawaii")).to eq([])
    expect(a_request(:post, google_endpoint).with { |request| !JSON.parse(request.body).key?("locationBias") }).to have_been_made.once
  end

  it "handles Google errors, timeouts, oversized responses, and malformed JSON cleanly" do
    ENV[described_class::PROVIDER_ENV] = "google"
    ENV[described_class::GOOGLE_KEY_ENV] = "server-only-test-key"

    stub_request(:post, google_endpoint).to_return(status: 503)
    expect { described_class.search("Google server error") }.to raise_error(described_class::Error) { |error|
      expect(error.code).to eq("place_search_failed")
      expect(error.message).to match(/drag the pin/i)
    }

    stub_request(:post, google_endpoint).to_timeout
    expect { described_class.search("Google timeout") }.to raise_error(described_class::Error) { |error| expect(error.code).to eq("place_search_failed") }

    stub_request(:post, google_endpoint).to_return(status: 200, body: "{" * (described_class::MAX_BODY_BYTES + 1))
    expect { described_class.search("Google oversized") }.to raise_error(described_class::Error) { |error| expect(error.code).to eq("place_search_failed") }

    stub_request(:post, google_endpoint).to_return(status: 200, body: "not json")
    expect { described_class.search("Google malformed") }.to raise_error(described_class::Error) { |error| expect(error.code).to eq("place_search_failed") }
  end

  it "applies the staging outbound block before making a Google request" do
    ENV[described_class::PROVIDER_ENV] = "google"
    ENV[described_class::GOOGLE_KEY_ENV] = "server-only-test-key"
    ENV["DEPLOYMENT_ENV"] = "staging"

    expect { described_class.search("Hagatna") }.to raise_error(StagingOutboundPolicy::Blocked)
    expect(a_request(:post, google_endpoint)).not_to have_been_made
  end

  it "enforces one-second spacing between uncached requests while serving cached queries" do
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    stub = stub_request(:get, endpoint).to_return(status: 200, body: "[]")

    travel_to(Time.utc(2026, 12, 6, 12, 0, 0)) do
      expect(described_class.search("Hagatna")).to eq([])
      expect { described_class.search("Tamuning") }
        .to raise_error(described_class::Error) { |error| expect(error.code).to eq("place_search_rate_limited") }
      # Cached answers bypass the spacing gate.
      expect(described_class.search("Hagatna")).to eq([])
      expect(stub).to have_been_requested.once

      travel 1.second
      expect(described_class.search("Tamuning")).to eq([])
      expect(stub).to have_been_requested.twice
    end
  end

  it "shares one per-minute budget across every caller" do
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    stub_request(:get, endpoint).to_return(status: 200, body: "[]")

    travel_to(Time.utc(2026, 12, 6, 12, 0, 0)) do
      described_class::RATE_LIMIT_PER_MINUTE.times do |index|
        described_class.search("place #{index}")
        travel 2.seconds
      end
      expect { described_class.search("one more place") }
        .to raise_error(described_class::Error) { |error| expect(error.code).to eq("place_search_rate_limited") }
      # A cached answer costs nothing.
      expect(described_class.search("place 0")).to eq([])
    end
  end
end
