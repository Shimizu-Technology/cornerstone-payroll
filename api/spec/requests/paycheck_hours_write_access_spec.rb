# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Access to paycheck hours writes", type: :request do
  let(:company) { create(:company) }
  let(:employee) { create(:employee, company: company) }
  let(:period) { create(:pay_period, company: company) }
  let(:draft_item) { create(:payroll_item, pay_period: period, employee: employee, company: company) }
  let(:paid_period) { create(:pay_period, :committed, company: company,
    start_date: Date.new(2023, 12, 4), end_date: Date.new(2023, 12, 17), pay_date: Date.new(2023, 12, 22)) }
  let(:paid_item) { create(:payroll_item, pay_period: paid_period, employee: employee, company: company) }
  let(:timecard) { Timecard.create!(company: company, employee_name: employee.full_name,
    period_start: period.start_date, period_end: period.end_date, ocr_status: "reviewed") }

  def requests
    base = "/api/v1/admin"
    draft = "#{base}/pay_periods/#{period.id}"
    paid = "#{base}/pay_periods/#{paid_period.id}"
    hours = { hours_worked: 170 }
    [
      [ :post, "#{draft}/payroll_items", { employee_id: employee.id, payroll_item: hours } ],
      [ :patch, "#{draft}/payroll_items/#{draft_item.id}", { payroll_item: hours } ],
      [ :post, "#{paid}/corrective_paychecks", { employee_id: employee.id, corrected_inputs: hours } ],
      [ :post, "#{base}/payroll_items/#{paid_item.id}/replace_check", { corrected_inputs: hours } ],
      [ :post, "#{draft}/apply_timecard_import", { mappings: [ { employee_id: employee.id, regular_hours: 170 } ] } ],
      [ :post, "#{base}/timecards/#{timecard.id}/apply_to_payroll", { pay_period_id: period.id, employee_id: employee.id } ],
      [ :post, "#{draft}/apply_import", { reviewed_changes: [ { change_index: 0, hours: 170 } ] } ]
    ]
  end

  {
    "another firm's staff" => -> { create(:user, role: "org_admin") },
    "a client viewer" => -> { create(:user, :with_client_assignment, company: company, role: "client", client_access_level: "viewer") },
    "an employee" => -> { create(:user, company: company, role: "employee") }
  }.each do |audience, make_user|
    it "does not disclose a high-hours question or write hours for #{audience}" do
      actor = instance_exec(&make_user)
      allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
      allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(actor)
      writes = requests
      before = PayrollItem.order(:id).map(&:attributes)
      writes.each do |verb, url, params|
        public_send(verb, url, params: params.merge(high_hours_confirmations: { employee.id.to_s => { regular: 170 } }),
          headers: { "X-Company-Id" => company.id.to_s }, as: :json)
        expect(response.status).to be_in([ 403, 404 ]), "#{url} returned #{response.status}: #{response.body}"
        expect(response.parsed_body).not_to have_key("high_hours_question")
      end
      expect(PayrollItem.order(:id).map(&:attributes)).to eq(before)
    end
  end
end
