# frozen_string_literal: true

require "rails_helper"

RSpec.describe DemoCompany::EnableFeatures, :rls do
  let!(:tax_tables) do
    %w[single married].map do |status|
      TaxTable.find_by(tax_year: 2026, filing_status: status) ||
        create(:tax_table, tax_year: 2026, filing_status: status)
    end
  end
  let!(:annual_config) do
    AnnualTaxConfig.find_by(tax_year: 2026) ||
      create(:annual_tax_config, tax_year: 2026, ss_wage_base: 184_500, ss_rate: 0.062, medicare_rate: 0.0145,
        additional_medicare_rate: 0.009, additional_medicare_threshold: 200_000, is_active: false).tap do |config|
        %w[single married].each do |status|
          filing = create(:filing_status_config, annual_tax_config: config, filing_status: status, standard_deduction: 0)
          create(:tax_bracket, filing_status_config: filing, bracket_order: 1, min_income: 0, max_income: nil, rate: 0.10)
        end
      end
  end

  let(:organization) { create(:organization, client_limit: 5) }
  let!(:live_company) { create(:company, organization: organization, name: "Real Paying Client") }
  let!(:admin) { create(:user, company: live_company, organization: organization, role: "admin") }

  before do
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    allow(Resend::Emails).to receive(:send).and_raise("Demo setup must never send outbound email")
  end

  after do
    FileUtils.rm_rf(R2StorageService::LOCAL_STORAGE_ROOT.join("historical-payroll"))
    FileUtils.rm_rf(R2StorageService::LOCAL_STORAGE_ROOT.join("signed_forms"))
  end

  def seed_and_convert_harbor_finch!(include_lifecycle: true)
    seed_result = Current.set(user: admin) do
      DemoCompany::Seed.new(organization: organization, actor: admin, include_lifecycle_showcase: include_lifecycle).call
    end
    kitchen = seed_result.companies.find { |c| c.test_workspace_manifest["demo_fixture_key"] == DemoCompany::Roster::KITCHEN }
    catering = seed_result.companies.find { |c| c.test_workspace_manifest["demo_fixture_key"] == DemoCompany::Roster::CATERING }
    market = seed_result.companies.find { |c| c.test_workspace_manifest["demo_fixture_key"] == DemoCompany::Roster::MARKET }

    # Match production state: Kitchen & Catering converted to flag shape after seed; Market stays legacy_demo.
    TenantScope.as_system(reason: "Convert seeded Kitchen and Catering to demo flag in test transaction") do
      [ kitchen, catering ].each do |demo|
        ApplicationRecord.connection.select_value(
          ApplicationRecord.sanitize_sql_array([ "SELECT convert_demo_company_to_flag(?, ?, ?)", demo.id, admin.id, Time.current ])
        )
      end
    end

    [ kitchen.reload, catering.reload, market&.reload ]
  end

  describe "switch registry coverage and ordering" do
    it "accounts for every key in ModuleSwitch::KEYS and orders parents before children" do
      eligible = described_class.ordered_demo_switch_keys
      reserved = described_class::RESERVED_SWITCH_REASONS.keys

      expect(eligible & reserved).to be_empty
      expect((eligible + reserved).sort).to eq(ModuleSwitch::KEYS.sort)

      ModuleSwitch::PARENTS.each do |child, parent|
        next unless eligible.include?(child)

        expect(eligible.index(parent)).to be < eligible.index(child),
          "Expected parent #{parent} to precede child #{child}"
      end
    end
  end

  describe "hard guards" do
    it "refuses a live company and makes zero writes" do
      expect do
        described_class.new(company: live_company, actor: admin).call
      end.to raise_error(described_class::Refused, /not a demo company/)

      TenantScope.with_company(live_company.id) do
        expect(CompanyModuleSwitch.where(company: live_company)).to be_empty
        expect(W4CeremonyVersion.where(company: live_company)).to be_empty
        expect(CompanyPolicy.where(company: live_company)).to be_empty
        expect(CompanyCredentialType.where(company: live_company)).to be_empty
        expect(Employee.where(company: live_company, employment_type: "contractor")).to be_empty
      end
    end

    it "refuses a practice copy (sandbox)" do
      sandbox = create(:company,
        organization: organization,
        name: "Practice Copy",
        payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox",
        migration_rehearsal_status: "ready",
        migration_source_company: live_company)

      expect do
        described_class.new(company: sandbox, actor: admin).call
      end.to raise_error(described_class::Refused, /not a demo company/)
    end

    it "refuses a non-admin operator" do
      demo = create(:company,
        organization: organization,
        name: "Demo Guard Co",
        payroll_environment: "live",
        demo: true,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "demo-guard-co" })
      accountant = create(:user, company: live_company, organization: organization, role: "accountant")
      TenantScope.with_company(demo.id) { create(:company_assignment, user: accountant, company: demo) }

      expect do
        described_class.new(company: demo, actor: accountant).call
      end.to raise_error(described_class::Refused, /organization administrator/)
    end
  end

  describe "end-to-end activation, synthetic data, idempotency, isolation, and DB integrity" do
    it "enables all 13 demo switches, seeds every feature, stays idempotent, isolates other companies, and passes DatabaseIntegrity.verify! under RLS raise" do
      expect(RlsContextGuard.mode).to eq("raise")
      kitchen, catering, market = seed_and_convert_harbor_finch!(include_lifecycle: true)

      # Add a demo client manager to Kitchen so the pending W-4 review is reviewable by admin.
      allow(DemoOutbound).to receive(:allowlist).and_return(Set["manager@harborfinch-demo.example"])
      client_manager = create(:user, company: kitchen, organization: organization, role: "client", name: "Client Manager",
        email: "manager@harborfinch-demo.example")
      TenantScope.with_company(kitchen.id) do
        create(:company_assignment, user: client_manager, company: kitchen)
      end

      result = described_class.new(company: kitchen, actor: admin).call

      expect(result.switches_enabled).to eq(described_class.ordered_demo_switch_keys)
      expect(result.switches_already_on).to be_empty
      expect(result.switches_left_off.keys).to match_array(%w[
        hr.final_pay_proof
        hr.pto_handoff
        payroll.remittance_tax_dates
        payroll.remittance_client_view
        payroll.remittance_queue
      ])
      expect(result.w4_ceremonies_created.map { |entry| entry[:kind] }).to contain_exactly("self_service", "assisted_in_person")
      expect(result.w9_ceremony_skipped_reason).to include("global")

      TenantScope.with_company(kitchen.id) do
        # 1. Switches on/off, parent-before-child ID order, and per-switch audit evidence.
        switches = CompanyModuleSwitch.where(company: kitchen).open.order(:id).to_a
        expect(switches.map(&:key)).to eq(described_class.ordered_demo_switch_keys)
        described_class::RESERVED_SWITCH_REASONS.each_key do |reserved_key|
          expect(ModuleSwitch.on?(kitchen, reserved_key)).to be(false)
        end

        switches.each do |switch|
          audit = AuditLog.where(company_id: kitchen.id, action: "module_switch#turned_on", record_id: switch.id).last
          expect(audit).to be_present
          expect(audit.user_id).to eq(admin.id)
          expect(audit.metadata).to include(
            "key" => switch.key,
            "demo_setup" => true,
            "reason" => "Demo company setup",
            "operator_user_id" => admin.id
          )
        end

        # 2. Company-scoped W-4 draft ceremonies (no global W-9 row created).
        ceremonies = W4CeremonyVersion.where(company_id: kitchen.id).index_by(&:ceremony_kind)
        expect(ceremonies.keys).to contain_exactly("self_service", "assisted_in_person")
        ceremonies.each_value do |ceremony|
          expect(ceremony.status).to eq("draft")
          expect(ceremony.approved_at).to be_nil
          expect(ceremony.approval_reference).to be_nil
          expect(ceremony.text).to include("DEMO — draft wording, not counsel-approved")
          expect(ceremony.text).to start_with(W4FormEdition.fetch(2026).jurat)
        end
        expect(W4AssistedSigning.usable_ceremony(kitchen)).to eq(ceremonies.fetch("assisted_in_person"))
        expect(W9CeremonyVersion.count).to eq(0)

        # 3. Checklists & tasks (new hire, rehire, offboarding).
        expect(EmployeeHrTask.where(company_id: kitchen.id, task_key: "onboarding_paperwork", source_type: "employee_created")).to exist
        expect(EmployeeHrTask.where(company_id: kitchen.id, task_key: "onboarding_paperwork", source_type: "status_event")).to exist
        expect(EmployeeHrTask.where(company_id: kitchen.id, task_key: "property_return")).to exist

        # 4. Policies needing sign-off + 1 recorded ack.
        expect(CompanyPolicy.where(company_id: kitchen.id, status: "active").count).to eq(2)
        expect(EmployeeHrTask.where(company_id: kitchen.id, task_key: "policy_ack", status: "open")).to exist
        expect(PolicyAcknowledgment.where(company_id: kitchen.id).count).to eq(1)

        # 5. Credential near expiry + renewal task.
        expiring = EmployeeCredential.find(result.seeded_items[:expiring_credential_id])
        expect(expiring.derived_status).to eq("expiring_soon")
        expect(EmployeeHrTask.where(company_id: kitchen.id, task_key: "credential_renewal", source_id: expiring.id, status: "open")).to exist

        # 6. Paper I-9 dates + reverification + open rehire I-9.
        i9 = EmployeeI9Record.find(result.seeded_items[:i9_record_id])
        expect(i9.section1_completed_on).to be_present
        expect(i9.section2_completed_on).to be_present
        expect(i9.reverification_due_on).to be_present
        expect(EmployeeHrTask.where(company_id: kitchen.id, task_key: "i9_reverification", status: "open")).to exist
        expect(EmployeeI9Record.where(company_id: kitchen.id).where.not(employment_event_id: nil)).to exist

        # 7. New-hire report item.
        nh_task = EmployeeHrTask.find(result.seeded_items[:new_hire_report_task_id])
        expect(nh_task.status).to eq("open")
        expect(nh_task.due_on).to be_present
        expect(NewHireReportTracking.items_for(nh_task)).to exist

        # 8. Paper W-4 + uploaded signed scan.
        paper_election = EmployeeW4Election.find(result.seeded_items[:paper_w4_election_id])
        upload = EmployeeSignedFormUpload.find(result.seeded_items[:paper_w4_upload_id])
        expect(paper_election.source).to eq("paper")
        expect(upload.form_kind).to eq("w4")
        expect(upload.employee_w4_election_id).to eq(paper_election.id)
        downloaded = R2StorageService.new.download(upload.storage_key)
        expect(Digest::SHA256.hexdigest(downloaded)).to eq(upload.sha256)

        # 9. Pending W-4 review (reviewable by admin).
        pending_w4 = EmployeeChangeRequest.find(result.seeded_items[:pending_w4_review_id])
        expect(pending_w4).to be_pending
        expect(pending_w4.request_kind).to eq("w4")
        expect(pending_w4.requested_by).to eq(client_manager)
        expect(pending_w4.reviewable_by?(admin)).to be(true)
        detail = W4ReviewDetails.new(pending_w4, actor: admin).detail
        expect(detail[:can_review]).to be(true)

        # 10. Exempt employee due for renewal.
        renewals = W4ExemptRenewalListService.new(company: kitchen).call
        expect(renewals[:counts][:renewal_required]).to be >= 1

        # 11. Agency lock-in letter with comparison grid + employee copy task.
        letter = EmployeeWithholdingLetter.find(result.seeded_items[:lock_in_letter_id])
        expect(letter.letter_type).to eq("lock_in")
        expect(letter.reference).to eq(described_class::DEMO_LOCK_IN_REFERENCE)
        expect(letter.comparison_grid["points"]).to be_present
        expect(EmployeeHrTask.where(company_id: kitchen.id, task_key: "give_withholding_letter_copy", source_id: letter.id)).to exist

        # 12. Contractor needing W-9 invite.
        contractor = Employee.find(result.seeded_items[:w9_contractor_id])
        expect(contractor).to be_contractor
        expect(contractor.w9_on_file).to be(false)
        expect(contractor.contractor_ein).to eq(described_class::DEMO_CONTRACTOR_EIN)
        expect(DemoOutbound.contact_email_allowed?(kitchen, contractor.email)).to be(true)

        # 13. Remittance estimates + wage delivery attestation + recorded settlement.
        settlement = RemittanceSettlement.find(result.seeded_items[:remittance_settlement_id])
        attestation = WageDeliveryAttestation.find(result.seeded_items[:wage_delivery_attestation_id])
        expect(settlement.authority).to eq(PayrollLiabilityPostingService::GUAM_DRT)
        expect(attestation.delivered_on).to be_present
        center = PayrollLiabilityCenterService.new(company: kitchen).estimate_page(page: 1)
        projection = RemittanceEstimateProjection.new(
          company: kitchen,
          center: center,
          recipient_reviews: RemittanceEstimateReadiness.recipient_reviews(CompanyModuleSwitch.open.find_by!(company: kitchen, key: "payroll.remittance_estimates"))
        ).call
        expect(projection[:rows]).to be_present
      end

      # 14. Zero effect on other companies (live client, Catering, Market).
      [ live_company, catering, market ].each do |untouched|
        TenantScope.with_company(untouched.id) do
          expect(CompanyModuleSwitch.where(company: untouched)).to be_empty
          expect(W4CeremonyVersion.where(company: untouched)).to be_empty
          expect(CompanyPolicy.where(company: untouched)).to be_empty
          expect(CompanyCredentialType.where(company: untouched)).to be_empty
          expect(EmployeeSignedFormUpload.where(company: untouched)).to be_empty
          expect(EmployeeWithholdingLetter.where(company: untouched)).to be_empty
          expect(RemittanceSettlement.where(company: untouched)).to be_empty
        end
      end

      # 15. Idempotency: rerunning creates nothing duplicate.
      counts_before = TenantScope.with_company(kitchen.id) do
        {
          switches: CompanyModuleSwitch.where(company: kitchen).count,
          ceremonies: W4CeremonyVersion.where(company: kitchen).count,
          policies: CompanyPolicy.where(company: kitchen).count,
          acks: PolicyAcknowledgment.where(company: kitchen).count,
          cred_types: CompanyCredentialType.where(company: kitchen).count,
          creds: EmployeeCredential.where(company: kitchen).count,
          tasks: EmployeeHrTask.where(company: kitchen).count,
          i9s: EmployeeI9Record.where(company: kitchen).count,
          uploads: EmployeeSignedFormUpload.where(company: kitchen).count,
          w4_elections: EmployeeW4Election.where(company: kitchen).count,
          w4_reviews: EmployeeChangeRequest.w4.where(company: kitchen).count,
          letters: EmployeeWithholdingLetter.where(company: kitchen).count,
          contractors: Employee.where(company: kitchen, employment_type: "contractor").count,
          attestations: WageDeliveryAttestation.where(company: kitchen).count,
          settlements: RemittanceSettlement.where(company: kitchen).count
        }
      end

      rerun = described_class.new(company: kitchen, actor: admin).call
      expect(rerun.switches_enabled).to be_empty
      expect(rerun.switches_already_on).to eq(described_class.ordered_demo_switch_keys)
      expect(rerun.w4_ceremonies_created).to be_empty

      counts_after = TenantScope.with_company(kitchen.id) do
        {
          switches: CompanyModuleSwitch.where(company: kitchen).count,
          ceremonies: W4CeremonyVersion.where(company: kitchen).count,
          policies: CompanyPolicy.where(company: kitchen).count,
          acks: PolicyAcknowledgment.where(company: kitchen).count,
          cred_types: CompanyCredentialType.where(company: kitchen).count,
          creds: EmployeeCredential.where(company: kitchen).count,
          tasks: EmployeeHrTask.where(company: kitchen).count,
          i9s: EmployeeI9Record.where(company: kitchen).count,
          uploads: EmployeeSignedFormUpload.where(company: kitchen).count,
          w4_elections: EmployeeW4Election.where(company: kitchen).count,
          w4_reviews: EmployeeChangeRequest.w4.where(company: kitchen).count,
          letters: EmployeeWithholdingLetter.where(company: kitchen).count,
          contractors: Employee.where(company: kitchen, employment_type: "contractor").count,
          attestations: WageDeliveryAttestation.where(company: kitchen).count,
          settlements: RemittanceSettlement.where(company: kitchen).count
        }
      end
      expect(counts_after).to eq(counts_before)

      # 16. Also verify Catering (2-employee roster) and Market (legacy_demo, no committed periods).
      all_results = described_class.enable_all_harbor_finch!(organization: organization, actor: admin)
      expect(all_results.map { |r| r.company.id }).to contain_exactly(kitchen.id, catering.id, market.id)

      catering_result = all_results.find { |r| r.company.id == catering.id }
      expect(catering_result.switches_enabled).to eq(described_class.ordered_demo_switch_keys)
      expect(catering_result.seeded_items[:remittance_settlement_id]).to be_present
      expect(catering_result.seeded_items[:lock_in_letter_id]).to be_present
      expect(catering_result.seeded_items[:paper_w4_upload_id]).to be_present
      expect(catering_result.seeded_items[:w9_contractor_id]).to be_present

      market_result = all_results.find { |r| r.company.id == market.id }
      expect(market_result.switches_enabled).to eq(described_class.ordered_demo_switch_keys)
      expect(market_result.seeded_items[:remittance_settlement_id]).to be_nil
      expect(market_result.notes.join(" ")).to include("Legacy demo shape")

      # 17. DatabaseIntegrity.verify! passes under RLS raise mode.
      TenantScope.as_system(reason: "Verify database integrity after demo feature enablement") do
        expect(DatabaseIntegrity.verify!).to be(true)
      end
    end
  end
end
