# frozen_string_literal: true

require "rails_helper"
require_relative "parity_helper"

RSpec.describe Parity::Extractors::PayStubPdfExtractor do
  def earnings(*lines)
    described_class.new.send(:parse_earnings, lines)
  end

  it "reads a line's name in full when the statement has no Hours column" do
    parsed = earnings("Description Rate Current YTD", "Project 20.00 $50.00 $100.00 $200.00", "GROSS PAY $100.00 $200.00")
    expect(parsed[:rows]).to contain_exactly(include(label: "Project 20.00", hours: nil, rate: "$50.00", amount: 100.to_d, ytd: 200.to_d))
    expect(parsed[:hours][:regular]).to eq(0)
  end

  it "reads the hours when the statement has the column" do
    parsed = earnings("Description Hours Rate Current YTD", "Project 20.00 2.00 $50.00 $100.00 $200.00", "Bonus — — $10.00 $10.00")
    expect(parsed[:rows]).to contain_exactly(include(label: "Project 20.00", hours: 2.to_d), include(label: "Bonus", hours: nil, rate: nil))
    expect(parsed[:hours][:regular]).to eq(2)
  end
end
