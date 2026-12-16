# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("lib/pay_item_workflow_qa_fixture")

# The pay-item browser lane's fixture builds both companies in one
# transaction, so every commit's company lock is held to the end. Its commits
# must take the check write lock in ascending company id.
RSpec.describe PayItemWorkflowQaFixture do
  around do |example|
    original_mode = ENV["E2E_TEST_MODE"]
    ENV["E2E_TEST_MODE"] = "true"
    example.run
  ensure
    ENV["E2E_TEST_MODE"] = original_mode
  end

  it "seeds both companies' committed history in one transaction" do
    output = Rails.root.join("tmp/pay-item-workflow-qa-fixture-spec.json")

    fixture = described_class.seed!(output_path: output)

    expect(fixture).to be_present
    committed = PayPeriod.where(status: "committed").order(:company_id).pluck(:company_id)
    expect(committed.uniq).to eq(Company.order(:id).pluck(:id))
  ensure
    FileUtils.rm_f(output) if output
  end
end
