# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping::ShiftReview concurrency", :rls, type: :model do
  include ActiveSupport::Testing::TimeHelpers

  self.use_transactional_tests = false

  let!(:organization) { create(:organization, slug: "review-conc-org-#{SecureRandom.hex(4)}") }
  let!(:company) do
    create(:company,
      organization: organization,
      name: "Review Concurrency Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "review-conc-demo-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "review-conc-demo" })
  end
  let!(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company, name: "Admin") }
  let!(:reviewer_1) do
    create(:user, role: :manager, organization: organization, company: company, explicit_company_assignments: true, name: "Reviewer One")
  end
  let!(:reviewer_2) do
    create(:user, role: :manager, organization: organization, company: company, explicit_company_assignments: true, name: "Reviewer Two")
  end
  let!(:employee) do
    TenantScope.as_system(reason: "Concurrency fixture") { create(:employee, company: company, department: nil) }
  end

  before do
    CompanyAssignment.create!(user: reviewer_1, company: company, granted_by: org_admin)
    CompanyAssignment.create!(user: reviewer_2, company: company, granted_by: org_admin)
  end

  after do
    TenantScope.as_system(reason: "Cleanup review concurrency fixtures") do
      ActiveRecord::Base.connection.execute(<<~SQL)
        SET LOCAL session_replication_role = 'replica';
        DELETE FROM audit_logs WHERE company_id = #{company.id};
        DELETE FROM timekeeping_shift_review_decisions WHERE company_id = #{company.id};
        DELETE FROM timekeeping_shift_corrections WHERE company_id = #{company.id};
        DELETE FROM timekeeping_review_group_reviewers WHERE company_id = #{company.id};
        DELETE FROM timekeeping_work_choice_records WHERE company_id = #{company.id};
        DELETE FROM timekeeping_worker_assignment_categories WHERE company_id = #{company.id};
        DELETE FROM timekeeping_worker_assignment_sites WHERE company_id = #{company.id};
        DELETE FROM timekeeping_worker_assignments WHERE company_id = #{company.id};
        DELETE FROM timekeeping_review_groups WHERE company_id = #{company.id};
        DELETE FROM timekeeping_clock_actions WHERE company_id = #{company.id};
        DELETE FROM timekeeping_punches WHERE company_id = #{company.id};
        DELETE FROM timekeeping_shifts WHERE company_id = #{company.id};
        DELETE FROM timekeeping_clock_subjects WHERE company_id = #{company.id};
        DELETE FROM company_module_switches WHERE company_id = #{company.id};
        DELETE FROM company_assignments WHERE company_id = #{company.id};
        DELETE FROM employees WHERE company_id = #{company.id};
        DELETE FROM users WHERE id IN (#{org_admin.id}, #{reviewer_1.id}, #{reviewer_2.id});
        DELETE FROM companies WHERE id = #{company.id};
        DELETE FROM organizations WHERE id = #{organization.id};
        SET LOCAL session_replication_role = 'origin';
      SQL
    end
  end

  def create_shift_fixture!
    TenantScope.with_company(company.id) do
      activation = ModuleSwitch.turn_on_for_demo!(company, Timekeeping::ShiftReview::SWITCH_KEY, actor: org_admin, expected_id: nil)
      group = TimekeepingReviewGroup.create!(company: company, name: "Ops Group", status: "active", created_by_user: org_admin)
      TimekeepingReviewGroupReviewer.create!(company: company, review_group: group, user: reviewer_1, status: "active", assigned_by_user: org_admin, assigned_at: Time.current)
      TimekeepingReviewGroupReviewer.create!(company: company, review_group: group, user: reviewer_2, status: "active", assigned_by_user: org_admin, assigned_at: Time.current)

      subject = TimekeepingClockSubject.create!(company: company, employee: employee, subject_kind: "employee")
      in_at = Time.zone.parse("2026-12-05 08:00:00 +10:00").utc
      out_at = Time.zone.parse("2026-12-05 16:00:00 +10:00").utc
      TimekeepingWorkerAssignment.create!(
        company: company,
        clock_subject: subject,
        employee: employee,
        review_group: group,
        version: 1,
        status: "active",
        assigned_by_user: org_admin,
        assigned_at: in_at - 1.hour
      )
      TimekeepingShift.create!(
        company: company,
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
    end
  end

  it "serializes concurrent stale decisions so exactly one commits and the loser fails with stale_review_revision and zero mutation" do
    shift = create_shift_fixture!
    initial_token = TenantScope.with_company(company.id) do
      Timekeeping::ShiftReview.new.shift_detail_payload(
        company: company,
        actor: reviewer_1,
        shift_id: shift.id
      ).dig("shift", "source_revision", "revision_token")
    end
    barrier = Queue.new
    ready = Queue.new

    threads = [
      [ reviewer_1, "race-dec-1", "approved", "Reviewer 1 approved first" ],
      [ reviewer_2, "race-dec-2", "denied", "Reviewer 2 denied concurrently" ]
    ].map do |actor, key, status, reason|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          barrier.pop
          TenantScope.with_company(company.id) do
            begin
              result = Timekeeping::ShiftReview.new.decide_shift!(
                company: company,
                actor: actor,
                shift_id: shift.id,
                action_key: key,
                review_status: status,
                reason: reason,
                expected_correction_revision: 0,
                expected_decision_number: 0,
                expected_revision_token: initial_token
              )
              [ :ok, result.status_code, result.payload.dig("decision", "decision_number") ]
            rescue Timekeeping::ShiftReview::ConflictError => e
              [ :conflict, e.code, e.details["current_decision_number"] ]
            end
          end
        end
      end
    end

    2.times { ready.pop }
    2.times { barrier << true }
    outcomes = threads.map(&:value)

    expect(outcomes.count { |o| o[0] == :ok }).to eq(1)
    expect(outcomes.count { |o| o[0] == :conflict && o[1] == "stale_review_revision" && o[2] == 1 }).to eq(1)

    TenantScope.with_company(company.id) do
      expect(TimekeepingShiftReviewDecision.where(company_id: company.id, shift_id: shift.id).count).to eq(1)
    end
  end

  it "serializes a concurrent live source update against a manager review decision using expected_revision_token" do
    shift = create_shift_fixture!
    initial_token = TenantScope.with_company(company.id) do
      Timekeeping::ShiftReview.new.shift_detail_payload(
        company: company,
        actor: reviewer_1,
        shift_id: shift.id
      ).dig("shift", "source_revision", "revision_token")
    end

    # Concurrent neighbor shift in the same workweek changes material evidence
    neighbor_shift = TenantScope.with_company(company.id) do
      in_at = Time.zone.parse("2026-12-03 08:00:00 +10:00").utc
      out_at = Time.zone.parse("2026-12-03 16:00:00 +10:00").utc
      TimekeepingShift.create!(
        company: company,
        clock_subject: shift.clock_subject,
        module_switch: shift.module_switch,
        status: "completed",
        entry_source: "phone",
        clocked_in_at: in_at,
        clocked_out_at: out_at,
        clock_in_work_date: Date.new(2026, 12, 3),
        clock_out_work_date: Date.new(2026, 12, 3),
        workweek_started_on: Date.new(2026, 11, 29),
        timezone: "Pacific/Guam",
        worked_seconds: 28_800,
        paid_break_seconds: 0,
        unpaid_break_seconds: 0
      )
    end

    # Reviewer 1 still holds initial_token captured before neighbor_shift existed
    TenantScope.with_company(company.id) do
      expect do
        Timekeeping::ShiftReview.new.decide_shift!(
          company: company,
          actor: reviewer_1,
          shift_id: shift.id,
          action_key: "stale-after-neighbor-1",
          review_status: "approved",
          reason: "Approving on stale token",
          expected_correction_revision: 0,
          expected_decision_number: 0,
          expected_revision_token: initial_token
        )
      end.to raise_error(Timekeeping::ShiftReview::ConflictError) { |err| expect(err.code).to eq("stale_review_revision") }

      expect(TimekeepingShiftReviewDecision.where(company_id: company.id, shift_id: shift.id).count).to eq(0)
      expect(neighbor_shift).to be_persisted
    end
  end
end
