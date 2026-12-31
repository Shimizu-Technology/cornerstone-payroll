# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("lib/pay_item_workflow_qa_fixture")

# The pay-item browser lane's fixture builds both companies in one
# transaction, so every commit's company lock is held to the end. Its commits
# must take the check write lock in ascending company id.
RSpec.describe PayItemWorkflowQaFixture do
  include ActiveSupport::Testing::TimeHelpers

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
    # The restaurant clients start with one draft payroll and no history.
    restaurants = %i[client_hours client_raises].map { |name| fixture.fetch(name) }
    expect(committed.uniq).to eq(Company.where.not(id: restaurants.pluck(:company_id)).order(:id).pluck(:id))
    expect(committed.uniq.size).to eq(2)

    # client-hours-release.spec.ts and client-raises-release.spec.ts open these on any later date.
    travel_to(Time.zone.local(2028, 3, 1, 9)) do
      restaurants.each do |restaurant|
        catalog = PayrollSubmissions::Catalog.new(company: Company.find(restaurant[:company_id]))
        entry = catalog.resolve(restaurant[:period_ref])
        expect(entry).to be_present
        expect(catalog.live_pay_period(entry)&.id).to eq(restaurant[:pay_period_id])
        expect(catalog.open_for_files?(entry)).to be(true)
      end
    end
  ensure
    FileUtils.rm_f(output) if output
  end
end
