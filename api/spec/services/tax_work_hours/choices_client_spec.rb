# frozen_string_literal: true

require "rails_helper"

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
end
