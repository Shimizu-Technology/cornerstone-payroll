# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Remittance estimate invariance", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  def legacy_bytes(company, period)
    filing = PayrollFilingSourceSnapshot.new(company: company, tax_year: 2024, quarter: 4).call
    {
      payroll_data: [ period.reload.attributes, period.payroll_items.order(:id).map(&:attributes) ],
      check_print_queue: CheckPrintQueueService.new(pay_period: period).call,
      final_record: PayrollFinalRecordService.new(pay_period: period).call,
      liability_center: PayrollLiabilityCenterService.new(company: company).call,
      filing_source: [ filing.snapshot, filing.fingerprint ],
      form_500: [ Form500Generator.default_fields(company: company, pay_period: period), period.reload_form500_filing&.attributes ],
      form_941: Form941GuAggregator.new(company, 2024, 4, include_historical: false).generate,
      form_w1: QuarterlyCompliancePacketBuilder.new(company, 2024, 4).generate.fetch(:w1),
      form_w2gu: W2GuAggregator.new(company, 2024, include_historical: false).generate,
      form_1099: Form1099NecAggregator.new(company, 2024).generate
    }.transform_values(&:to_json)
  end

  it "leaves Q4 financial outputs byte-identical after viewing the queue and saving a reviewed date" do
    travel_to(Time.utc(2024, 12, 28, 2)) do
      company = create(:company)
      actor = create(:user, company: company, role: "org_admin")
      allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(actor)
      schedule = create(:company_pay_schedule, company: company, confirmed_by: actor)
      employee = create(:employee, company: company)
      period = create(:pay_period, :committed, company: company, committed_by_id: actor.id,
        start_date: "2024-12-01", end_date: "2024-12-15", pay_date: "2024-12-20")
      create(:payroll_item, company: company, pay_period: period, employee: employee, gross_pay: 1_000, check_number: "1234",
        net_pay: 790, total_deductions: 210, withholding_tax: 100, retirement_payment: 50, social_security_tax: 62)
      create(:information_return_threshold, tax_year: 2024)
      create(:non_employee_check, company: company, check_type: "contractor", payable_to: "Example Vendor",
        payment_date: "2024-10-20", amount: 900, printed_at: Time.current)
      PayrollLiabilityPostingService.post!(pay_period: period, actor: actor)
      Form500Filing.create!(company: company, pay_period: period, fields: Form500Generator.default_fields(company: company, pay_period: period))

      key = "payroll.remittance_estimates"
      authority = PayrollLiabilityPostingService::RETIREMENT_ADMINISTRATOR
      baseline = legacy_bytes(company, period)
      activation = ModuleSwitch.turn_on!(company, key, actor: actor, expected_id: nil, checks: {
        "pay_schedule" => schedule.id, "counting_rule" => "Synthetic calendar-day approval",
        "earlier_terms" => { authority => "no_earlier_term" }
      })
      expect(ModuleSwitch.on?(company, key)).to be(true)
      center = PayrollLiabilityCenterService.new(company: company).call
      rows = RemittanceEstimateProjection.new(company: company, center: center,
        recipient_reviews: RemittanceEstimateReadiness.recipient_reviews(activation)).call.fetch(:rows)
      expect(rows.find { |row| row[:authority] == authority }).to include(estimated_latest_on: Date.new(2024, 12, 25))
      expect(legacy_bytes(company, period)).to eq(baseline)

      ModuleSwitch.turn_on!(company, RemittanceQueueQuery::SWITCH_KEY, actor: actor, expected_id: nil)
      get "/api/v1/admin/remittance_queue"
      expect(response).to have_http_status(:ok), response.body
      expect(legacy_bytes(company, period)).to eq(baseline)

      post "/api/v1/admin/payroll_liability_center/due_date", as: :json, headers: { "X-Company-Id" => company.id.to_s },
        params: { payroll_liability_obligation: { pay_period_id: period.id, authority: authority,
          due_date: "2024-12-29", reason: "Synthetic review" } }
      expect(response).to have_http_status(:ok), response.body
      expect(AuditLog.where(company: company, action: "payroll_liability_obligation_due_dates#updated").sole.metadata)
        .to include("reason" => "Synthetic review")
      with_reviewed_date = legacy_bytes(company, period)
      expect(with_reviewed_date.except(:final_record, :liability_center)).to eq(
        baseline.except(:final_record, :liability_center)
      )

      ModuleSwitch.turn_off!(company, key, actor: actor, expected_id: activation.id, reason: "Pause rehearsal")
      expect(ModuleSwitch.on?(company, key)).to be(false)
      expect(legacy_bytes(company, period)).to eq(with_reviewed_date)
    end
  end
end
