# frozen_string_literal: true

require "rails_helper"

# W-F section 4: the print queue and the checks list send the hold's code
# next to the hold sentence, so the print dialog can choose its words by code.
# The field is additive: with the setting off, every sentence stays today's.
RSpec.describe "Payroll time hold codes on the check lists", type: :request do
  include PayrollSourceFreshnessFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { native_company!(organization: organization) }
  let(:admin) { create(:user, company: company, organization: organization, role: "admin", name: "Avery Admin") }
  let(:employee) { native_employee!(company) }
  let(:activation) { native_activation!(company, admin) }

  around do |example|
    previous = ENV.fetch(PayrollSourceFreshness::HOLD_RULE_ENV, nil)
    example.run
  ensure
    previous.nil? ? ENV.delete(PayrollSourceFreshness::HOLD_RULE_ENV) : ENV[PayrollSourceFreshness::HOLD_RULE_ENV] = previous
  end

  before do
    ensure_verified_test_tax_years(2026)
    travel_to Time.find_zone!("Pacific/Guam").local(2026, 11, 18, 9)
    allow_any_instance_of(ApplicationController).to receive(:current_user) { admin }
    allow_any_instance_of(ApplicationController).to receive(:current_company_id).and_return(company.id)
  end

  def with_rule(mode)
    ENV[PayrollSourceFreshness::HOLD_RULE_ENV] = mode
    yield
  end

  let(:depositor) { native_employee!(company, first_name: "Dee", last_name: "Deposit") }

  # One paper check and one direct deposit, so both lists have a row.
  def committed_run!
    depositor
    calculated_native_period!(company: company, employee: employee, actor: admin).tap do |run|
      TenantScope.with_company(company.id) do
        run.payroll_items.create!(company: company, employee: depositor, employment_type: "hourly", pay_rate: 20,
          hours_worked: 30, payment_delivery_method: "direct_deposit").calculate!
        lifecycle(run, admin).approve!
        lifecycle(run.reload, admin).commit!
      end
    end.reload
  end

  def shift!(date)
    native_shift!(company: company, subject: clock_subject!(company, employee), activation: activation, work_date: date)
  end

  # [sentence, code] from the print queue and from the checks list (checks and deposits alike).
  def lists(period)
    get "/api/v1/admin/pay_periods/#{period.id}/check_print_queue"
    expect(response).to have_http_status(:ok), response.body
    queued = response.parsed_body.fetch("items").select { |row| row["source_type"] == "payroll_item" }
    get "/api/v1/admin/pay_periods/#{period.id}/checks"
    expect(response).to have_http_status(:ok), response.body
    checks = response.parsed_body.fetch("checks")
    deposits = response.parsed_body.fetch("direct_deposit_items")
    expect(queued).not_to be_empty
    expect(checks).not_to be_empty
    expect(deposits).not_to be_empty
    listed = checks + deposits
    {
      queue: queued.map { |row| [ row["disabled_reason"], row["hold_code"] ] }.uniq,
      checks: listed.map { |row| [ row["source_payment_blocker"], row["source_payment_hold_code"] ] }.uniq
    }
  end

  def expect_lists(period, sentence, code)
    expect(lists(period)).to eq(queue: [ [ sentence, code ] ], checks: [ [ sentence, code ] ])
  end

  it "sends no code and no sentence when nothing holds the run" do
    period = committed_run!
    %w[off on].each { |mode| with_rule(mode) { expect_lists(period, nil, nil) } }
  end

  it "puts the run's hold on a tax check when the run has no employee paper checks" do
    period = committed_run!
    check = TenantScope.with_company(company.id) do
      period.payroll_items.update_all(check_number: nil, payment_delivery_method: "direct_deposit")
      create(:non_employee_check, :with_check_number, company: company, pay_period: period)
    end

    with_rule("on") do
      get "/api/v1/admin/pay_periods/#{period.id}/check_print_queue"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("items").sole).to include("source_id" => check.id, "eligible" => true)

      shift!(Date.new(2026, 11, 10))
      get "/api/v1/admin/pay_periods/#{period.id}/check_print_queue"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("items").sole).to include(
        "source_id" => check.id, "eligible" => false, "hold_code" => "payroll_source_unconfirmed",
        "disabled_reason" => PayrollSourceFreshness::UNCONFIRMED_RELEASE_MESSAGE)
    end
  end

  it "keeps today's unsealed sentence with the setting off and adds its code; the new rule sends unconfirmed" do
    period = committed_run!
    shift!(Date.new(2026, 11, 10))

    %w[off shadow].each do |mode|
      with_rule(mode) do
        expect(PayrollSourceFreshness.release_blocker(period)).to eq(PayrollSourceFreshness::UNSEALED_RELEASE_MESSAGE)
        expect_lists(period, PayrollSourceFreshness::UNSEALED_RELEASE_MESSAGE, "payroll_source_unsealed")
      end
    end
    with_rule("on") do
      expect_lists(period, PayrollSourceFreshness::UNCONFIRMED_RELEASE_MESSAGE, "payroll_source_unconfirmed")
    end
  end

  it "sends payroll_source_changed for a sealed run whose time changed, the same sentence in every mode" do
    shift!(Date.new(2026, 11, 5))
    period = committed_run!
    shift!(Date.new(2026, 11, 10))

    %w[off on].each do |mode|
      with_rule(mode) { expect_lists(period, PayrollSourceFreshness::STALE_RELEASE_MESSAGE, "payroll_source_changed") }
    end
  end

  it "sends payroll_source_missing_seal under the new rule for a run paid from native time with no seal" do
    period = committed_run!
    TenantScope.with_company(company.id) do
      period.payroll_items.update_all(timekeeping_source: Timekeeping::NativePayApply::TIMEKEEPING_SOURCE)
    end
    clock_subject!(company, employee)

    with_rule("off") { expect_lists(period, PayrollSourceFreshness::UNSEALED_RELEASE_MESSAGE, "payroll_source_unsealed") }
    with_rule("on") { expect_lists(period, PayrollSourceFreshness::MISSING_SEAL_RELEASE_MESSAGE, "payroll_source_missing_seal") }
  end

  it "reads the connected blocker once per paycheck for the checks list, sentence and code from one decision" do
    period = committed_run!
    shift!(Date.new(2026, 11, 10))
    TenantScope.with_company(company.id) { period.update_columns(correction_status: "correction") }
    item_ids = TenantScope.with_company(company.id) { period.payroll_items.pluck(:id) }
    calls = Hash.new(0)
    allow(TimeTracking::FinancialCorrectionService).to receive(:payment_blocker).and_wrap_original do |original, item|
      calls[item.id] += 1
      original.call(item)
    end

    with_rule("on") do
      get "/api/v1/admin/pay_periods/#{period.id}/checks"
      expect(response).to have_http_status(:ok), response.body
    end
    expect(calls.keys).to match_array(item_ids)
    expect(calls.values).to all(eq(1))
  end

  it "sends no code when a connected time-tracking blocker is the sentence" do
    period = committed_run!
    shift!(Date.new(2026, 11, 10))
    allow(TimeTracking::FinancialCorrectionService).to receive(:payment_blocker).and_return("A connected time correction is pending.")

    with_rule("on") { expect_lists(period, "A connected time correction is pending.", nil) }
  end
end
