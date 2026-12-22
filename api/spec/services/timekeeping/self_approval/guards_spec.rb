# frozen_string_literal: true

require "rails_helper"

# A named self-approver (Timekeeping::SelfApproval) passes the shift review
# locks for their own shift. These paths reuse those locks but are not
# labeled or audited as self-review, so each refuses the approver's own shift
# on its own, grant or no grant.
RSpec.describe "Self-approval stays out of attestation, work details and change requests" do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:approver) { create(:user, role: :client, client_access_level: "manager", organization: organization, company: company) }
  let(:colleague) { create(:user, role: :client, client_access_level: "manager", organization: organization, company: company) }
  let(:employee) { create(:employee, company: company) }
  let(:subject_row) { Struct.new(:id, :employee_id).new(77, employee.id) }

  before do
    TenantScope.with_company(company.id) do
      EmployeeAccountLink.create!(user: approver, company: company, employee: employee, status: "active")
    end
  end

  def with_company(&) = TenantScope.with_company(company.id, &)

  # The locks a named approver passes for their own shift, without a real shift.
  def stub_review_locks(actor: approver)
    allow_any_instance_of(Timekeeping::ShiftReview).to receive(:with_shift_review_locks) do |_review, **_args, &block|
      block.call(company: company, actor: actor, subject: subject_row, shift: double("shift", id: 5), activation: nil,
        now: Time.current, review_group: nil, assigned_group_ids: [])
    end
  end

  def grant!
    with_company { create(:timekeeping_self_approval_grant, company: company, user: approver) }
  end

  # Without a grant the real shift review locks already refuse with
  # self_review_forbidden (403, nothing written); spec/requests/client_timekeeping_spec.rb
  # covers both cases end to end. Here the locks are stubbed as a grantee passes them.
  describe "client employer attestation (finding 1)" do
    def attest(actor)
      Timekeeping::ClientAttestation.attest_exception!(
        company: company, actor: actor, shift_id: 5, exception_type: "meal_waiver", action_key: "attest-own-1",
        reason: "Short day", evidence_summary: "Signed form", work_date: "2026-12-06",
        controller_path: "api/v1/client/timekeeping_reviews", action_name: "attest_exception"
      )
    end

    it "refuses an approver's own exception even with a grant, and writes nothing" do
      grant!
      stub_review_locks
      with_company do
        expect { attest(approver) }.to raise_error(Timekeeping::PhoneClock::ForbiddenError) { |error| expect(error.code).to eq("self_attestation_forbidden") }
        expect(TimekeepingShiftException.count).to eq(0)
        expect(TimekeepingClockAction.count).to eq(0)
      end
    end
  end

  describe "work details correction (finding 2)" do
    it "refuses an approver's own shift even with a grant" do
      grant!
      stub_review_locks
      with_company do
        expect do
          Timekeeping::WorkLines::Review.new.correct_shift!(
            company: company, actor: approver, shift_id: 5, lines: [], reason: "Fixing my own lines",
            action_key: "wl-own-1", expected_version: 0
          )
        end.to raise_error(Timekeeping::WorkLines::ForbiddenError) { |error| expect(error.code).to eq("self_review_forbidden") }
      end
    end
  end

  describe "worker change requests (finding 5)" do
    let(:service) { Timekeeping::EmployeeEntryChanges::Review.new(audience: :client) }
    let(:request_row) do
      instance_double(TimekeepingShiftChangeRequest, id: 9, employee_id: employee.id, requested_by_user_id: nil, shift_id: 5, pending?: true)
    end

    before do
      grant!
      allow(service).to receive(:require_decider!)
      allow(service).to receive(:find_request!).and_return(request_row)
    end

    it "refuses approving or rejecting the approver's own request, with a grant" do
      with_company do
        expect do
          service.approve!(company: company, actor: approver, request_id: 9, action_key: "own-approve",
            expected_correction_revision: 0, expected_decision_number: 0, expected_revision_token: "t")
        end.to raise_error(Timekeeping::ShiftReview::ForbiddenError) { |error| expect(error.code).to eq("self_review_forbidden") }

        expect do
          service.reject!(company: company, actor: approver, request_id: 9, action_key: "own-reject", reason: "No")
        end.to raise_error(Timekeeping::ShiftReview::ForbiddenError) { |error| expect(error.code).to eq("self_review_forbidden") }
        expect(AuditLog.where(action: "timekeeping_shift_change_request#reject")).to be_empty
      end
    end

    it "refuses a request the reviewer sent, even for someone else's shift" do
      sent = instance_double(TimekeepingShiftChangeRequest, id: 10, employee_id: create(:employee, company: company).id,
        requested_by_user_id: colleague.id, shift_id: 5, pending?: true)
      allow(service).to receive(:find_request!).and_return(sent)
      with_company do
        expect { service.reject!(company: company, actor: colleague, request_id: 10, action_key: "sent", reason: "No") }
          .to raise_error(Timekeeping::ShiftReview::ForbiddenError) { |error| expect(error.code).to eq("self_review_forbidden") }
      end
    end

    it "checks again on the locked request, against the fresh actor" do
      other = create(:employee, company: company)
      unlocked = instance_double(TimekeepingShiftChangeRequest, id: 11, employee_id: other.id, requested_by_user_id: nil, shift_id: 5, pending?: true)
      # By the time the row is locked it is the colleague's own request.
      locked = instance_double(TimekeepingShiftChangeRequest, id: 11, employee_id: other.id, requested_by_user_id: colleague.id, pending?: true)
      allow(service).to receive(:find_request!).and_return(unlocked)
      allow(TimekeepingShiftChangeRequest).to receive(:where).and_return(double(lock: double(first!: locked)))
      stub_review_locks(actor: colleague)
      with_company do
        expect { service.reject!(company: company, actor: colleague, request_id: 11, action_key: "locked", reason: "No") }
          .to raise_error(Timekeeping::ShiftReview::ForbiddenError) { |error| expect(error.code).to eq("self_review_forbidden") }
        expect(AuditLog.where(action: "timekeeping_shift_change_request#reject")).to be_empty
      end
    end

    it "leaves a colleague's decision on the same request to the normal checks" do
      allow(service).to receive(:replay_decided!).and_return(:normal_path)
      allow(request_row).to receive(:pending?).and_return(false)
      with_company do
        expect(service.reject!(company: company, actor: colleague, request_id: 9, action_key: "k", reason: "No")).to eq(:normal_path)
      end
    end
  end
end
