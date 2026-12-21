# frozen_string_literal: true

# W-B1 made lunch the only default break and the after-lunch "I did no work"
# question opt-in. Specs written for the earlier defaults (rest and lunch
# offered, the question asked) opt into that mode with real settings rows,
# the way a company would.
module BreakPolicyHelpers
  module_function

  def offer_rest_and_ask_meal_relief!(company, break_types: %w[paid_rest unpaid_meal], ask: true)
    TenantScope.with_company(company.id) do
      kiosk = TimekeepingKioskSetting.find_or_initialize_by(company_id: company.id)
      kiosk.update!(break_types: break_types)
      policy_settings!(company, meal_relief_question: ask)
    end
  end

  # Creates the company's policy row, or updates the one a helper made.
  def policy_settings!(company, **attributes)
    TenantScope.with_company(company.id) do
      row = TimekeepingPolicySetting.find_or_initialize_by(company_id: company.id)
      row.update!(**attributes, **(row.persisted? ? { version: row.version + 1 } : {}))
      row
    end
  end
end
