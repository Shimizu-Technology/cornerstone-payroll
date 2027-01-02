# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayScheduleDraft do
  let(:company) { create(:company) }
  let(:admin) { create(:user, role: :admin, company: company, organization: company.organization) }
  let!(:saved) do
    company.company_pay_schedules.create!(frequency: "biweekly", period_rule: "biweekly", period_start_weekday: 0,
      period_anchor_date: Date.new(2026, 11, 1), pay_date_rule: "days_after_period_end", pay_date_offset_days: 5,
      time_tracking_cutoff_rule: "after_previous_regular_payday", time_tracking_cutoff_days: 3, payroll_cutoff_at_minutes: 600,
      client_files_due_days_before_payday: 5, client_approval_due_days_before_payday: 3, notes: "Confirmed by the owner",
      timezone: "Pacific/Guam", effective_on: Date.new(2026, 11, 1))
  end

  def draft(attributes)
    described_class.build(company: company, actor: admin, effective_on: Date.new(2026, 12, 13), attributes: attributes)
  end

  # What a save sets by itself, or the form always sends. A new column fails
  # here until someone decides where its preview value comes from.
  it "keeps every saved value the form didn't send" do
    made = draft(frequency: "weekly", period_rule: "weekly", period_start_weekday: "0", pay_date_rule: "days_after_period_end", pay_date_offset_days: "4")
    changed = %w[id created_at updated_at effective_on frequency period_rule period_anchor_date pay_date_offset_days]

    expect(made.attributes.except(*changed)).to eq(saved.attributes.except(*changed))
    expect(made).to have_attributes(effective_on: Date.new(2026, 12, 13), ends_on: nil, period_rule: "weekly",
      period_anchor_date: nil, pay_date_offset_days: 4)
  end

  it "is never saved, or added to the company" do
    expect { expect(draft(pay_date_offset_days: 4)).to be_new_record }.not_to change(CompanyPaySchedule, :count)
    expect(company.company_pay_schedules.to_a).to eq([ saved ])
  end
end
