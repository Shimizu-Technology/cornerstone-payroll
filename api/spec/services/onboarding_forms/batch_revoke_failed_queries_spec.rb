# frozen_string_literal: true

require "rails_helper"

# A tracker or batch read with many failed revokes reads their links in one
# query, so the query count doesn't grow with them.
RSpec.describe "Reading failed revokes", type: :service do
  include EmployeeLinkHelpers
  include ActiveJob::TestHelper

  let(:company) { create(:company, name: "Revoke Read Synthetic Co") }
  let(:manager) { create(:user, company: company, role: :admin) }

  before do
    enable_employee_app!(company)
    allow(EmployeeLinks::InviteEmail).to receive(:deliver).and_return(:sent)
  end

  def cancelled_batch_with_failed_revokes(count)
    people = Array.new(count) do |index|
      create(:employee, company: company, first_name: "Revoke", last_name: "Synthetic #{count}-#{index}",
        email: "revoke.#{count}.#{index}@example.test")
    end
    batch, = TenantScope.with_company(company.id) do
      OnboardingForms::Batch.start!(company: company, actor: manager, employee_ids: people.map(&:id), request_key: SecureRandom.uuid)
    end
    perform_enqueued_jobs
    allow(OnboardingForms::Batch).to receive(:revoke_open_invite!).and_raise(EmployeeLinks::Forbidden, "Synthetic revoke refusal")
    # One try, so each send gives up at once.
    stub_const("OnboardingForms::CancelRevocation::MAX_ATTEMPTS", 1)
    batch.update_columns(status: "running", finished_at: nil)
    TenantScope.with_company(company.id) { OnboardingForms::Batch.cancel!(batch: batch, actor: manager) }
    expect(batch.sends.where(status: "revoke_failed").count).to eq(count)
    batch.reload
  end

  def link_queries
    count = 0
    callback = lambda do |*, payload|
      count += 1 if payload[:sql].include?('"employee_account_links"') && !payload[:name].to_s.include?("SCHEMA")
    end
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    count
  end

  it "reads the links in one query however many sends failed to revoke" do
    small = cancelled_batch_with_failed_revokes(2)
    small_batch = link_queries { OnboardingForms::Batch.payload(small, for_staff: true) }
    small_tracker = link_queries { OnboardingForms::Tracker.new(company).rows.map(&:request_line) }

    large = cancelled_batch_with_failed_revokes(6)
    large_batch = link_queries { OnboardingForms::Batch.payload(large, for_staff: true) }
    large_tracker = link_queries { OnboardingForms::Tracker.new(company).rows.map(&:request_line) }

    expect(small_batch).to eq(1)
    expect(large_batch).to eq(small_batch)
    expect(large_tracker).to eq(small_tracker)
    expect(OnboardingForms::Batch.payload(large, for_staff: true)[:counts]).to include(revoke_failed: 6)
  end
end
