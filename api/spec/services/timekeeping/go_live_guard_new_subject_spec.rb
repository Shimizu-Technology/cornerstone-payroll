# frozen_string_literal: true

require "rails_helper"

# Timekeeping::GoLiveGuard.refuse_new_subject!: every path that can give a
# real company's worker their first clock subject refuses while earlier
# payroll has no seal, and creates no subject. An existing subject is reused,
# and demo companies stay exempt.
RSpec.describe Timekeeping::GoLiveGuard, "before a new clock subject" do
  let(:organization) { create(:organization) }
  let(:real) { create(:company, organization: organization, payroll_environment: "live") }
  let(:demo) do
    create(:company, organization: organization, payroll_environment: "live", demo: true,
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "guard-subject-demo" })
  end

  def unsealed_run!(company)
    create(:pay_period, company: company, status: "committed", committed_at: Time.current,
      start_date: Date.new(2026, 10, 25), end_date: Date.new(2026, 11, 7), pay_date: Date.new(2026, 11, 13))
  end

  def subjects(company) = TenantScope.with_company(company.id) { TimekeepingClockSubject.where(company_id: company.id).count }

  # Each path's own subject helper, run the way its callers run it: in the
  # company's tenant scope, inside a transaction holding the company lock.
  PATHS = {
    "phone clock" => [ Timekeeping::PhoneClock::ConflictError,
      ->(company, employee) { Timekeeping::PhoneClock.allocate.send(:lock_clock_subject!, company, employee, create_if_missing: true) } ],
    "kiosk PINs" => [ Timekeeping::Kiosk::ConflictError,
      ->(company, employee) { Timekeeping::Kiosk.new.send(:lock_clock_subject!, company, employee, create_if_missing: true) } ],
    "assignments" => [ Timekeeping::Assignments::ConflictError,
      ->(company, employee) { Timekeeping::Assignments.new.send(:find_or_create_clock_subject!, company, employee) } ],
    "schedule board" => [ Timekeeping::Assignments::ConflictError,
      ->(company, employee) { Timekeeping::ScheduleBoard.new.send(:find_or_create_clock_subject!, company, employee) } ],
    "staff-assisted entry" => [ Timekeeping::ShiftReview::ConflictError,
      ->(company, employee) { Timekeeping::StaffAssistedEntry.new.send(:lock_or_create_subject!, company, employee) } ]
  }.freeze

  def create_subject(company, employee, path)
    TenantScope.with_company(company.id) do
      ActiveRecord::Base.transaction do
        locked = Company.lock("FOR SHARE").find(company.id)
        PATHS.fetch(path).last.call(locked, employee)
      end
    end
  end

  PATHS.each do |path, (error_class, _create)|
    describe path do
      it "refuses a real company's first subject while earlier payroll is unsealed, and creates none" do
        employee = create(:employee, company: real)
        unsealed_run!(real)

        expect { create_subject(real, employee, path) }.to raise_error(error_class) { |error|
          expect(error.code).to eq(described_class::CODE)
          expect(error.status).to eq(:conflict)
          if path == "phone clock"
            # The worker's own surface: no payroll list, pay dates or run types.
            expect(error.message).to eq(described_class::WORKER_MESSAGE)
          else
            expect(error.message).to start_with("Time tracking can't start for this company yet.")
              .and include("regular payroll paid Nov 13, 2026 (committed)")
          end
        }
        expect(subjects(real)).to eq(0)
      end

      it "reuses an existing subject without checking, and creates one for a demo company" do
        employee = create(:employee, company: real)
        existing = TenantScope.with_company(real.id) { TimekeepingClockSubject.create!(company: real, employee: employee, subject_kind: "employee") }
        unsealed_run!(real)
        expect(create_subject(real, employee, path).id).to eq(existing.id)

        demo_employee = create(:employee, company: demo)
        unsealed_run!(demo)
        expect(create_subject(demo, demo_employee, path)).to have_attributes(company_id: demo.id, employee_id: demo_employee.id)
      end
    end
  end
  describe "bulk Give PINs" do
    let(:admin) { create(:user, role: :org_admin, organization: organization, company: demo) }

    it "skips and counts workers new to time tracking, and still commits the PINs for workers who already have a subject" do
      enrolled = create(:employee, company: demo, first_name: "Ana", last_name: "Cruz")
      newcomer = create(:employee, company: demo, first_name: "Ben", last_name: "Santos")
      TenantScope.with_company(demo.id) do
        ModuleSwitch.turn_on_for_demo!(demo, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
        TimekeepingClockSubject.create!(company: demo, employee: enrolled, subject_kind: "employee")
      end
      # A demo company stands in for a real one with unsealed earlier payroll.
      allow(described_class).to receive(:applies_to?).and_call_original
      allow(described_class).to receive(:applies_to?).with(have_attributes(id: demo.id)).and_return(true)
      unsealed_run!(demo)

      result = TenantScope.with_company(demo.id) do
        Timekeeping::Kiosk.new.assign_all_worker_pins!(company: demo, authorize: ->(_locked) { admin })
      end

      expect(result).to include(created_count: 1, skipped_for_unsealed_payroll_count: 1)
      expect(result[:pins].map { |slip| slip[:employee_id] }).to eq([ enrolled.id.to_s ])
      TenantScope.with_company(demo.id) do
        expect(TimekeepingKioskWorkerCredential.where(company_id: demo.id).pluck(:employee_id)).to eq([ enrolled.id ])
        expect(TimekeepingClockSubject.where(company_id: demo.id, employee_id: newcomer.id)).to be_empty
        audit = AuditLog.where(company_id: demo.id, action: "timekeeping_kiosk#worker_pins_assigned").sole
        expect(audit.metadata).to include("created_count" => 1, "skipped_for_unsealed_payroll_count" => 1)
      end
    end
  end
end
