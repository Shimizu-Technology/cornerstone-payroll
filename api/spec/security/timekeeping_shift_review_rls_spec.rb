# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping shift review RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization, slug: "review-rls-org-a-#{SecureRandom.hex(4)}") }
  let!(:org_b) { create(:organization, slug: "review-rls-org-b-#{SecureRandom.hex(4)}") }
  let!(:company_a) do
    create(:company,
      organization: org_a,
      name: "Shift Review RLS Demo A",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "review-rls-demo-a-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "review-rls-a" })
  end
  let!(:company_b) do
    create(:company,
      organization: org_b,
      name: "Shift Review RLS Demo B",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "review-rls-demo-b-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "review-rls-b" })
  end
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }
  let!(:employee_a) do
    TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_a, department: nil) }
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  it "registers all three shift review tables as direct-protected in RlsTables" do
    %w[
      timekeeping_review_group_reviewers
      timekeeping_shift_corrections
      timekeeping_shift_review_decisions
    ].each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
  end

  it "isolates all three tables by company_id and enforces append-only and lifecycle triggers under RLS" do
    ids = TenantScope.with_company(company_a.id) do
      activation = ModuleSwitch.turn_on_for_demo!(company_a, Timekeeping::ShiftReview::SWITCH_KEY, actor: admin_a, expected_id: nil)
      group = TimekeepingReviewGroup.create!(company: company_a, name: "RLS Group", status: "active", created_by_user: admin_a)
      reviewer = TimekeepingReviewGroupReviewer.create!(
        company: company_a,
        review_group: group,
        user: admin_a,
        status: "active",
        assigned_by_user: admin_a,
        assigned_at: Time.current
      )
      subject = TimekeepingClockSubject.create!(company: company_a, employee: employee_a, subject_kind: "employee")
      in_at = Time.zone.parse("2026-12-05 08:00:00 +10:00").utc
      out_at = Time.zone.parse("2026-12-05 16:00:00 +10:00").utc
      TimekeepingWorkerAssignment.create!(
        company: company_a,
        clock_subject: subject,
        employee: employee_a,
        review_group: group,
        version: 1,
        status: "active",
        assigned_by_user: admin_a,
        assigned_at: in_at - 1.hour
      )
      shift = TimekeepingShift.create!(
        company: company_a,
        clock_subject: subject,
        module_switch: activation,
        status: "completed",
        entry_source: "phone",
        clocked_in_at: in_at,
        clocked_out_at: out_at,
        clock_in_work_date: Date.new(2026, 12, 5),
        clock_out_work_date: Date.new(2026, 12, 5),
        workweek_started_on: Date.new(2026, 11, 29),
        timezone: "Pacific/Guam",
        worked_seconds: 28_800,
        paid_break_seconds: 0,
        unpaid_break_seconds: 0
      )

      review_service = Timekeeping::ShiftReview.new
      initial_token = review_service.shift_detail_payload(
        company: company_a,
        actor: admin_a,
        shift_id: shift.id
      ).dig("shift", "source_revision", "revision_token")
      corr_res = review_service.correct_shift!(
        company: company_a,
        actor: admin_a,
        shift_id: shift.id,
        action_key: "rls-corr-1",
        corrected_clocked_in_at: "2026-12-05T08:00:00+10:00",
        corrected_clocked_out_at: "2026-12-05T16:30:00+10:00",
        reason: "RLS test correction",
        expected_correction_revision: 0,
        expected_decision_number: 0,
        expected_revision_token: initial_token
      )
      after_corr_token = corr_res.payload.dig("shift", "source_revision", "revision_token")
      dec_res = review_service.decide_shift!(
        company: company_a,
        actor: admin_a,
        shift_id: shift.id,
        action_key: "rls-dec-1",
        review_status: "approved",
        reason: "RLS test decision",
        expected_correction_revision: 1,
        expected_decision_number: 0,
        expected_revision_token: after_corr_token
      )

      {
        reviewer_id: reviewer.id,
        correction_id: corr_res.payload.dig("correction", "id").to_i,
        decision_id: dec_res.payload.dig("decision", "id").to_i
      }
    end

    # Company B sees zero rows across all three tables
    TenantScope.with_company(company_b.id) do
      expect(TimekeepingReviewGroupReviewer.count).to eq(0)
      expect(TimekeepingShiftCorrection.count).to eq(0)
      expect(TimekeepingShiftReviewDecision.count).to eq(0)
    end

    # Company A sees its rows and DB triggers block mutation/deletion
    TenantScope.with_company(company_a.id) do
      expect(TimekeepingReviewGroupReviewer.count).to eq(1)
      expect(TimekeepingShiftCorrection.count).to eq(1)
      expect(TimekeepingShiftReviewDecision.count).to eq(1)

      expect {
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute("UPDATE timekeeping_shift_corrections SET reason = 'tampered' WHERE id = #{ids[:correction_id]}")
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /append-only/)

      expect {
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute("DELETE FROM timekeeping_shift_corrections WHERE id = #{ids[:correction_id]}")
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /append-only/)

      expect {
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute("UPDATE timekeeping_shift_review_decisions SET review_status = 'denied' WHERE id = #{ids[:decision_id]}")
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /append-only/)

      expect {
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute("DELETE FROM timekeeping_shift_review_decisions WHERE id = #{ids[:decision_id]}")
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /append-only/)

      expect {
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute("DELETE FROM timekeeping_review_group_reviewers WHERE id = #{ids[:reviewer_id]}")
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /cannot be deleted/)
      # Revision/lineage DB constraints prevent skipping prior revisions or mismatched target_source_revision
      corr_row = TimekeepingShiftCorrection.find(ids[:correction_id])
      expect do
        TimekeepingShiftCorrection.transaction(requires_new: true) do
          TimekeepingShiftCorrection.insert_all!([
            corr_row.attributes.except("id").merge(
              "revision_number" => 3,
              "supersedes_correction_id" => corr_row.id,
              "action_key" => "skip-rev-attempt"
            )
          ])
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /immediate prior revision/)

      dec_row = TimekeepingShiftReviewDecision.find(ids[:decision_id])
      expect do
        TimekeepingShiftReviewDecision.transaction(requires_new: true) do
          TimekeepingShiftReviewDecision.insert_all!([
            dec_row.attributes.except("id").merge(
              "decision_number" => 2,
              "supersedes_decision_id" => dec_row.id,
              "target_source_revision" => 2,
              "shift_correction_id" => corr_row.id,
              "action_key" => "mismatch-target-rev"
            )
          ])
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /fk_tk_shift_review_decisions_correction/)
    end
  end
end
