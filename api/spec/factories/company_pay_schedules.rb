# frozen_string_literal: true

FactoryBot.define do
  factory :company_pay_schedule do
    company
    effective_on { Date.new(2024, 1, 1) }
    frequency { "semimonthly" }
    period_rule { "semimonthly" }
    pay_date_rule { "days_after_period_end" }
    pay_date_offset_days { 5 }
    source { "operator_confirmed" }
    confirmation_status { "confirmed" }
    confirmed_by { association :user, company: company }
    confirmed_at { Time.current }
    notes { "Synthetic confirmation" }
  end
end
