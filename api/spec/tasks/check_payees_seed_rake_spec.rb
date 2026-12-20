# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe "check_payees:seed" do
  let(:task) { Rake::Task["check_payees:seed"] }
  let(:company) { create(:company) }

  before do
    Rails.application.load_tasks unless Rake::Task.task_defined?("check_payees:seed")
    task.reenable
  end

  around do |example|
    saved = %w[COMPANY_ID APPLY].index_with { |key| ENV[key] }
    example.run
  ensure
    saved.each { |key, value| ENV[key] = value }
  end

  def payment(payable_to, check_type: "vendor")
    create(:non_employee_check, company: company, payable_to: payable_to, check_type: check_type, payment_period_type: "none")
  end

  it "prints the candidates the run read under its lock, without reading them again after the commit" do
    long_name = "A#{'b' * 255}"
    3.times { payment("Island Supply") }
    2.times { payment(long_name) }
    ENV["COMPANY_ID"] = company.id.to_s
    ENV["APPLY"] = "true"
    expect_any_instance_of(CheckPayees::Seeder).to receive(:candidates).once.and_call_original

    expect { task.invoke }.to output(
      a_string_including(
        "Island Supply: 3 payments, default type vendor\n",
        "#{long_name}: 2 payments, default type vendor (can't be saved: Name is too long (maximum is 255 characters))\n",
        '"created":["Island Supply"]', '"applied":true'
      ).and(satisfy { |out| !out.include?('"candidates"') })
    ).to_stdout
    expect(CheckPayee.where(company: company).pluck(:name)).to eq([ "Island Supply" ])
  end

  it "says nothing was saved only when the run itself failed" do
    2.times { payment("Island Supply") }
    ENV["COMPANY_ID"] = company.id.to_s
    ENV["APPLY"] = "true"
    allow(CheckWriteLock).to receive(:lock!).and_raise(CheckWriteLock::Error, "moved")

    expect { task.invoke }.to raise_error(SystemExit)
      .and output(/Seeding saved payees failed \(CheckWriteLock::Error\)\. No changes were saved\./).to_stderr
    expect(CheckPayee.where(company: company)).to be_empty
  end
end
