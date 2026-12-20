# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::ShiftReview, "stale review conflicts" do
  let(:service) { described_class.new }
  let(:reviewer) { create(:user, name: "Demo Reviewer") }
  let(:decided_at) { Time.utc(2026, 12, 7, 4, 41) }

  def conflict(latest_correction: nil, latest_decision: nil, expected_correction: 0, expected_decision: 0)
    service.send(:stale_review_conflict,
      expected_correction_revision: expected_correction, expected_decision_number: expected_decision, expected_revision_token: "old",
      current_correction_revision: latest_correction ? 1 : 0, current_decision_number: latest_decision ? 1 : 0, current_revision_token: "new",
      latest_correction: latest_correction, latest_decision: latest_decision, timezone: "Pacific/Guam")
  end

  def user_name_queries
    count = 0
    callback = ->(*, payload) { count += 1 if payload[:sql].match?(/SELECT "users"\."name" FROM "users"/) }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    count
  end

  it "reads each reviewer's name once, however many refused rows they changed" do
    corrections = Array.new(3) { TimekeepingShiftCorrection.new(actor_user_id: reviewer.id, created_at: decided_at) }
    errors = nil
    queries = user_name_queries { errors = corrections.map { |row| conflict(latest_correction: row) } }

    expect(queries).to eq(1)
    expect(errors.map(&:message).uniq).to eq([
      "This shift changed after you opened it: Demo Reviewer edited its times at 2:41 PM. Refresh the list to see the latest before saving."
    ])
    expect(errors.first.details).to include("change" => "times_edited", "changed_by" => "Demo Reviewer")
  end

  it "says an undone approval put the shift back in Waiting rather than that it was already reviewed" do
    undo = TimekeepingShiftReviewDecision.new(actor_user_id: reviewer.id, decision_source: "batch_undo", decided_at: decided_at)
    error = conflict(latest_decision: undo)

    expect(error.details).to include("change" => "approval_undone", "changed_by" => "Demo Reviewer")
    expect(error.message).to eq(
      "This shift changed after you opened it: Demo Reviewer undid its approval at 2:41 PM, so it is back in Waiting. " \
      "Refresh the list to see the latest before saving."
    )
  end
end
