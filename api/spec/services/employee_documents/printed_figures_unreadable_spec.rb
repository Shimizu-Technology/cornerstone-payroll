# frozen_string_literal: true

require "rails_helper"

RSpec.describe EmployeeDocuments::PrintedFigures do
  # Posting a stub skips the comparison when an earlier PDF can't be read
  # (PostPayStub#predecessor_figures), so every kind must become Unreadable.
  CraftedPdf.all.each do |name, bytes|
    it "calls a broken PDF unreadable (#{name.to_s.tr('_', ' ')})" do
      expect { described_class.digest(bytes) }.to raise_error(described_class::Unreadable)
    end
  end

  it "calls a file that isn't a PDF unreadable" do
    expect { described_class.digest("not a pdf") }.to raise_error(described_class::Unreadable)
  end
end
