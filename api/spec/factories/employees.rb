# frozen_string_literal: true

FactoryBot.define do
  factory :employee do
    company
    department
    first_name { Faker::Name.first_name }
    last_name { Faker::Name.last_name }
    sequence(:ssn_encrypted) { |n| format("100-70-%04d", n % 10_000) }
    # Employee-app sign-up checks date of birth, so an invite needs one
    # (EmployeeLinks::InviteEligibility).
    date_of_birth { Date.new(1990, 6, 15) }
    employment_type { "hourly" }
    pay_rate { 15.00 }
    pay_frequency { "biweekly" }
    status { "active" }
    filing_status { "single" }
    allowances { 0 }
    additional_withholding { 0 }
    retirement_rate { 0 }
    roth_retirement_rate { 0 }
    hire_date { Date.new(2024, 1, 1) }
    address_line1 { "123 Marine Corps Dr" }
    city { "Hagatna" }
    state { "GU" }
    zip { "96910" }

    trait :hourly do
      employment_type { "hourly" }
      pay_rate { 15.00 }
    end

    trait :salary do
      employment_type { "salary" }
      pay_rate { 52_000.00 } # Annual salary
    end

    trait :with_retirement do
      retirement_rate { 0.04 }
    end

    trait :with_roth do
      roth_retirement_rate { 0.03 }
    end

    trait :married do
      filing_status { "married" }
    end

    trait :head_of_household do
      filing_status { "head_of_household" }
    end

    trait :contractor do
      employment_type { "contractor" }
      contractor_type { "individual" }
      contractor_pay_type { "flat_fee" }
    end

    trait :business_contractor do
      contractor
      contractor_type { "business" }
      business_name { "#{Faker::Company.name} LLC" }
      sequence(:contractor_ein) { |n| format("98-%07d", n % 10_000_000) }
      ssn_encrypted { nil }
    end
  end
end
