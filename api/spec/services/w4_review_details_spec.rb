# frozen_string_literal: true

require "rails_helper"

RSpec.describe W4ReviewDetails do
  include W4ReviewSpecHelpers

  let(:company) { create(:company) }
  let(:employee) { create(:employee, :hourly, company: company, hire_date: Date.new(2026, 1, 1)) }
  let(:manager) { create(:user, :with_client_assignment, company: company, organization: company.organization, role: :client) }
  let(:admin) { create(:user, company: company, organization: company.organization, role: :org_admin) }

  before do
    allow($stdout).to receive(:puts)
    load Rails.root.join("db/seeds/tax_configs.rb")
    enable_w4_review!(company, admin)
    create(:company_pay_schedule, company: company, confirmed_by: admin, effective_on: Date.new(2025, 1, 1),
      period_rule: "manual", pay_date_rule: "manual", pay_date_offset_days: nil)
  end

  def submit(**fields)
    W4ReviewSubmission.call!(employee: employee, actor: manager, attributes: paper_w4(**fields))
  end

  def option_for(request, payday)
    described_class.new(request, actor: admin).detail.dig(:timing, :targets).find { |option| option[:pay_date] == payday&.iso8601 }
  end

  it "prefers a selected saved payroll's gross and period-end compensation" do
    period = create(:pay_period, :calculated, company: company, start_date: Date.new(2026, 2, 1),
      end_date: Date.new(2026, 2, 14), pay_date: Date.new(2026, 2, 20))
    create(:payroll_item, company: company, employee: employee, pay_period: period, hours_worked: 20, gross_pay: 1325.50)
    compensation_dates = []
    allow(employee).to receive(:payroll_compensation_on).and_wrap_original do |method, date|
      compensation_dates << date
      method.call(date)
    end
    request = submit(filing_status: "married_separate")
    request.employee = employee
    option = option_for(request, period.pay_date)

    expect(option.fetch(:withholding_preview)).to include(gross: 1325.50)
    expect(option.fetch(:changes)).to include(a_hash_including(after: "Married filing separately"))
    expect(compensation_dates).to include(period.end_date)
  end

  it "estimates draft hourly wages from saved multi-rate regular, overtime, PTO, and holiday inputs" do
    period = create(:pay_period, company: company, start_date: Date.new(2026, 2, 1),
      end_date: Date.new(2026, 2, 14), pay_date: Date.new(2026, 2, 20))
    create(:payroll_item, company: company, employee: employee, pay_period: period, gross_pay: 0,
      wage_rate_hours: [ { label: "Primary", rate: 15, regular_hours: 30, pto_hours: 5 },
                         { label: "Secondary", rate: 25, overtime_hours: 8, holiday_hours: 8 } ])
    request = submit(filing_status: "single", withholding_exempt: true, exempt_tax_year: 2026)
    option = option_for(request, period.pay_date)

    expect(option.fetch(:withholding_preview)).to include(gross: 1025.0, after: 0.0)
    expect(option.fetch(:changes)).to include(a_hash_including(after: "Blank (exempt; Single placeholder)"))
  end

  it "uses no parallel or training-baseline item for a next-created payroll preview" do
    period = create(:pay_period, company: company, start_date: Date.new(2026, 1, 9),
      end_date: Date.new(2026, 1, 22), pay_date: Date.new(2026, 1, 30))
    create(:payroll_item, company: company, employee: employee, pay_period: period, hours_worked: 40, gross_pay: 850)
    period.update_columns(status: "calculated")
    request = submit
    target = W4Timing::Target.new(pay_date: nil, runs: [], effective_on: Date.new(2026, 2, 1))
    timing = request.w4_timing
    allow(request).to receive(:w4_timing).and_return(timing)
    allow(timing).to receive(:targets).and_return([ target ])

    source = create(:pay_period, company: company)
    [ { parallel_run: true }, { test_workspace_role: "baseline", test_workspace_source_pay_period_id: source.id } ].each do |change|
      PayPeriod.transaction(requires_new: true) do
        period.update_columns(change)
        expect(option_for(request, nil).fetch(:withholding_preview)).to have_key(:unavailable)
        raise ActiveRecord::Rollback
      end
      period.reload
    end

    expect(option_for(request, nil).fetch(:withholding_preview)).to include(gross: 850.0)
  end
end
