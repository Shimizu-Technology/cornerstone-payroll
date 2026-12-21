# frozen_string_literal: true

require "rails_helper"

# Onboarding slice 2 (spec v5 §3.1, §8.2, §8.3, §10.2): pre-engagement
# contractors, W-9 requests and Engage. Fictional people and numbers only.
RSpec.describe "Pre-engagement contractors and W-9 requests" do
  include W9SpecHelpers
  include OnboardingSlice2Helpers
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:admin) { create(:user, role: :org_admin, company: company, organization: company.organization) }
  let(:manager) do
    create(:user, :with_client_assignment, role: :client, client_access_level: "manager", company: company,
      organization: company.organization, name: "Manager One")
  end
  let(:viewer) do
    create(:user, :with_client_assignment, role: :client, client_access_level: "viewer", company: company,
      organization: company.organization)
  end

  before { stub_w9_fingerprint_key! }
  after { travel_back }

  def in_company(&block)
    TenantScope.with_company(company.id, &block)
  end

  describe "the gate" do
    it "refuses every action while hr.form_requests is off, for staff and managers alike" do
      slice2_client_portal!(company)
      slice2_w9_digital_on!(company, admin)

      [ admin, manager ].each do |actor|
        expect { slice2_intake!(company, actor) }.to raise_error(OnboardingFormAccess::GateOff)
      end
      expect(in_company { Employee.where(company_id: company.id).w9_intake.count }).to eq(0)
    end
  end

  describe "client writes under the organization lock" do
    before { slice2_gates_on!(company, admin) }

    let(:pending_hire) do
      hire = create(:employee, company: company, status: "inactive", portal_pending_approval: true)
      create(:employee_change_request, company: company, employee: hire, requested_by: manager, request_kind: "create")
      hire
    end
    let(:writes) do
      intake = slice2_intake!(company, admin)
      review, request = in_company do
        create_approved_w9_ceremony!
        signer = create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
          email: "casey@example.test", ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN)
        review = slice2_sign_via_invite!(company, signer, admin).review_request
        W9InviteService.create!(company: company, employee: intake, actor: admin, recipient_email: intake.email,
          email_binding_confirmed: true)
        [ review, OnboardingFormRequest.open_requests.find_by!(employee_id: intake.id) ]
      end
      hire = pending_hire
      {
        create: -> { slice2_intake!(company, manager, email: "new.fictional@example.test") },
        engage: -> do
          W9IntakeContractors::Engage.call!(company: company, actor: manager, employee: intake, attrs: slice2_engage_attrs)
        end,
        close: -> { W9IntakeContractors::Close.call!(company: company, actor: manager, employee: intake) },
        request_w9_first: -> do
          W9IntakeContractors::RequestW9First.call!(company: company, actor: manager, employee: hire,
            attrs: { contractor_type: "individual" })
        end,
        cancel_request: -> { OnboardingFormRequests.cancel!(request: request, actor: manager) },
        quarantine: -> { W9Quarantine.quarantine!(review: review, actor: manager) }
      }
    end

    def snapshot
      [ Employee, OnboardingFormRequest, EmployeeW9ReviewRequest, EmployeeW9Invite, EmployeeChangeRequest ].map do |model|
        model.where(company_id: company.id).order(:id).map(&:attributes)
      end
    end

    it "takes the organization FOR SHARE and stops every client write when the portal was removed meanwhile" do
      writes
      before = in_company { snapshot }
      allow(OrganizationLock).to receive(:lock_all!).and_call_original
      allow(PlatformEntitlements).to receive(:require_module!)
        .and_raise(PlatformEntitlements::ModuleNotEntitled.new(module_key: PlatformEntitlements::CLIENT_PORTAL_MODULE))

      writes.each do |name, write|
        expect { in_company(&write) }.to raise_error(PlatformEntitlements::ModuleNotEntitled), name.to_s
      end
      expect(OrganizationLock).to have_received(:lock_all!)
        .with([ company.organization_id ], mode: "FOR SHARE", return_records: false).exactly(writes.size).times
      expect(in_company { snapshot }).to eq(before)
    end

    it "stops every client write when the company changed organization meanwhile" do
      writes
      before = in_company { snapshot }
      # The request read the company before it moved.
      stale = Company.find(company.id).tap { |record| record.organization_id = create(:organization).id }
      allow(OnboardingFormAccess).to receive(:lock_company!).and_wrap_original { |original, _company, actor| original.call(stale, actor) }

      writes.each do |name, write|
        expect { in_company(&write) }.to raise_error(ModuleSwitch::OrganizationChanged), name.to_s
      end
      expect(in_company { snapshot }).to eq(before)
    end

    it "leaves staff writes on the company lock alone" do
      expect(OrganizationLock).not_to receive(:lock_all!)
      intake = slice2_intake!(company, admin)
      in_company { W9IntakeContractors::Close.call!(company: company, actor: admin, employee: intake) }
      expect(intake.reload.w9_intake_closed_at).to be_present
    end
  end

  describe "Add pre-engagement contractor" do
    before { slice2_gates_on!(company, admin) }

    it "creates an inert contractor with no change request, requirements, readiness gate or checklist task" do
      employee = slice2_intake!(company, manager)

      in_company do
        employee.reload
        expect(employee).to have_attributes(w9_intake_pending: true, employment_type: "contractor", status: "inactive",
          pay_rate: 0, portal_pending_approval: false, readiness_gate_enforced: false, intake_exception: {},
          document_readiness_required: false, w9_intake_created_by_id: manager.id, contact_source: "client")
        expect(EmployeeChangeRequest.where(employee_id: employee.id)).to be_empty
        expect(EmployeeDocumentRequirement.where(employee_id: employee.id)).to be_empty
        expect(employee.employee_compensation_changes.pluck(:source)).to eq([ "w9_intake" ])
        expect(Employee.where(company_id: company.id).intake_incomplete).not_to include(employee)
        expect(Employee.where(company_id: company.id).active).not_to include(employee)
        today = PayrollBusinessClock.today
        expect(Employee.where(company_id: company.id).eligible_for_period(today - 13, today)).not_to include(employee)
        expect(HrTaskSources.source_scopes(company.id).fetch("employee_created")).not_to include(employee)
        expect(AuditLog.where(action: "w9_intake#created", record_id: employee.id)).to exist
      end
    end

    it "needs the business name for a business, and never looks up logins for the email" do
      expect do
        slice2_intake!(company, admin, contractor_type: "business", business_name: nil)
      end.to raise_error(W9IntakeContractors::Error, /business name/)

      expect_any_instance_of(EmployeeContactValidator).not_to receive(:check_login_email)
      employee = slice2_intake!(company, admin, contractor_type: "business", business_name: "Fictional Supply LLC")
      expect(employee.business_name).to eq("Fictional Supply LLC")
    end

    it "refuses a client viewer and a View As session" do
      expect { slice2_intake!(company, viewer) }.to raise_error(OnboardingFormAccess::Denied)
      grant = instance_double(ViewAsGrant, company_id: company.id)
      allow(Current).to receive(:view_as_grant).and_return(grant)
      expect { slice2_intake!(company, admin) }.to raise_error(ActiveRecord::ReadOnlyError)
    end

    it "keeps the row out of staff and client counts and out of JSON for other workers" do
      worker = create(:employee, company: company)
      intake = slice2_intake!(company, admin)

      expect(worker.as_json.keys).not_to include("w9_intake_pending", "w9_intake_created_by_id", "w9_intake_closed_at")
      expect(intake.as_json).to include("w9_intake_pending" => true)
      expect(Employee.where(company_id: company.id).not_w9_intake.pluck(:id)).to eq([ worker.id ])
    end
  end

  describe "W-9 requests" do
    before { slice2_gates_on!(company, admin) }

    it "opens one request when the link is sent, updates it on resend, and closes it when the form is signed" do
      employee = slice2_intake!(company, manager)
      in_company do
        create_approved_w9_ceremony!
        first = W9InviteService.create!(company: company, employee: employee, actor: manager,
          recipient_email: employee.email, email_binding_confirmed: true).invite
        request = OnboardingFormRequest.find_by!(employee_id: employee.id)
        expect(request).to have_attributes(status: "open", form_kind: "w9", channel: "w9_link",
          employee_w9_invite_id: first.id, requested_by_id: manager.id)
        second = W9InviteService.create!(company: company, employee: employee, actor: manager,
          recipient_email: employee.email, email_binding_confirmed: true).invite
        expect(OnboardingFormRequest.where(employee_id: employee.id).count).to eq(1)
        expect(request.reload.employee_w9_invite_id).to eq(second.id)
        expect(first.reload).to have_attributes(status: "revoked", revoke_reason: "reissued")

        slice2_sign_via_invite!(company, employee, manager)
        expect(request.reload).to have_attributes(status: "closed", close_reason: "signed")
        expect(request.closed_at).to be_present
      end
    end

    it "starts the deadline with the first email that goes out, and keeps it on a resend" do
      employee = slice2_intake!(company, manager)
      send_w9 = ->(delivery) do
        allow(W9Notifications::InviteEmail).to receive(:deliver_invite).and_return(delivery)
        W9InviteService.create!(company: company, employee: employee, actor: manager,
          recipient_email: employee.email, email_binding_confirmed: true)
        OnboardingFormRequest.find_by!(employee_id: employee.id).due_on
      end

      in_company do
        create_approved_w9_ceremony!
        expect(%i[skipped failed bounced].map(&send_w9)).to all(be_nil)

        travel 10.days
        due_on = send_w9.call(:sent)
        expect(due_on).to eq(OnboardingFormRequests.due_on_after(Time.current))
        travel 5.days
        expect(send_w9.call(:delivered)).to eq(due_on)
      end
    end

    it "still returns the sent link when the deadline can't be saved" do
      employee = slice2_intake!(company, manager)
      in_company do
        create_approved_w9_ceremony!
        allow(W9Notifications::InviteEmail).to receive(:deliver_invite).and_return(:sent)
        allow(OnboardingFormRequests).to receive(:due_on_after).and_raise(ActiveRecord::LockWaitTimeout)
        result = W9InviteService.create!(company: company, employee: employee, actor: manager,
          recipient_email: employee.email, email_binding_confirmed: true)
        expect(result.invite.reload.status).to eq("pending")
        expect(OnboardingFormRequest.find_by!(employee_id: employee.id).due_on).to be_nil
      end
    end

    it "records nothing while the gate is off, so a company that hasn't opened it sees no change" do
      other = create(:company, organization: company.organization)
      other_admin = create(:user, role: :org_admin, company: other, organization: other.organization)
      contractor = create(:employee, company: other, employment_type: "contractor", contractor_type: "individual",
        email: "pat.fictional@example.test", ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN)
      TenantScope.with_company(other.id) do
        enable_w9_digital!(other, other_admin)
        create_approved_w9_ceremony!
        W9InviteService.create!(company: other, employee: contractor, actor: other_admin,
          recipient_email: contractor.email, email_binding_confirmed: true)
        expect(OnboardingFormRequest.where(company_id: other.id)).to be_empty
      end
    end

    it "is cancelled with its link by the sender, and a second cancel is a conflict" do
      employee = slice2_intake!(company, manager)
      in_company do
        create_approved_w9_ceremony!
        invite = W9InviteService.create!(company: company, employee: employee, actor: manager,
          recipient_email: employee.email, email_binding_confirmed: true).invite
        request = OnboardingFormRequest.find_by!(employee_id: employee.id)

        OnboardingFormRequests.cancel!(request: request, actor: manager)
        expect(request.reload).to have_attributes(status: "cancelled", cancel_reason: "sender_cancelled", closed_by_id: manager.id)
        expect(invite.reload).to have_attributes(status: "revoked", revoke_reason: "cancelled")
        expect { OnboardingFormRequests.cancel!(request: request, actor: manager) }
          .to raise_error(OnboardingFormRequests::Conflict)
      end
    end

    it "closes intake: link revoked, request cancelled as intake_closed, row kept, no new link" do
      employee = slice2_intake!(company, manager)
      in_company do
        create_approved_w9_ceremony!
        invite = W9InviteService.create!(company: company, employee: employee, actor: manager,
          recipient_email: employee.email, email_binding_confirmed: true).invite

        W9IntakeContractors::Close.call!(company: company, actor: manager, employee: employee)
        expect(employee.reload.w9_intake_closed_at).to be_present
        expect(invite.reload.status).to eq("revoked")
        expect(OnboardingFormRequest.find_by!(employee_id: employee.id))
          .to have_attributes(status: "cancelled", cancel_reason: "intake_closed")
        expect do
          W9InviteService.create!(company: company, employee: employee, actor: manager,
            recipient_email: employee.email, email_binding_confirmed: true)
        end.to raise_error(W9InviteService::Error, /closed/)
      end
    end
  end

  describe "Engage" do
    before { slice2_gates_on!(company, admin) }

    def unverified_at_commit(employee)
      in_company do
        today = PayrollBusinessClock.today
        period = create(:pay_period, company: company, start_date: today - 13, end_date: today, pay_date: today + 5)
        create(:payroll_item, company: company, pay_period: period, employee: employee)
        PayPeriodUnverifiedChanges.new(period).relation.where(employee_id: employee.id).pluck(:event_kind)
      end
    end

    it "engages after an applied W-9: active, paid through the compensation history, with a status event" do
      employee = slice2_intake!(company, admin, first_name: "Jordan", last_name: "Synthetic", email: "jordan@example.test")
      in_company do
        create_approved_w9_ceremony!
        result = slice2_sign_via_invite!(company, employee, admin)
        W9ReviewDecision.new(review_request: result.review_request, actor: admin).apply!
      end

      engaged = in_company do
        W9IntakeContractors::Engage.call!(company: company, actor: admin, employee: employee,
          attrs: slice2_engage_attrs(pay_rate: "750.00", pay_frequency: "semimonthly")).employee
      end

      in_company do
        expect(engaged).to have_attributes(w9_intake_pending: false, status: "active", pay_rate: 750,
          pay_frequency: "semimonthly", contractor_pay_type: "flat_fee", hire_date: PayrollBusinessClock.today)
        expect(engaged.w9_engaged_at).to be_within(1.minute).of(Time.current)
        expect(engaged.as_json.keys).not_to include("w9_engaged_at")
        expect(engaged.compensation_on(PayrollBusinessClock.today)).to have_attributes(pay_rate: 750, employment_type: "contractor")
        expect(engaged.employee_status_events.pluck(:event_type, :previous_status, :resulting_status))
          .to eq([ [ "reactivated", "inactive", "active" ] ])
        expect(AuditLog.where(action: "w9_intake#engaged", record_id: engaged.id).sole.metadata)
          .to include("w9_applied" => true, "tin_entered_without_w9" => false)
      end
      # Staff's Engage asks nobody to check staff's own work (§8.1).
      expect(unverified_at_commit(engaged)).to be_empty
    end

    it "needs the taxpayer ID and reason again once a later Applied For W-9 replaced the complete one" do
      employee = slice2_intake!(company, admin, first_name: "Jordan", last_name: "Synthetic", email: "jordan@example.test")
      engage = lambda do |attrs = {}|
        W9IntakeContractors::Engage.call!(company: company, actor: admin, employee: employee, attrs: slice2_engage_attrs(attrs))
      end
      in_company do
        create_approved_w9_ceremony!
        [ synthetic_w9_entries, synthetic_w9_entries("tin_type" => "applied_for", "tin" => nil) ].each do |entries|
          review = slice2_sign_via_invite!(company, employee, admin, entries: entries).review_request
          W9ReviewDecision.new(review_request: review, actor: admin).apply!
        end
        employee.reload
        expect(employee.form_1099_tin).to be_present
        expect(W9IntakeContractors.onboarding_state(employee, actor: admin).dig(:w9_intake, :w9_applied)).to be(false)
        expect { engage.call }.to raise_error(W9IntakeContractors::Error) { |error| expect(error.code).to eq("w9_required") }
        expect(employee.reload.w9_intake_pending).to be(true)

        engage.call(tin: W9SpecHelpers::SYNTHETIC_SSN, tin_type: "ssn", override_reason: "Paper W-9 held at the office",
          address_line1: "1 Fictional Way", city: "Hagatna", state: "GU", zip: "96910")
        expect(AuditLog.where(action: "w9_intake#engaged", record_id: employee.id).sole.metadata)
          .to include("w9_applied" => false, "tin_entered_without_w9" => true)
      end
    end

    it "keeps the applied W-9's address, TIN and type when an older screen still sends override fields" do
      employee = slice2_intake!(company, admin, first_name: "Jordan", last_name: "Synthetic", email: "jordan@example.test")
      in_company do
        create_approved_w9_ceremony!
        result = slice2_sign_via_invite!(company, employee, admin)
        W9ReviewDecision.new(review_request: result.review_request, actor: admin).apply!
        fields = %w[address_line1 address_line2 city state zip contractor_type business_name ssn_encrypted contractor_ein]
        filed = employee.reload.slice(*fields)
        expect(filed["address_line1"]).to be_present

        engaged = W9IntakeContractors::Engage.call!(company: company, actor: admin, employee: employee,
          attrs: slice2_engage_attrs(address_line1: "99 Stale Street", address_line2: "Unit 9", city: "Dededo", state: "CA",
            zip: "90001", tin: "98-7654321", tin_type: "ein", override_reason: "Left over from the form")).employee
        expect(engaged.slice(*fields)).to eq(filed)
      end
    end

    it "needs a TIN and a reason without an applied W-9, runs full filing validation, and refuses a shared TIN" do
      employee = slice2_intake!(company, admin)
      in_company do
        expect do
          W9IntakeContractors::Engage.call!(company: company, actor: admin, employee: employee, attrs: slice2_engage_attrs)
        end.to raise_error(W9IntakeContractors::Error, /No applied W-9/)

        # A saved row would otherwise skip the filing checks (new_filing_profile?).
        expect do
          W9IntakeContractors::Engage.call!(company: company, actor: admin, employee: employee,
            attrs: slice2_engage_attrs(tin: "900-55-1234", tin_type: "ssn", override_reason: "Paper W-9 on file at the client office"))
        end.to raise_error(ActiveRecord::RecordInvalid, /Address line1 can't be blank/)
        expect(employee.reload.w9_intake_pending).to be(true)

        create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
          first_name: "Other", last_name: "Contractor", ssn_encrypted: "900-55-1234")
        expect do
          W9IntakeContractors::Engage.call!(company: company, actor: admin, employee: employee,
            attrs: slice2_engage_attrs(tin: "900-55-1234", tin_type: "ssn", override_reason: "Paper W-9 at the office",
              address_line1: "1 Fictional Way", city: "Hagatna", state: "GU", zip: "96910"))
        end.to raise_error(W9IntakeContractors::Error, /Other Contractor \(record #\d+\) already has this taxpayer ID/)

        engaged = W9IntakeContractors::Engage.call!(company: company, actor: admin, employee: employee,
          attrs: slice2_engage_attrs(tin: "900-55-4321", tin_type: "ssn", override_reason: "Paper W-9 at the office",
            address_line1: "1 Fictional Way", city: "Hagatna", state: "GU", zip: "96910")).employee
        expect(engaged).to have_attributes(status: "active", w9_on_file: false, ssn_digits: "900554321")
        audit = AuditLog.where(action: "w9_intake#engaged", record_id: engaged.id).sole
        expect(audit.metadata).to include("tin_entered_without_w9" => true, "override_reason" => "Paper W-9 at the office")
        expect(audit.metadata.to_json).not_to include("900554321", "900-55-4321")
      end
    end

    it "needs to know whether the TIN is an SSN, ITIN or EIN, and files a sole proprietor's EIN as an EIN" do
      employee = slice2_intake!(company, admin)
      attrs = slice2_engage_attrs(tin: "98-7654321", override_reason: "Paper W-9 at the office",
        address_line1: "1 Fictional Way", city: "Hagatna", state: "GU", zip: "96910")
      engage = ->(worker, extra) do
        W9IntakeContractors::Engage.call!(company: company, actor: admin, employee: worker, attrs: attrs.merge(extra)).employee
      end

      in_company do
        expect { engage.call(employee, {}) }
          .to raise_error(W9IntakeContractors::Error) { |error| expect(error).to have_attributes(field: :tin_type, code: "tin_type_required") }
        expect { engage.call(employee, tin_type: "passport") }.to raise_error(W9IntakeContractors::Error, /SSN, ITIN or EIN/)

        engaged = engage.call(employee, tin_type: "ein")
        expect(engaged).to have_attributes(contractor_type: "business", business_name: "Riley Fictional", ssn_encrypted: nil)
        expect(engaged.form_1099_tin).to eq(type: "EIN", digits: "987654321")
        metadata = AuditLog.where(action: "w9_intake#engaged", record_id: engaged.id).sole.metadata
        expect(metadata).to include("tin_type" => "ein")
        expect(metadata.to_json).not_to include("987654321", "98-7654321")
      end
    end

    it "refuses a document number in the reason" do
      employee = slice2_intake!(company, admin)
      allow(HrTaskEvidence).to receive(:reject_identifiers!).and_raise(HrTaskWriter::Invalid, "Remove document numbers")
      in_company do
        expect do
          W9IntakeContractors::Engage.call!(company: company, actor: admin, employee: employee,
            attrs: slice2_engage_attrs(tin: "900-55-1234", tin_type: "ssn", override_reason: "Saw the passport"))
        end.to raise_error(W9IntakeContractors::Error) { |error| expect(error.field).to eq(:override_reason) }
      end
    end

    it "accepts an ITIN for an individual, and only an EIN for a business" do
      individual = slice2_intake!(company, admin)
      business = slice2_intake!(company, admin, first_name: "Avery", email: "avery.fictional@example.test",
        contractor_type: "business", business_name: "Fictional Supply LLC")
      attrs = slice2_engage_attrs(tin: "900-70-1234", tin_type: "itin", override_reason: "Paper W-9 at the office",
        address_line1: "1 Fictional Way", city: "Hagatna", state: "GU", zip: "96910")

      in_company do
        engaged = W9IntakeContractors::Engage.call!(company: company, actor: admin, employee: individual, attrs: attrs).employee
        expect(engaged).to have_attributes(contractor_type: "individual", ssn_digits: "900701234", contractor_ein: nil)

        expect { W9IntakeContractors::Engage.call!(company: company, actor: admin, employee: business, attrs: attrs) }
          .to raise_error(W9IntakeContractors::Error, /needs an EIN/)
        expect(business.reload.w9_intake_pending).to be(true)

        engaged = W9IntakeContractors::Engage.call!(company: company, actor: admin, employee: business,
          attrs: attrs.merge(tin: "98-1234567", tin_type: "ein")).employee
        expect(engaged).to have_attributes(contractor_type: "business", business_name: "Fictional Supply LLC", ssn_encrypted: nil)
        expect(engaged.form_1099_tin).to eq(type: "EIN", digits: "981234567")
      end
    end

    it "records a new_hire verification item for a client manager's Engage, seen at payroll commit" do
      employee = slice2_intake!(company, manager)
      engaged = in_company do
        W9IntakeContractors::Engage.call!(company: company, actor: manager, employee: employee,
          attrs: slice2_engage_attrs(tin: "900-55-6789", tin_type: "ssn", override_reason: "Signed paper W-9 kept on site",
            address_line1: "1 Fictional Way", city: "Hagatna", state: "GU", zip: "96910")).employee
      end

      expect(unverified_at_commit(engaged)).to include("new_hire")
    end

    it "refuses a manager when the company turned engage_contractor off, and a viewer always" do
      employee = slice2_intake!(company, admin)
      in_company do
        ClientOperatingProfile.where(company_id: company.id).find_each do |profile|
          options = profile.options.deep_dup
          options["client_portal"]["manager_actions"] = { "engage_contractor" => false }
          profile.update_columns(options: options)
        end
      end

      [ manager, viewer ].each do |actor|
        expect do
          in_company do
            W9IntakeContractors::Engage.call!(company: company, actor: actor, employee: employee,
              attrs: slice2_engage_attrs(tin: "900-55-1111", tin_type: "ssn", override_reason: "Paper W-9"))
          end
        end.to raise_error(OnboardingFormAccess::Denied)
      end
    end

    it "keeps status and classification changes for Engage and Close only" do
      employee = slice2_intake!(company, admin)
      in_company do
        expect do
          EmployeeStatusTransitionService.reactivate!(employee: employee, actor: admin,
            attributes: { effective_date: PayrollBusinessClock.today.iso8601 })
        end.to raise_error(EmployeeStatusTransitionService::Error, /Engage this contractor first/)
      end
    end
  end

  describe "adding a contractor whose email another record uses" do
    before { slice2_gates_on!(company, admin) }

    it "warns that another worker, not another employee, uses the address" do
      in_company { create(:employee, company: company, first_name: "Same", last_name: "Household", email: "shared.household@example.test") }

      result = TenantScope.with_company(company.id) do
        W9IntakeContractors::Create.call!(company: company, actor: admin, attrs: {
          first_name: "Sample", last_name: "Payee", email: "shared.household@example.test", contractor_type: "individual"
        })
      end

      expect(result.warnings.map { |warning| warning[:message] })
        .to eq([ "Another worker at this company already uses this email address. Family members may share one, but email invites require a unique address." ])
    end
  end
end
