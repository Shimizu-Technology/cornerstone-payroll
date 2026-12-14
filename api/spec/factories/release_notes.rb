# frozen_string_literal: true

FactoryBot.define do
  factory :release_note do
    association :organization
    sequence(:title) { |n| "Payroll update #{n}" }
    what_changed { "Added a clearer summary before finalizing payroll." }
    why { "So reviewers can confirm totals without opening separate reports." }
    where_label { "Open Pay Runs" }
    where_path { "/pay-periods" }
    audience { "firm_staff" }
    category { "new" }
    released_on { Date.new(2026, 12, 8) }
    status { "draft" }
    major { false }
    screenshots { [] }

    trait :published do
      status { "published" }
      published_at { Time.current }
    end

    trait :client_portal do
      audience { "client_portal" }
      where_label { "Open Messages" }
      where_path { "/messages" }
    end

    trait :approved do
      transient do
        approver { nil }
      end
      status { "approved" }
      approved_by { approver || association(:user, organization: organization, company: organization.companies.first || association(:company, organization: organization), role: "admin") }
      approved_at { Time.current }
    end

    trait :published_client_portal do
      client_portal
      approved
      status { "published" }
      published_at { Time.current }
    end

    trait :summary do
      category { "summary" }
      where_label { nil }
      where_path { nil }
      major { false }
    end

    trait :major do
      major { true }
    end
  end
end
