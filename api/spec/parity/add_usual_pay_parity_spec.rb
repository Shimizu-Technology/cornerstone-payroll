# frozen_string_literal: true

require_relative "parity_helper"

# "Add their usual pay" returns the pay run it just calculated. Every paycheck
# figure in that response must match the pay run's #show response and the
# saved paycheck, for the person added and for those already in the run.
RSpec.describe "Add their usual pay figures parity (PayPeriodsController#add_usual_pay)", type: :request do
  include Parity::ParityContext

  let(:fixture_scenarios) { %i[hourly_overtime salaried_401k] }

  it "returns the same paycheck figures as the pay run and the saved paychecks" do
    hourly = fixture.employees.fetch(:hourly_overtime)
    salaried = fixture.employees.fetch(:salaried_401k)
    run = FactoryBot.create(:pay_period, company: fixture.company, start_date: Date.new(2026, 2, 16), end_date: Date.new(2026, 3, 1),
      pay_date: Date.new(2026, 3, 6))
    # Calculated without Nora, as when she isn't in the client's files.
    status, body = staff_api.post("/api/v1/admin/pay_periods/#{run.id}/run_payroll",
      employee_ids: [ hourly.id ], hours: { hourly.id.to_s => { regular: 80, overtime: 0 } })
    expect(status).to eq(200), body.to_s
    row = staff_api.pay_period_detail(run.id).dig("expected_entries", "missing_regulars").find { |entry| entry["employee_id"] == salaried.id }
    expect(row).to include("usual_pay" => true, "salaried" => true)

    response = staff_api.add_usual_pay(pay_period_id: run.id, employee_ids: [ salaried.id ])
    expect(response.dig("results", "errors")).to eq([])
    shown = staff_api.pay_period_detail(run.id)

    [ [ :salaried_401k, salaried ], [ :hourly_overtime, hourly ] ].each do |key, employee|
      from_response = staff_api.pay_run_item_figures(response.fetch("pay_period"), employee_id: employee.id)
      from_show = staff_api.pay_run_item_figures(shown, employee_id: employee.id)
      saved = PayrollItem.find_by!(pay_period: run, employee: employee)
      %i[gross_pay net_pay total_deductions].each do |figure|
        assert_parity!(fixture: key, figure: [ figure ],
          values_by_view: { add_usual_pay: from_response[figure], pay_run_show: from_show[figure], saved_paycheck: saved.public_send(figure).to_d })
      end
      { income_tax: :withholding_tax, social_security: :social_security_tax, medicare_total: :medicare_tax }.each do |figure, column|
        assert_parity!(fixture: key, figure: [ :taxes, figure ],
          values_by_view: { add_usual_pay: from_response.dig(:taxes, figure), pay_run_show: from_show.dig(:taxes, figure),
            saved_paycheck: saved.public_send(column).to_d })
      end
      next unless key == :salaried_401k

      assert_parity!(fixture: key, figure: [ :deductions, :retirement_401k, :amount ],
        values_by_view: { add_usual_pay: from_response.dig(:deductions, :retirement_401k, :amount),
          pay_run_show: from_show.dig(:deductions, :retirement_401k, :amount) })
    end
    # $78,000 a year, biweekly: $3,000.00, with 4% to the 401(k).
    nora = staff_api.pay_run_item_figures(response.fetch("pay_period"), employee_id: salaried.id)
    expect(nora[:gross_pay]).to eq(BigDecimal("3000.00"))
    expect(nora.dig(:deductions, :retirement_401k, :amount)).to eq(BigDecimal("120.00"))
  end
end
