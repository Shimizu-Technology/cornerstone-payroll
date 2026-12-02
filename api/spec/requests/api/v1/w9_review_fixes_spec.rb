# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Digital W-9 review regressions", type: :request do
  include W9SpecHelpers

  before { stub_w9_fingerprint_key! }

  %w[line1_name line2_business_name line3a_other_description line5_address line6_city line7_account_numbers].each do |field|
    it "rejects full identifiers in #{field} before creating a preview" do
      [ "899-43-1010", "900-70-3030", "99-1234567", "899431010", "899\t43\t1010", "８９９４３１０１０" ].each do |value|
        entries = synthetic_w9_entries("tin" => "899-43-1010", field => "Synthetic #{value}")
        entries["line3a_tax_classification"] = "other" if field == "line3a_other_description"
        expect { W9PayloadBuilder.new(entries).call! }.to raise_error(W9PayloadBuilder::Invalid) { |error| expect(error.field).to eq(field.to_sym) }
      end
    end
  end

  it "explains the taxpayer ID screening when a Line 7 account number has nine digits" do
    entries = synthetic_w9_entries("line7_account_numbers" => "Account 000000001")
    expect { W9PayloadBuilder.new(entries).call! }.to raise_error(
      W9PayloadBuilder::Invalid, "Account numbers can't look like a taxpayer ID. Leave Line 7 blank or shorten the number."
    ) { |error| expect(error.field).to eq(:line7_account_numbers) }
  end

  it "rejects demo-only SSN ranges outside a demo company" do
    expect(W9TinFingerprint.valid_for_type?("ssn", "900-43-1010")).to be(false)
    expect(W9TinFingerprint.valid_for_type?("ssn", "900-43-1010", demo: true)).to be(true)
  end

  it "opens invites over a fixed path and accepts the invite credential only in a header" do
    get "/api/v1/public/w9_invites", headers: { "X-W9-Invite-Token" => "synthetic-unknown" }
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body).to eq("error" => "Form W-9 invite not found")
    expect(W9Notifications::InviteEmail.invite_url("synthetic-example")).to end_with("/w9#t=synthetic-example")
  end

  it "filters arbitrary keys on W-9 requests, including rejected parameters" do
    params = []
    capture = ->(*, payload) { params << payload[:params] }
    ActiveSupport::Notifications.subscribed(capture, "start_processing.action_controller") do
      post "/api/v1/public/w9_invites/preview", params: { unexpected: "899431010", w9: { line1_name: "99-1234567" } }, as: :json
    end
    expect(params.last).to include("unexpected" => "[FILTERED]", "w9" => "[FILTERED]")
  end
  it "does not emit raw malformed JSON in request logs" do
    output = StringIO.new
    capture = ActiveSupport::Logger.new(output).tap { |logger| logger.level = :debug }
    Rails.logger.broadcast_to(capture)
    begin
      post "/api/v1/public/w9_invites/preview", params: '{"w9":{"line5_address":"899431010",',
        headers: { "Content-Type" => "application/json" }
    ensure
      Rails.logger.stop_broadcasting_to(capture)
    end
    expect(response).to have_http_status(:bad_request)
    expect(output.string).not_to include("899431010")
  end
end
