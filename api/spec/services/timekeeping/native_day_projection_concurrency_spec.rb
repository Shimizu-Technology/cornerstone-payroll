# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping::NativeDayProjection concurrency and canonical lock fences", :rls, type: :model do
  self.use_transactional_tests = false

  let(:guam_zone) { Time.find_zone!("Pacific/Guam") }

  it "serializes concurrent first-insert and revision projections under canonical locks, fails closed on nil scope, and handles concurrent revocation without deadlocks or partial writes" do
    org = create(:organization, slug: "native-proj-conc-#{SecureRandom.hex(4)}")
    company = create(:company,
      organization: org,
      name: "Concurrency Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "conc-demo-#{SecureRandom.hex(4)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "conc-demo" })
    admin = create(:user, role: :org_admin, organization: org, company: company, name: "Admin Conc", clerk_id: "user_conc_#{SecureRandom.hex(4)}")
    manager = create(:user, role: :manager, organization: org, company: company, explicit_company_assignments: true, name: "Mgr Conc", clerk_id: "user_conc_mgr_#{SecureRandom.hex(4)}")
    CompanyAssignment.create!(user: manager, company: company, granted_by: admin)

    employee = TenantScope.as_system(reason: "Concurrency fixture") do
      create(:employee, company: company, department: nil, first_name: "Conc", last_name: "Worker", employment_type: "hourly", pay_rate: 20.0)
    end

    activation = nil
    subject = nil
    shift = nil
    review_group = nil
    reviewer_grant = nil
    pay_period = nil

    TenantScope.with_company(company.id) do
      activation = ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
      CompanyWorkweek.create!(
        company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: admin, confirmed_at: Time.current, notes: "Confirmed Sunday Guam workweek"
      )
      EmployeeWorkProfile.create!(
        company: company, employee: employee, effective_on: Date.new(2026, 1, 1),
        pay_basis: "hourly", overtime_status: "nonexempt", timekeeping_mode: "manual",
        source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: admin, confirmed_at: Time.current
      )
      pay_period = create(:pay_period,
        company: company,
        start_date: Date.new(2026, 12, 6),
        end_date: Date.new(2026, 12, 19),
        pay_date: Date.new(2026, 12, 24),
        status: "draft")
      review_group = TimekeepingReviewGroup.create!(company: company, name: "Conc Group", code: "CONC", status: "active", created_by_user: admin)
      TimekeepingReviewGroupReviewer.create!(company: company, review_group: review_group, user: admin, assigned_by_user: admin, assigned_at: Time.current, status: "active")
      reviewer_grant = TimekeepingReviewGroupReviewer.create!(company: company, review_group: review_group, user: manager, assigned_by_user: admin, assigned_at: Time.current, status: "active")
      subject = TimekeepingClockSubject.create!(company: company, employee: employee)
      TimekeepingWorkerAssignment.create!(
        company: company, clock_subject: subject, employee: employee, review_group: review_group,
        version: 1, assigned_at: guam_zone.local(2026, 12, 1, 0, 0), assigned_by_user: admin, status: "active"
      )

      in_at = guam_zone.local(2026, 12, 7, 8, 0).utc
      out_at = guam_zone.local(2026, 12, 7, 16, 0).utc
      shift = TimekeepingShift.create!(
        company: company, clock_subject: subject, module_switch: activation,
        status: "completed", entry_source: "phone", timezone: "Pacific/Guam",
        clocked_in_at: in_at, clocked_out_at: out_at,
        clock_in_work_date: Date.new(2026, 12, 7), clock_out_work_date: Date.new(2026, 12, 7),
        workweek_started_on: Date.new(2026, 12, 6),
        paid_break_seconds: 0, unpaid_break_seconds: 0, worked_seconds: 8 * 3600
      )

      snap = Timekeeping::ShiftReview.new.material_snapshot_for_shift(company: company, shift: shift, now: Time.current)
      TimekeepingShiftReviewDecision.create!(
        company: company, clock_subject: subject, employee: employee, shift: shift,
        module_switch: activation, review_group: review_group, actor_user: admin,
        decision_number: 1, target_source_revision: 0, review_status: "approved",
        overtime_authorization_status: "not_applicable", compensable_worked_seconds: 8 * 3600,
        reason: "Approved for concurrency test", action_key: "conc-dec-1-#{SecureRandom.hex(4)}",
        request_fingerprint: Digest::SHA256.hexdigest("conc-1"),
        decided_at: Time.current,
        metadata: { "material_evidence_fingerprint" => snap[:material_evidence_fingerprint] }
      )
    end

    # 0. Nil or empty caller-supplied scope MUST fail closed (never allow staff disclosure)
    TenantScope.with_company(company.id) do
      expect {
        Timekeeping::NativeDayProjection.new.project_locked_subject!(
          company: company,
          activation: activation,
          subject: subject,
          employee: employee,
          range: Date.new(2026, 12, 7)..Date.new(2026, 12, 7),
          assigned_group_ids: nil
        )
      }.to raise_error(Timekeeping::ShiftReview::ForbiddenError)
      expect(DailyTimeRecord.native_clock.count).to eq(0)
    end

    # 1. Concurrent first insert under canonical locks
    run_concurrent = lambda do
      barrier = Queue.new
      threads = 2.times.map do
        Thread.new do
          barrier.pop
          ActiveRecord::Base.connection_pool.with_connection do
            TenantScope.with_company(company.id) do
              Timekeeping::NativeDayProjection.new.project_subject_days!(
                company: company,
                actor: admin,
                clock_subject_id: subject.id,
                start_date: Date.new(2026, 12, 7),
                end_date: Date.new(2026, 12, 7)
              )
            end
          end
        end
      end
      2.times { barrier.push(:go) }
      threads.map(&:value)
    end

    results_1 = run_concurrent.call
    dtr_ids_1 = results_1.map { |r| r.projected_days.fetch(Date.new(2026, 12, 7))[:record].id }.uniq
    expect(dtr_ids_1.size).to eq(1)
    expect(results_1.count { |r| r.projected_days.fetch(Date.new(2026, 12, 7))[:changed] }).to eq(1)
    expect(results_1.count { |r| r.projected_days.fetch(Date.new(2026, 12, 7))[:replayed] }).to eq(1)

    # 2. Revise the shift and re-approve, then run concurrent revision projection
    TenantScope.with_company(company.id) do
      corr = TimekeepingShiftCorrection.create!(
        company: company, clock_subject: subject, employee: employee, shift: shift,
        module_switch: activation, review_group: review_group, actor_user: admin,
        revision_number: 1,
        corrected_clocked_in_at: guam_zone.local(2026, 12, 7, 8, 0).utc,
        corrected_clocked_out_at: guam_zone.local(2026, 12, 7, 17, 0).utc,
        corrected_clock_in_work_date: Date.new(2026, 12, 7),
        corrected_clock_out_work_date: Date.new(2026, 12, 7),
        corrected_workweek_started_on: Date.new(2026, 12, 6),
        timezone: "Pacific/Guam",
        corrected_paid_break_seconds: 0,
        corrected_unpaid_break_seconds: 0,
        corrected_worked_seconds: 9 * 3600,
        reason: "Extended shift by 1 hour",
        action_key: "conc-corr-1-#{SecureRandom.hex(4)}",
        request_fingerprint: Digest::SHA256.hexdigest("conc-corr-1"),
        recorded_at: Time.current
      )
      shift.association(:corrections).reset
      prev_decision = shift.review_decisions.latest_first.first
      snap_2 = Timekeeping::ShiftReview.new.material_snapshot_for_shift(company: company, shift: shift, now: Time.current)
      TimekeepingShiftReviewDecision.create!(
        company: company, clock_subject: subject, employee: employee, shift: shift,
        module_switch: activation, review_group: review_group, actor_user: admin,
        decision_number: 2, supersedes_decision: prev_decision,
        shift_correction: corr, target_source_revision: 1,
        review_status: "approved", overtime_authorization_status: "not_applicable",
        compensable_worked_seconds: 9 * 3600,
        reason: "Re-approved revised shift", action_key: "conc-dec-2-#{SecureRandom.hex(4)}",
        request_fingerprint: Digest::SHA256.hexdigest("conc-2"),
        decided_at: Time.current,
        metadata: { "material_evidence_fingerprint" => snap_2[:material_evidence_fingerprint] }
      )
    end

    results_2 = run_concurrent.call
    dtr_ids_2 = results_2.map { |r| r.projected_days.fetch(Date.new(2026, 12, 7))[:record].id }.uniq
    expect(dtr_ids_2.size).to eq(1)
    expect(dtr_ids_2.first).not_to eq(dtr_ids_1.first)
    expect(results_2.count { |r| r.projected_days.fetch(Date.new(2026, 12, 7))[:changed] }).to eq(1)
    expect(results_2.count { |r| r.projected_days.fetch(Date.new(2026, 12, 7))[:replayed] }).to eq(1)

    # 3. Concurrent reviewer grant revocation vs worksheet preview generation under canonical lock order
    # Add a second shift on Dec 8 so a writable preview would insert a new DailyTimeRecord if allowed.
    TenantScope.with_company(company.id) do
      shift_2 = TimekeepingShift.create!(
        company: company, clock_subject: subject, module_switch: activation,
        status: "completed", entry_source: "phone", timezone: "Pacific/Guam",
        clocked_in_at: guam_zone.local(2026, 12, 8, 8, 0).utc,
        clocked_out_at: guam_zone.local(2026, 12, 8, 16, 0).utc,
        clock_in_work_date: Date.new(2026, 12, 8), clock_out_work_date: Date.new(2026, 12, 8),
        workweek_started_on: Date.new(2026, 12, 6),
        paid_break_seconds: 0, unpaid_break_seconds: 0, worked_seconds: 8 * 3600
      )
      snap_3 = Timekeeping::ShiftReview.new.material_snapshot_for_shift(company: company, shift: shift_2, now: Time.current)
      TimekeepingShiftReviewDecision.create!(
        company: company, clock_subject: subject, employee: employee, shift: shift_2,
        module_switch: activation, review_group: review_group, actor_user: admin,
        decision_number: 1, target_source_revision: 0, review_status: "approved",
        overtime_authorization_status: "not_applicable", compensable_worked_seconds: 8 * 3600,
        reason: "Approved Dec 8 for concurrent revocation test", action_key: "conc-dec-3-#{SecureRandom.hex(4)}",
        request_fingerprint: Digest::SHA256.hexdigest("conc-3"),
        decided_at: Time.current,
        metadata: { "material_evidence_fingerprint" => snap_3[:material_evidence_fingerprint] }
      )
    end

    # Bounded synchronization: hold FOR UPDATE on reviewer_grant in Thread A, start preview in Thread B,
    # then revoke grant and commit Thread A; Thread B MUST observe the revocation and fail closed with 0 new rows.
    lock_acquired = Queue.new
    release_revoke = Queue.new
    preview_outcome = nil

    revoker = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantScope.with_company(company.id) do
          TimekeepingReviewGroupReviewer.transaction do
            locked_grant = TimekeepingReviewGroupReviewer.lock("FOR UPDATE").find(reviewer_grant.id)
            lock_acquired.push(:locked)
            release_revoke.pop
            locked_grant.update!(status: "revoked", revoked_at: Time.current, revoked_by_user_id: admin.id)
          end
        end
      end
    end

    lock_acquired.pop

    previewer = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantScope.with_company(company.id) do
          begin
            Timekeeping::NativeHoursWorksheetPreview.new.preview(
              company: company,
              actor: manager,
              pay_period_id: pay_period.id,
              persist: true,
              request_method: "POST",
              action_name: "create"
            )
            preview_outcome = :allowed
          rescue Timekeeping::ShiftReview::ForbiddenError => e
            preview_outcome = e.code
          end
        end
      end
    end

    # Give previewer a brief moment to block on the reviewer grant lock, then commit revocation
    sleep 0.15
    release_revoke.push(:commit)
    revoker.join(5)
    previewer.join(5)

    expect(preview_outcome).to eq("reviewer_scope_required")

    TenantScope.with_company(company.id) do
      # Zero partial writes for Dec 8 on refusal!
      expect(DailyTimeRecord.native_clock.where(work_date: Date.new(2026, 12, 8)).count).to eq(0)

      rows = DailyTimeRecord.where(employee_id: employee.id, work_date: Date.new(2026, 12, 7), ledger_key: "native_clock").order(:revision).to_a
      expect(rows.size).to eq(2)
      expect(rows.first.revision).to eq(1)
      expect(rows.first.superseded_at).to be_present
      expect(rows.second.revision).to eq(2)
      expect(rows.second.supersedes_id).to eq(rows.first.id)
      expect(rows.second.superseded_at).to be_nil
      expect(rows.second.actual_worked_hours).to eq(9.0)
    end
  ensure
    if defined?(company) && company&.persisted?
      TenantScope.as_system(reason: "Cleanup native projection concurrency fixtures") do
        ActiveRecord::Base.connection.execute(<<~SQL)
          SET LOCAL session_replication_role = 'replica';
          DELETE FROM daily_time_records WHERE company_id = #{company.id};
          DELETE FROM audit_logs WHERE company_id = #{company.id};
          DELETE FROM pay_periods WHERE company_id = #{company.id};
          DELETE FROM timekeeping_shift_review_decisions WHERE company_id = #{company.id};
          DELETE FROM timekeeping_shift_corrections WHERE company_id = #{company.id};
          DELETE FROM timekeeping_review_group_reviewers WHERE company_id = #{company.id};
          DELETE FROM timekeeping_worker_assignments WHERE company_id = #{company.id};
          DELETE FROM timekeeping_review_groups WHERE company_id = #{company.id};
          DELETE FROM timekeeping_shift_attendances WHERE company_id = #{company.id};
          DELETE FROM timekeeping_shifts WHERE company_id = #{company.id};
          DELETE FROM timekeeping_clock_subjects WHERE company_id = #{company.id};
          DELETE FROM employee_work_profiles WHERE company_id = #{company.id};
          DELETE FROM company_workweeks WHERE company_id = #{company.id};
          DELETE FROM company_module_switches WHERE company_id = #{company.id};
          DELETE FROM company_assignments WHERE company_id = #{company.id};
          DELETE FROM employees WHERE company_id = #{company.id};
          DELETE FROM users WHERE id IN (#{[ admin&.id, manager&.id ].compact.join(',')});
          DELETE FROM companies WHERE id = #{company.id};
          DELETE FROM organizations WHERE id = #{org.id};
          SET LOCAL session_replication_role = 'origin';
        SQL
      end
    end
  end
end
