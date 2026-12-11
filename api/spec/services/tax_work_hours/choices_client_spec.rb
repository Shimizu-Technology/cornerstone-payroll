# frozen_string_literal: true

require "rails_helper"
require "webmock/rspec"

RSpec.describe TaxWorkHours::ChoicesClient do
  let(:configuration) { TaxWorkHours::Configuration.new(base_url: "https://tax.example.test", secret: "spec-secret") }
  let(:now) { Time.utc(2026, 12, 7, 1, 0, 0) }
  let(:client) { described_class.new(configuration: configuration, sleeper: ->(_seconds) { }, clock: -> { now }) }
  let(:body) { work_choices_feed.to_json }

  def stub_tax(status: 200, response_body: body)
    stub_request(:get, "https://tax.example.test/api/v1/payroll/work_choices").to_return(status: status, body: response_body)
  end

  it "signs the request for the work choices path with no query and returns the feed" do
    request = stub_tax.with do |req|
      req.headers["X-Work-Hours-Timestamp"] == now.to_i.to_s &&
        req.headers["X-Work-Hours-Signature"] ==
          OpenSSL::HMAC.hexdigest("SHA256", "spec-secret",
            [ "GET", "/api/v1/payroll/work_choices", "", now.to_i.to_s, OpenSSL::Digest::SHA256.hexdigest("") ].join("\n"))
    end

    expect(client.fetch).to include("catalog_revision" => "rev-1")
    expect(request).to have_been_requested
  end

  it "uses the work hours path only for hours" do
    expect(TaxWorkHours::Signer::PATH).to eq("/api/v1/payroll/work_hours")
    expect(described_class::PATH).to eq("/api/v1/payroll/work_choices")
  end

  it "keeps the base path of a mounted Tax address" do
    mounted = described_class.new(configuration: TaxWorkHours::Configuration.new(base_url: "https://tax.example.test/api-root/", secret: "s"),
                                  sleeper: ->(_) { }, clock: -> { now })
    stub = stub_request(:get, "https://tax.example.test/api-root/api/v1/payroll/work_choices").to_return(status: 200, body: body)

    mounted.fetch
    expect(stub).to have_been_requested
  end

  it "reports not connected, unauthorized and server problems in plain language" do
    expect { described_class.new(configuration: TaxWorkHours::Configuration.new(base_url: nil, secret: nil)).fetch }
      .to raise_error(TaxWorkHours::Error) { |e| expect(e.code).to eq("not_connected") }

    stub_tax(status: 401)
    expect { client.fetch }.to raise_error(TaxWorkHours::Error) { |e| expect(e.code).to eq("unauthorized") }
  end

  it "retries a flaky response then gives up" do
    stub = stub_tax(status: 502)
    expect { client.fetch }.to raise_error(TaxWorkHours::Error) { |e| expect(e.code).to eq("server_error") }
    expect(stub).to have_been_requested.times(3)
  end

  it "refuses a feed that is incomplete or from another schema" do
    stub_tax(response_body: work_choices_feed.merge("schema_version" => "2.0").to_json)
    expect { client.fetch }.to raise_error(TaxWorkHours::Error, /schema/)

    stub_tax(response_body: work_choices_feed.except("catalog_revision").to_json)
    expect { client.fetch }.to raise_error(TaxWorkHours::Error, /revision missing/)

    stub_tax(response_body: work_choices_feed(tasks: [ { "id" => 1, "name" => "t", "is_active" => true } ]).to_json)
    expect { client.fetch }.to raise_error(TaxWorkHours::Error, /task 1 is incomplete/)

    stub_tax(response_body: "not json")
    expect { client.fetch }.to raise_error(TaxWorkHours::Error, /not JSON/)
  end

  describe "a feed Payroll can't mirror" do
    def refused(feed_body, message)
      stub_tax(response_body: feed_body.to_json)
      expect { client.fetch }.to raise_error(TaxWorkHours::Error) { |error|
        expect(error.code).to eq("bad_response")
        expect(error.message).to match(message)
      }
    end

    it "refuses a name longer than 240 characters, but takes exactly 240" do
      long = "x" * 241
      refused(work_choices_feed(clients: [ work_choices_feed["clients"][1].merge("name" => " #{long} ") ]), /client 1 is incomplete/)

      limit = work_choices_feed(clients: [ work_choices_feed["clients"][1].merge("name" => "y" * 240) ])
      stub_tax(response_body: limit.to_json)
      expect(client.fetch["clients"].first["name"]).to eq("y" * 240)
    end

    it "refuses ids that aren't positive integers" do
      refused(work_choices_feed(clients: [ work_choices_feed["clients"][1].merge("id" => 0) ]), /client 1 is incomplete/)
      refused(work_choices_feed(clients: [ work_choices_feed["clients"][1].merge("id" => -4) ]), /client 1 is incomplete/)
      refused(work_choices_feed(tasks: [ { "id" => 5, "category_id" => 0, "name" => "t", "is_active" => true } ]), /task 1 is incomplete/)
      refused(work_choices_feed(clients: [ work_choices_feed["clients"][1].merge("current_client_id" => -1) ]), /client 1 is incomplete/)
    end

    it "refuses the same kind and id listed twice, but allows the same id across kinds" do
      twice = work_choices_feed["clients"][1]
      refused(work_choices_feed(clients: [ twice, twice.merge("name" => "Again") ]), /client 2 is listed twice/)

      across = work_choices_feed(
        clients: [ twice.merge("id" => 10) ],
        categories: [ work_choices_feed["categories"][0] ],
        tasks: [ { "id" => 10, "category_id" => 10, "name" => "t", "is_active" => true } ]
      )
      stub_tax(response_body: across.to_json)
      expect { client.fetch }.not_to raise_error
    end

    it "refuses non-string or invalid status_effective_at values, while accepting nil or ISO8601 strings" do
      base_client = work_choices_feed["clients"][1]
      refused(work_choices_feed(clients: [ base_client.merge("status_effective_at" => 1) ]), /client 1 is incomplete/)
      refused(work_choices_feed(clients: [ base_client.merge("status_effective_at" => "") ]), /client 1 is incomplete/)
      refused(work_choices_feed(clients: [ base_client.merge("status_effective_at" => "not-a-timestamp") ]), /client 1 is incomplete/)

      valid = work_choices_feed(clients: [ base_client.merge("status_effective_at" => "2026-12-01T03:00:00Z") ])
      stub_tax(response_body: valid.to_json)
      expect(client.fetch["clients"].first["status_effective_at"]).to eq("2026-12-01T03:00:00Z")
    end
  end

  describe "failure wording" do
    it "never talks about hours or a date range, for any failure" do
      TaxWorkHours::Error::MESSAGES.each_key do |code|
        message = TaxWorkHours::Error.new(code, nil, subject: :choices).message
        expect(message).not_to match(/\bhours\b|date range/i), "#{code}: #{message}"
      end
    end

    it "keeps the hours wording for the hours feed" do
      expect(TaxWorkHours::Error.new("bad_response").message).to include("hours")
      expect(TaxWorkHours::Error.new("invalid_request").message).to include("date range")
    end

    it "words each failure the choices feed can have as choices, not hours" do
      stub_tax(status: 503)
      expect { client.fetch }.to raise_error(TaxWorkHours::Error) { |e| expect(e.message).to include("client and task choices").and(satisfy { |m| !m.match?(/\bhours\b/i) }) }
      stub_tax(status: 422)
      expect { client.fetch }.to raise_error(TaxWorkHours::Error) { |e| expect(e.message).not_to match(/date range|\bhours\b/i) }
      stub_tax(response_body: "not json")
      expect { client.fetch }.to raise_error(TaxWorkHours::Error) { |e| expect(e.message).not_to match(/\bhours\b/i) }
    end
  end

  describe "bounds on the request" do
    it "never lets Net::HTTP retry on its own, and sets every timeout" do
      stub_tax
      seen = {}
      %i[max_retries= open_timeout= read_timeout= write_timeout=].each do |setter|
        allow_any_instance_of(Net::HTTP).to receive(setter).and_wrap_original do |original, value|
          seen[setter] = value
          original.call(value)
        end
      end

      client.fetch

      expect(seen[:max_retries=]).to eq(0)
      expect(seen.values_at(:open_timeout=, :read_timeout=, :write_timeout=)).to all(be_positive)
    end

    it "gives up with a plain failure once the total time is spent, not after every retry" do
      ticks = [ 0, 0, 14.8, 14.8 ].each
      clock = -> { ticks.next }
      slow = described_class.new(configuration: configuration, sleeper: ->(_) { }, clock: -> { now }, monotonic: clock)
      stub_tax(status: 502)

      expect { slow.fetch }.to raise_error(TaxWorkHours::Error) { |e| expect(e.code).to eq("network") }
      expect(a_request(:get, "https://tax.example.test/api/v1/payroll/work_choices")).to have_been_made.once
    end

    it "enforces the total deadline while streaming slow chunks and tightens per-read timeout" do
      ticks = [ 0.0, 0.0, 12.5, 15.2 ].each
      clock = -> { ticks.next }
      slow = described_class.new(configuration: configuration, sleeper: ->(_) { }, clock: -> { now }, monotonic: clock)

      read_timeouts = []
      allow_any_instance_of(Net::HTTP).to receive(:read_timeout=).and_wrap_original do |original, value|
        read_timeouts << value
        original.call(value)
      end

      streamed_response = instance_double(Net::HTTPOK, code: "200")
      allow(streamed_response).to receive(:[]).with("Content-Length").and_return(nil)
      allow(streamed_response).to receive(:read_body) do |&block|
        block.call('{"schema_version":"1.0",')
        block.call('"catalog_revision":"rev-slow"}')
      end
      allow_any_instance_of(Net::HTTP).to receive(:request) do |_http, _req, &block|
        block.call(streamed_response)
        streamed_response
      end
      expect(JSON).not_to receive(:parse)

      expect { slow.fetch }.to raise_error(TaxWorkHours::Error) { |e|
        expect(e.code).to eq("network")
        expect(e.message).to include("out of time")
      }
      expect(read_timeouts).to eq([ 8.0, 2.5 ])
    end

    it "refuses an answer larger than the limit, declared or streamed, before parsing it" do
      stub_request(:get, "https://tax.example.test/api/v1/payroll/work_choices")
        .to_return(status: 200, body: "x" * (TaxWorkHours::Client::MAX_RESPONSE_BYTES + 1))
      expect(JSON).not_to receive(:parse)

      expect { client.fetch }.to raise_error(TaxWorkHours::Error) { |e|
        expect(e.code).to eq("bad_response")
        expect(e.message).to include("client and task choices")
      }
    end
  end
end
