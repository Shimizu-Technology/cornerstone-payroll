# frozen_string_literal: true

require "rails_helper"

RSpec.describe CsvFormulaGuard do
  [
    "=1+1", "+1", "@cmd", "-=cmd", " =SUM(A1)", "   +1", "\u00A0=1+1", "\u200B=1+1", "\uFEFF=1+1", "\u2060=1+1",
    "\u0007=1+1", "\u0000x", "\tTabbed", "\rReturn", "\n=1+1", "−1+1", "＝1", "＋1", "－1", "＠1", "\u3000=1"
  ].each do |value|
    it "neutralizes #{value.inspect}" do
      expect(described_class.neutralize(value)).to eq("'#{value}")
    end
  end

  [ "-2.35", "-15", "0", "12.5", "Union dues", "Carpenter", "a=b", "O'Brien" ].each do |value|
    it "keeps #{value.inspect} unchanged" do
      expect(described_class.neutralize(value)).to eq(value)
    end
  end
end
