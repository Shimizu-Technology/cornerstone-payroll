# frozen_string_literal: true

FactoryBot.define do
  factory :federal_deposit_schedule_determination do
    company
    tax_year { 2026 }
    basis { "filed_941" }

    transient do
      filed_total { "50000.00" }
    end

    lookback_quarters do
      FederalDepositScheduleDetermination.lookback_keys(tax_year, basis: basis).each_with_index.to_h do |key, index|
        [ key, { "line12" => index.zero? ? filed_total : "0.00", "source" => "Synthetic filed return #{key}" } ]
      end
    end

    trait :reviewed do
      reviewed_by { association(:user, company: company) }
      reviewed_at { Time.current }
    end
  end
end
