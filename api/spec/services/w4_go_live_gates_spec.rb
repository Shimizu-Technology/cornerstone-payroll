# frozen_string_literal: true

require "rails_helper"

RSpec.describe W4GoLiveGates do
  include DemoCompanyHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:position) { { described_class::AGENCY_POSITION_REFERENCE_ENV => "synthetic position" } }
  let(:answer) { { described_class::DRT_REFERENCE_ENV => "synthetic answer" } }

  around { |example| travel_to(Time.utc(2026, 12, 3, 5)) { example.run } }

  def agency_check(env, mode: described_class::SELF_SERVICE, target: company)
    described_class.for(target, env: env).checks_for(mode).find { |check| check.key == "drt_answer" }
  end

  it "blocks a real company with neither a DRT answer nor an in-house position" do
    [ {}, { described_class::AGENCY_POSITION_REFERENCE_ENV => " " } ].each do |env|
      expect(described_class.agency_position_basis(env: env)).to be_nil
      expect(agency_check(env)).to have_attributes(status: "failed", code: "w4_drt_answer_missing", name: "Guam DRT answer or in-house position")
    end
  end

  it "accepts an in-house position in both signing modes and says DRT hasn't confirmed it" do
    expect(described_class.agency_position_basis(env: position)).to eq(:in_house)
    expect(described_class.drt_answer_recorded?(env: position)).to be(false)
    [ described_class::SELF_SERVICE, described_class::ASSISTED ].each do |mode|
      expect(agency_check(position, mode: mode)).to have_attributes(status: "passed", detail: /\AIn-house position \(DRT not confirmed\)/)
    end
  end

  it "prefers DRT's own answer" do
    env = position.merge(answer)
    expect(described_class.agency_position_basis(env: env)).to eq(:drt_answer)
    expect(agency_check(env)).to have_attributes(status: "passed", detail: "The API has a reference to the Guam DRT answer.")
  end

  it "names the approved version and its approval" do
    W4CeremonyVersion.create!(company: company, version: "approved-12a", text: W4EmployeeSigning::DRAFT_TEXT,
      status: "approved", approved_at: 1.day.ago, approval_reference: "SYNTHETIC-APPROVAL")
    check = described_class.for(company, env: position).checks_for(described_class::SELF_SERVICE).find { |row| row.key == "counsel_text" }
    expect(check).to have_attributes(status: "passed", detail: "Approved version approved-12a is available. Approval: SYNTHETIC-APPROVAL.")
  end
end
