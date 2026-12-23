# frozen_string_literal: true

require "rails_helper"

RSpec.describe TaxIntakeOfficeToken do
  include ActiveSupport::Testing::TimeHelpers

  it "issues a year-long code bound to the organization, and verifies only an untouched one" do
    freeze_time do
      token, expires_at = described_class.issue(organization_id: 7)

      expect(expires_at).to eq(Time.current + 365.days)
      expect(described_class.verify(token)).to eq(described_class::Claims.new(organization_id: 7))
      expect(described_class.verify(" #{token} ")).to eq(described_class::Claims.new(organization_id: 7))
      expect(described_class.verify("#{token}x")).to be_nil
      expect(described_class.verify(token.reverse)).to be_nil
      expect(described_class.verify("")).to be_nil
      expect(described_class.verify(nil)).to be_nil
      expect(described_class.verify("a" * 1_025)).to be_nil
    end
  end

  it "makes a different code each time, never reusable as an upload token" do
    first, = described_class.issue(organization_id: 7)
    second, = described_class.issue(organization_id: 7)

    expect(first).not_to eq(second)
    expect(TaxIntakeUploadToken.verify(first)).to be_nil
    upload_token, = TaxIntakeUploadToken.issue(organization_id: 7, submission_id: SecureRandom.uuid, expires_at: 1.day.from_now)
    expect(described_class.verify(upload_token)).to be_nil
  end

  it "stops verifying after a year" do
    token, = described_class.issue(organization_id: 7)

    travel(364.days) { expect(described_class.verify(token)).to be_present }
    travel(366.days) { expect(described_class.verify(token)).to be_nil }
  end

  it "withdraws every code when the generation changes" do
    token, = described_class.issue(organization_id: 7, env: {})

    expect(described_class.verify(token, env: { described_class::GENERATION_ENV => "1" })).to be_present
    expect(described_class.verify(token, env: { described_class::GENERATION_ENV => "2" })).to be_nil
    renewed, = described_class.issue(organization_id: 7, env: { described_class::GENERATION_ENV => "2" })
    expect(described_class.verify(renewed, env: { described_class::GENERATION_ENV => "2" })).to be_present
  end
end
