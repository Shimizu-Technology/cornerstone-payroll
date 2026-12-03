# frozen_string_literal: true

require "rails_helper"

RSpec.describe YearEnd::Box12Classifications::Recorder do
  it "rejects a blank source digest before saving a review" do
    company = create(:company)
    reviewer = create(:user, company: company, organization: company.organization, role: :admin)
    recorder = described_class.new(company: company, actor: reviewer, tax_year: 2026)

    expect do
      recorder.upsert!(params: { source_scope: "payroll_item" }, expected_source_digest: "  ")
    end.to raise_error(ArgumentError, "expected_source_digest is required. Reload the Box 12 review before saving.")
    expect(YearEndBox12Classification.all).to be_empty
  end
end
