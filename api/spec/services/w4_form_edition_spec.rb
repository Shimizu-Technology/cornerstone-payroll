# frozen_string_literal: true

require "rails_helper"

RSpec.describe W4FormEdition do
  it "records the 2026 final form with its Feb 16, 2027 exempt renewal deadline" do
    edition = described_class.fetch(2026)

    expect(edition).to have_attributes(exempt_renewal_deadline: Date.new(2027, 2, 16), step3_child_amount: 2_200, page_count: 5)
    expect(edition.exemption_expired_on?(Date.new(2027, 2, 16))).to be(false)
    expect(edition.exemption_expired_on?(Date.new(2027, 2, 17))).to be(true)
  end

  it "lists only final editions and offers next year's only once it's recorded" do
    expect(described_class.for(2027)).to be_nil
    expect { described_class.fetch(2027) }.to raise_error(KeyError)
    expect(described_class.offered_on(Date.new(2026, 12, 2)).map(&:year)).to eq([ 2026 ])
    expect(described_class.offered_on(Date.new(2027, 1, 4))).to be_empty
  end
end
