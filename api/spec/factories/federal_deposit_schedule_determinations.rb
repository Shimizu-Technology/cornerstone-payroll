# frozen_string_literal: true

FactoryBot.define do
  factory :federal_deposit_schedule_determination do
    company
    tax_year { 2026 }
    basis { "filed_941" }
    prior_year_no_trigger { true }
    prior_year_trigger_source { "Synthetic prior-year deposit register" }

    transient do
      filed_total { "50000.00" }
    end

    lookback_quarters do
      quarter_keys = if basis == "form_944"
        {
          2026 => %w[2024_q1 2024_q2 2024_q3 2024_q4],
          2027 => %w[2025_q1 2025_q2 2025_q3 2025_q4]
        }
      else
        {
          2026 => %w[2024_q3 2024_q4 2025_q1 2025_q2],
          2027 => %w[2025_q3 2025_q4 2026_q1 2026_q2]
        }
      end
      quarter_keys.fetch(tax_year).each_with_index.to_h do |key, index|
        [ key, { "line12" => index.zero? ? filed_total : "0.00", "source" => "Synthetic filed return #{key}" } ]
      end
    end

    trait :reviewed do
      reviewed_by { association(:user, company: company) }
      reviewed_at { Time.current }
    end
  end
end
