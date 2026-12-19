# frozen_string_literal: true

require "rails_helper"

RSpec.describe DemoCompany::EnableFeatures, :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:tax_tables) do
    %w[single married].map do |status|
      TaxTable.find_by(tax_year: 2026, filing_status: status) ||
        create(:tax_table, tax_year: 2026, filing_status: status)
    end
  end
  let!(:annual_config) do
    AnnualTaxConfig.find_by(tax_year: 2026) ||
      create(:annual_tax_config, tax_year: 2026, ss_wage_base: 184_500, ss_rate: 0.062, medicare_rate: 0.0145,
        additional_medicare_rate: 0.009, additional_medicare_threshold: 200_000, is_active: true).tap do |config|
        AnnualTaxConfig::OFFICIAL_2026_WITHHOLDING.each do |status, data|
          filing = create(:filing_status_config, annual_tax_config: config, filing_status: status, standard_deduction: data.fetch(:adjustment))
          data.fetch(:standard).each_with_index do |(min_inc, max_inc, rate), idx|
            create(:tax_bracket, filing_status_config: filing, bracket_order: idx + 1, min_income: min_inc, max_income: max_inc, rate: rate)
          end
        end
      end
  end

  let(:organization) { create(:organization, client_limit: 5) }
  let!(:live_company) { create(:company, organization: organization, name: "Real Paying Client") }
  let!(:admin) { create(:user, company: live_company, organization: organization, role: "admin") }
  let(:uploaded_keys) { [] }

  before do
    allow(PayrollBusinessClock).to receive(:today).and_return(Date.new(2026, 12, 3))
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    allow(Resend::Emails).to receive(:send).and_raise("Demo setup must never send outbound email")
    original_upload = R2StorageService.instance_method(:upload_immutable_private)
    keys = uploaded_keys
    allow_any_instance_of(R2StorageService).to receive(:upload_immutable_private) do |service, key, *args, **kwargs|
      keys << key
      original_upload.bind_call(service, key, *args, **kwargs)
    end
  end

  after do
    uploaded_keys.uniq.each do |key|
      FileUtils.rm_f(R2StorageService::LOCAL_STORAGE_ROOT.join(key))
    end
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

  def create_demo_client_manager!(company, email: "manager@harborfinch-demo.example")
    allow(DemoOutbound).to receive(:allowlist).and_return(Set[email])
    manager = create(:user, company: company, organization: organization, role: "client", name: "Client Manager", email: email)
    TenantScope.with_company(company.id) do
      create(:company_assignment, user: manager, company: company)
    end
    manager
  end

  def with_env(overrides)
    originals = overrides.keys.index_with { |k| ENV[k] }
    overrides.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    yield
  ensure
    originals.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  def create_minimal_demo_company!(name: "Minimal Demo Co", fixture_key: "minimal-demo-co")
    create(:company,
      organization: organization,
      name: name,
      payroll_environment: "live",
      demo: true,
      pay_frequency: "biweekly",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => fixture_key })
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

  describe "hard guards and tenant scope safety" do
    it "refuses a live company and makes zero writes" do
      expect do
        described_class.new(company: live_company, actor: admin).call
      end.to raise_error(described_class::Refused, /not a demo company/)

      TenantScope.with_company(live_company.id) do
        expect(CompanyModuleSwitch.count).to eq(0)
        expect(W4CeremonyVersion.count).to eq(0)
        expect(CompanyPolicy.count).to eq(0)
        expect(CompanyCredentialType.count).to eq(0)
        expect(Employee.where(employment_type: "contractor").count).to eq(0)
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
      demo = create_minimal_demo_company!(name: "Demo Guard Co", fixture_key: "demo-guard-co")
      accountant = create(:user, company: live_company, organization: organization, role: "accountant")
      TenantScope.with_company(demo.id) { create(:company_assignment, user: accountant, company: demo) }

      expect do
        described_class.new(company: demo, actor: accountant).call
      end.to raise_error(described_class::Refused, /organization administrator/)
    end

    it "fails fast on conflicting tenant scopes instead of writing under another company or system context" do
      demo = create_minimal_demo_company!(name: "Scope Guard Demo", fixture_key: "scope-guard-demo")

      expect do
        TenantScope.with_company(live_company.id) do
          described_class.new(company: demo, actor: admin).call
        end
      end.to raise_error(TenantScope::ConflictingContextError)

      expect do
        TenantScope.as_system(reason: "Verify conflicting context fails") do
          described_class.new(company: demo, actor: admin).call
        end
      end.to raise_error(TenantScope::ConflictingContextError)

      TenantScope.with_company(demo.id) do
        expect(CompanyModuleSwitch.count).to eq(0)
      end
    end
    it "rejects an over-limit audit reason before writing any prerequisites and keeps the default for blank reasons" do
      demo = create_minimal_demo_company!(name: "Reason Guard Demo", fixture_key: "reason-guard-demo")
      TenantScope.with_company(demo.id) do
        create(:employee, company: demo, status: "active")
      end

      expect do
        described_class.new(company: demo, actor: admin, reason: "x" * 501).call
      end.to raise_error(ModuleSwitch::Invalid, /500 characters/)

      TenantScope.with_company(demo.id) do
        expect(CompanyPaySchedule.where(company: demo)).to be_empty
        expect(CompanyWorkweek.where(company: demo)).to be_empty
        expect(CompanyCredentialType.where(company: demo)).to be_empty
        expect(CompanyHrTaskOption.where(company: demo)).to be_empty
        expect(W4CeremonyVersion.where(company: demo)).to be_empty
        expect(CompanyModuleSwitch.where(company: demo)).to be_empty
      end

      result = described_class.new(company: demo, actor: admin, reason: "   ").call
      expect(result.switches_enabled).to include("hr.checklists")
      TenantScope.with_company(demo.id) do
        switch = CompanyModuleSwitch.where(company: demo, key: "hr.checklists").open.sole
        audit = AuditLog.where(company_id: demo.id, action: "module_switch#turned_on", record_id: switch.id).last
        expect(audit.metadata["reason"]).to eq(ModuleSwitch::DEMO_SETUP_REASON)
      end
    end

    it "accepts a 500-character audit reason without overflowing readiness results and records truthful demo-only storage overrides" do
      demo = create_minimal_demo_company!(name: "Long Reason Demo", fixture_key: "long-reason-demo")
      TenantScope.with_company(demo.id) do
        create(:employee, company: demo, status: "active")
      end

      long_reason = "R" * 500
      result = described_class.new(company: demo, actor: admin, reason: long_reason).call
      expect(result.switches_enabled).to include(
        "hr.checklists",
        "hr.checklists.client_view",
        "hr.w4_digital",
        "hr.w9_digital",
        "hr.signed_form_uploads",
        "payroll.remittance_estimates",
        "payroll.remittance_recording"
      )

      TenantScope.with_company(demo.id) do
        client_view = CompanyModuleSwitch.where(company: demo, key: "hr.checklists.client_view").open.sole
        client_view_audit = AuditLog.where(company_id: demo.id, action: "module_switch#turned_on", record_id: client_view.id).last
        expect(client_view_audit.metadata["reason"]).to eq(long_reason)
        expect(client_view.checks.first.fetch("result")).not_to include(long_reason)

        uploads = CompanyModuleSwitch.where(company: demo, key: "hr.signed_form_uploads").open.sole
        uploads_checks = uploads.checks.index_by { |c| c.fetch("key") }
        expect(uploads_checks.fetch("r2_private_bucket").fetch("result")).to include("Demo-only readiness override")
        expect(uploads_checks.fetch("r2_private_bucket").fetch("result")).to include("not verified")
        expect(uploads_checks.fetch("r2_private_bucket").fetch("result")).not_to match(/enforced/i)
        expect(uploads_checks.fetch("r2_no_overwrite_412").fetch("result")).to include("Demo-only readiness override")
        expect(uploads_checks.fetch("r2_no_overwrite_412").fetch("result")).to include("not performed")
        expect(uploads_checks.fetch("r2_no_overwrite_412").fetch("result")).not_to match(/verified/i)
      end
    end
  end

  describe "end-to-end activation, synthetic data, idempotency, isolation, and DB integrity" do
    it "enables every ready demo switch, respects W4GoLiveGates, seeds every feature, stays idempotent across completed reviews, isolates tenants under RLS, and passes DatabaseIntegrity.verify!" do
      expect(RlsContextGuard.mode).to eq("raise")
      allow(PayrollBusinessClock).to receive(:today).and_return(Date.new(2026, 12, 3))
      kitchen, catering, market = seed_and_convert_harbor_finch!(include_lifecycle: true)
      client_manager = create_demo_client_manager!(kitchen)

      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with(AssistedW4ProxyIp::SECRET_ENV).and_return(nil)
      allow(ENV).to receive(:[]).with("REQUIRE_MFA").and_return("false")

      expected_without_proxy = described_class.ordered_demo_switch_keys - [ W4AssistedSigning::SWITCH_KEY ]
      result = described_class.new(company: kitchen, actor: admin).call

      expect(result.switches_enabled).to eq(expected_without_proxy)
      expect(result.switches_enabled).to include(ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, ModuleSwitch::FIRM_OPS_KEY)
      expect(result.switches_already_on).to be_empty
      expect(result.switches_left_off.keys).to match_array(%w[
        hr.final_pay_proof
        hr.pto_handoff
        hr.w4_assisted_signing
        payroll.remittance_tax_dates
        payroll.remittance_client_view
        payroll.remittance_queue
        payroll.register_import
        timekeeping.phone_clock
        payroll.loan_deduction_schedules
        company.website.publishing
        payroll.certified_payroll
        timekeeping.cutoff_controls
        timekeeping.clock_rules
        timekeeping.final_pay_rehearsal
      ])
      expect(result.switches_left_off.fetch("timekeeping.phone_clock"))
        .to eq(described_class::RESERVED_SWITCH_REASONS.fetch("timekeeping.phone_clock"))
      expect(result.switches_left_off.fetch("hr.w4_assisted_signing")).to include("assisted_proxy", "w4_assisted_proxy_unavailable")
      expect(result.w4_ceremonies_created.map { |entry| entry[:kind] }).to contain_exactly("self_service", "assisted_in_person")
      expect(result.w9_ceremony_skipped_reason).to include("global")
      expect(result.employee_w4_requests_status).to include(status: "left_off")

      self_service_gates = result.w4_go_live_gates.fetch(W4GoLiveGates::SELF_SERVICE).index_by { |c| c[:key] }
      expect(self_service_gates.transform_values { |c| c[:status] }).to eq(
        "w4_digital" => "passed",
        "drt_answer" => "passed",
        "counsel_text" => "passed",
        "w4_mfa" => "failed"
      )
      expect(self_service_gates.fetch("counsel_text")[:detail]).to include("self-service-2026-demo-draft-v1")
      expect(self_service_gates.fetch("w4_mfa")[:code]).to eq("w4_mfa_not_enforced")

      assisted_gates = result.w4_go_live_gates.fetch(W4GoLiveGates::ASSISTED).index_by { |c| c[:key] }
      expect(assisted_gates.transform_values { |c| c[:status] }).to eq(
        "w4_digital" => "passed",
        "drt_answer" => "passed",
        "counsel_assisted_text" => "passed",
        "lock_in_guard" => "passed",
        "assisted_proxy" => "failed"
      )
      expect(assisted_gates.fetch("counsel_assisted_text")[:detail]).to include("assisted-in-person-2026-demo-draft-v1")
      expect(assisted_gates.fetch("assisted_proxy")[:code]).to eq("w4_assisted_proxy_unavailable")

      TenantScope.with_company(kitchen.id) do
        # 1. Switches on/off, parent-before-child ID order, and per-switch audit evidence.
        switches = CompanyModuleSwitch.where(company: kitchen).open.order(:id).to_a
        expect(switches.map(&:key)).to eq(expected_without_proxy)
        (described_class::RESERVED_SWITCH_REASONS.keys + [ W4AssistedSigning::SWITCH_KEY ]).each do |off_key|
          expect(ModuleSwitch.on?(kitchen, off_key)).to be(false)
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

        # 2. Company-scoped W-4 draft ceremonies pass BOTH self-service and assisted validators (no global W-9 row created).
        ceremonies = W4CeremonyVersion.where(company_id: kitchen.id).index_by(&:ceremony_kind)
        expect(ceremonies.keys).to contain_exactly("self_service", "assisted_in_person")
        ceremonies.each_value do |ceremony|
          expect(ceremony.status).to eq("draft")
          expect(ceremony.approved_at).to be_nil
          expect(ceremony.approval_reference).to be_nil
          expect(ceremony.text).to include("DEMO — draft wording, not counsel-approved")
          expect(ceremony.text).to start_with(W4FormEdition.fetch(2026).jurat)
        end
        expect(W4GoLiveGates.for(kitchen).ceremony_for(W4GoLiveGates::ASSISTED)).to eq(ceremonies.fetch("assisted_in_person"))

        link = instance_double(EmployeeAccountLink, employee: kitchen.employees.where.not(employment_type: "contractor").first, company: kitchen)
        self_service = W4EmployeeSigning.new(link: link, user: admin, claims: {})
        expect(self_service.send(:ensure_ceremony!, kitchen)).to eq(ceremonies.fetch("self_service"))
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
        expect(paper_election.w4_source_reference).to eq(described_class::DEMO_PAPER_W4_SOURCE_REFERENCE)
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

        # 13. Remittance estimates + wage delivery attestation + applied recorded settlement.
        settlement = RemittanceSettlement.find(result.seeded_items[:remittance_settlement_id])
        attestation = WageDeliveryAttestation.find(result.seeded_items[:wage_delivery_attestation_id])
        expect(settlement.authority).to eq(PayrollLiabilityPostingService::GUAM_DRT)
        expect(settlement.applications.active).to exist
        expect(settlement.unapplied_amount).to eq(0)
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

      # 15. Complete the seeded pending W-4 review, then rerun to verify full idempotency (no recreation!).
      TenantScope.with_company(kitchen.id) do
        pending_w4 = EmployeeChangeRequest.find(result.seeded_items[:pending_w4_review_id])
        pending_w4.reject!(actor: admin, invalid_reason: "other", review_notes: "Demo walkthrough completed")
        expect(pending_w4.reload).to be_rejected
      end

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
      expect(rerun.switches_already_on).to eq(expected_without_proxy)
      expect(rerun.w4_ceremonies_created).to be_empty
      expect(rerun.notes.join(" ")).to include("Preserved completed pending W-4 review fixture")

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

      # 16. Once ASSISTED_W4_PROXY_SIGNING_SECRET is configured, all 13 switches activate across Kitchen, Catering, and Market.
      allow(ENV).to receive(:[]).with(AssistedW4ProxyIp::SECRET_ENV).and_return("test-proxy-secret")
      all_results = described_class.enable_all_harbor_finch!(organization: organization, actor: admin)
      expect(all_results.map { |r| r.company.id }).to contain_exactly(kitchen.id, catering.id, market.id)

      kitchen_with_proxy = all_results.find { |r| r.company.id == kitchen.id }
      expect(kitchen_with_proxy.switches_enabled).to eq([ W4AssistedSigning::SWITCH_KEY ])
      expect(kitchen_with_proxy.switches_already_on).to eq(expected_without_proxy)
      expect(kitchen_with_proxy.w4_go_live_gates.fetch(W4GoLiveGates::ASSISTED).all? { |c| c[:status] == "passed" }).to be(true)

      catering_result = all_results.find { |r| r.company.id == catering.id }
      expect(catering_result.switches_enabled).to eq(described_class.ordered_demo_switch_keys)
      expect(catering_result.seeded_items[:remittance_settlement_id]).to be_present
      expect(catering_result.seeded_items[:lock_in_letter_id]).to be_present
      expect(catering_result.seeded_items[:paper_w4_upload_id]).to be_present
      expect(catering_result.seeded_items[:w9_contractor_id]).to be_present
      # Catering has no distinct second user assigned in this test, so pending review is skipped cleanly (never attributed to admin).
      expect(catering_result.seeded_items[:pending_w4_review_id]).to be_nil
      expect(catering_result.notes.join(" ")).to include("no eligible distinct submitter")

      market_result = all_results.find { |r| r.company.id == market.id }
      expect(market_result.switches_enabled).to eq(described_class.ordered_demo_switch_keys - ModuleSwitch::NEW_SHAPE_DEMO_ONLY_KEYS)
      expect(market_result.switches_left_off.fetch(ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY)).to include("new-shape demo")
      expect(market_result.seeded_items[:remittance_settlement_id]).to be_nil
      expect(market_result.notes.join(" ")).to include("Legacy demo shape")

      # 17. DatabaseIntegrity.verify! passes under RLS raise mode.
      TenantScope.as_system(reason: "Verify database integrity after demo feature enablement") do
        expect(DatabaseIntegrity.verify!).to be(true)
      end

      # 18. Cross-tenant isolation verified under the enforced NOBYPASSRLS runtime role (`payroll_app`).
      connection.execute("SET CONSTRAINTS ALL IMMEDIATE")
      enforce_as_runtime_role!
      TenantScope.with_company(live_company.id) do
        expect(CompanyModuleSwitch.count).to eq(0)
        expect(W4CeremonyVersion.count).to eq(0)
        expect(CompanyPolicy.count).to eq(0)
        expect(CompanyCredentialType.count).to eq(0)
        expect(EmployeeSignedFormUpload.count).to eq(0)
        expect(EmployeeWithholdingLetter.count).to eq(0)
        expect(RemittanceSettlement.count).to eq(0)
      end
      TenantScope.with_company(kitchen.id) do
        expect(CompanyModuleSwitch.count).to eq(described_class.ordered_demo_switch_keys.size)
        expect(W4CeremonyVersion.count).to eq(2)
      end
    end
  end

  describe "W-4 ceremony rollover and preexisting draft handling" do
    it "upgrades demos with preexisting built-in drafts to labeled drafts and rolls over cleanly to 2027 on Jan 1, 2027" do
      allow(PayrollBusinessClock).to receive(:today).and_return(Date.new(2026, 12, 15))
      demo = create_minimal_demo_company!(name: "Rollover Demo Co", fixture_key: "rollover-demo")
      employee = TenantScope.with_company(demo.id) { create(:employee, company: demo, status: "active") }

      # Preexisting unlabeled built-in drafts (as if demo signing already ran before EnableFeatures).
      TenantScope.with_company(demo.id) do
        W4CeremonyVersion.create!(
          company: demo, ceremony_kind: "self_service",
          version: W4EmployeeSigning::DRAFT_VERSION, status: "draft", text: W4EmployeeSigning::DRAFT_TEXT
        )
        W4CeremonyVersion.create!(
          company: demo, ceremony_kind: "assisted_in_person",
          version: W4AssistedSigning::DRAFT_VERSION, status: "draft", text: W4AssistedSigning::DRAFT_TEXT
        )
      end

      result = described_class.new(company: demo, actor: admin).call
      expect(result.w4_ceremonies_created.map { |entry| entry[:version] }).to contain_exactly(
        "self-service-2026-demo-draft-v1",
        "assisted-in-person-2026-demo-draft-v1"
      )

      TenantScope.with_company(demo.id) do
        link = instance_double(EmployeeAccountLink, employee: employee, company: demo)
        self_service = W4EmployeeSigning.new(link: link, user: admin, claims: {})

        # Both signing paths now resolve the demo-labeled 2026 drafts over the older unlabeled built-in drafts.
        ss_2026 = self_service.send(:ensure_ceremony!, demo)
        as_2026 = W4GoLiveGates.for(demo).ceremony_for(W4GoLiveGates::ASSISTED)
        expect(ss_2026.version).to eq("self-service-2026-demo-draft-v1")
        expect(ss_2026.text).to include(W4CeremonyVersion::DEMO_DRAFT_LABEL)
        expect(as_2026.version).to eq("assisted-in-person-2026-demo-draft-v1")
        expect(as_2026.text).to include(W4CeremonyVersion::DEMO_DRAFT_LABEL)

        # Simulate Jan 1, 2027 before IRS 2027 edition is registered: offered_on is empty,
        # so both signing paths refuse cleanly and ensure_demo_draft! skips without crashing.
        allow(PayrollBusinessClock).to receive(:today).and_return(Date.new(2027, 1, 1))
        expect(W4FormEdition.offered_on(Date.new(2027, 1, 1))).to be_empty
        expect(W4CeremonyVersion.ensure_demo_draft!(company: demo, kind: "self_service", date: Date.new(2027, 1, 1))).to eq([ nil, false ])
        expect { self_service.send(:ensure_ceremony!, demo, create_demo_draft: true) }.to raise_error(W4EmployeeSigning::Error)
        expect { W4AssistedSigning.ensure_ceremony!(demo, create_demo_draft: true) }.to raise_error(W4AssistedSigning::Error)

        # Once 2027 edition is registered in W4FormEdition.offered_on, both signing paths
        # automatically roll over to immutable 2027 demo-labeled drafts!
        edition_2027 = W4FormEdition::Edition.new(
          year: 2027,
          available_on: Date.new(2027, 1, 1),
          exempt_renewal_deadline: Date.new(2028, 2, 15),
          step3_child_amount: BigDecimal("2200"),
          page_count: 5,
          source_url: "https://www.irs.gov/pub/irs-pdf/fw4.pdf",
          jurat: "Under penalties of perjury, I declare that this 2027 certificate is true, correct, and complete."
        )
        allow(W4FormEdition).to receive(:offered_on).and_return([ edition_2027 ])

        ss_2027 = self_service.send(:ensure_ceremony!, demo, create_demo_draft: true)
        as_2027 = W4AssistedSigning.ensure_ceremony!(demo, create_demo_draft: true)

        expect(ss_2027.version).to eq("self-service-2027-demo-draft-v1")
        expect(ss_2027.text).to start_with(edition_2027.jurat)
        expect(ss_2027.text).to include(W4CeremonyVersion::DEMO_DRAFT_LABEL)

        expect(as_2027.version).to eq("assisted-in-person-2027-demo-draft-v1")
        expect(as_2027.text).to start_with(edition_2027.jurat)
        expect(as_2027.text).to include(W4CeremonyVersion::DEMO_DRAFT_LABEL)

        # Old immutable 2026 rows stay preserved, and rerunning ensure_demo_draft! in 2027 is idempotent.
        expect(W4CeremonyVersion.where(company_id: demo.id, version: "self-service-2026-demo-draft-v1")).to exist
        ceremony, created = W4CeremonyVersion.ensure_demo_draft!(company: demo, kind: "self_service", date: Date.new(2027, 1, 1))
        expect(created).to be(false)
        expect(ceremony.id).to eq(ss_2027.id)

        # Duplicate race recovery works for both Rails 8.1 RecordInvalid (value: present) and a real PG UniqueViolation
        # inside an open transaction (proving the savepoint rolls back cleanly before re-querying).
        recovered_invalid = W4CeremonyVersion.send(
          :find_or_create_draft!,
          company: demo, kind: "self_service", version: ss_2027.version, text: ss_2027.text, date: Date.new(2027, 1, 1)
        )
        expect(recovered_invalid).to eq(ss_2027)

        allow_any_instance_of(ActiveRecord::Validations::UniquenessValidator).to receive(:validate_each)
        # Wrap in an explicit joinable transaction (requires_new: true, joinable: true) so removing
        # requires_new: true inside find_or_create_draft! would abort this transaction with PG::InFailedSqlTransaction.
        recovered_unique = W4CeremonyVersion.transaction(requires_new: true, joinable: true) do
          W4CeremonyVersion.send(
            :find_or_create_draft!,
            company: demo, kind: "self_service", version: ss_2027.version, text: ss_2027.text, date: Date.new(2027, 1, 1)
          )
        end
        expect(recovered_unique).to eq(ss_2027)
      end
    end

    it "never creates ceremony rows on W4GoLiveGates reads and turns on employee_portal.features.w4_requests only when all gates pass" do
      demo = create_minimal_demo_company!(name: "W4 Portal Gate Demo", fixture_key: "w4-portal-gate-demo")
      TenantScope.with_company(demo.id) do
        demo.update!(subdomain_slug: "w4-portal-demo")
        create(:employee, company: demo, status: "active")
        # Pure read via W4GoLiveGates must never create a ceremony row.
        expect do
          gates = W4GoLiveGates.for(demo).as_json
          expect(gates.fetch(W4GoLiveGates::SELF_SERVICE).find { |c| c[:key] == "counsel_text" }[:status]).to eq("passed")
          expect(gates.fetch(W4GoLiveGates::ASSISTED).find { |c| c[:key] == "counsel_assisted_text" }[:status]).to eq("passed")
        end.not_to change(W4CeremonyVersion, :count)

        # Turn on employee_portal_enabled + tax_forms so only W-4 self-service gates decide w4_requests.
        demo.client_operating_profiles.create!(
          effective_on: PayrollBusinessClock.today - 1.day,
          version: 1,
          offering: "payroll_service",
          hours_source: "manual",
          employee_portal_enabled: true,
          options: { "employee_portal" => { "features" => { "tax_forms" => true } } }
        )
        [ EmployeeAppSwitch::MASTER, EmployeeAppSwitch::TAX_FORMS ].each do |part|
          EmployeeAppActivation.activate!(company: demo, part: part, actor: admin, checks: [])
        end
      end

      with_env("REQUIRE_MFA" => "false") do
        first_run = described_class.new(company: demo, actor: admin).call
        expect(first_run.employee_w4_requests_status[:status]).to eq("left_off")
        expect(first_run.employee_w4_requests_status[:reason]).to include("w4_mfa_not_enforced")
        TenantScope.with_company(demo.id) do
          expect(EmployeeAppSwitch.switched_on_values(demo).fetch(EmployeeAppSwitch::W4_REQUESTS)).to be(false)
        end
      end

      # When REQUIRE_MFA=true and EmployeeAppSwitch::Readiness platform checks pass,
      # an org_admin activates w4_requests (while a legacy admin stays refused without bypassing EmployeeAppSwitch.allowed?).
      allow_any_instance_of(EmployeeAppSwitch::Readiness).to receive(:platform_checks).and_return([])
      org_admin = create(:user, company: live_company, organization: organization, role: "org_admin")

      with_env("REQUIRE_MFA" => "true") do
        non_org_admin_run = described_class.new(company: demo, actor: admin).call
        expect(non_org_admin_run.employee_w4_requests_status[:status]).to eq("left_off")
        expect(non_org_admin_run.employee_w4_requests_status[:reason]).to include("org_admin")

        second_run = described_class.new(company: demo, actor: org_admin).call
        expect(second_run.employee_w4_requests_status[:status]).to eq("enabled"), second_run.employee_w4_requests_status.inspect
        expect(second_run.w4_go_live_gates.fetch(W4GoLiveGates::SELF_SERVICE).all? { |c| c[:status] == "passed" }).to be(true)
        TenantScope.with_company(demo.id) do
          expect(EmployeeAppSwitch.switched_on_values(demo).fetch(EmployeeAppSwitch::W4_REQUESTS)).to be(true)
          activation = EmployeeAppActivation.open.find_by!(company: demo, part: EmployeeAppSwitch::W4_REQUESTS)
          expect(activation.checks).to include({ "key" => "w4_mfa", "status" => "passed" })
          audit = AuditLog.where(company_id: demo.id, action: EmployeeAppSwitch::AUDIT_ACTION).order(:id).last
          expect(audit.metadata).to include("demo_setup" => true, "second_factor_waived_for_demo" => true)
        end

        third_run = described_class.new(company: demo, actor: org_admin).call
        expect(third_run.employee_w4_requests_status[:status]).to eq("already_on")
      end
    end

    it "fails closed on occupied draft versions, future-dated approvals, stale in-memory live companies, and mismatched overlapping editions" do
      # 1. Occupied planned version (wrong kind or invalid text) blocks readiness and creation alike.
      conflict_demo = create_minimal_demo_company!(name: "Version Conflict Demo", fixture_key: "version-conflict-demo")
      TenantScope.with_company(conflict_demo.id) do
        W4CeremonyVersion.create!(
          company: conflict_demo,
          ceremony_kind: "assisted_in_person",
          version: W4EmployeeSigning::DRAFT_VERSION,
          status: "draft",
          text: "Wrong-kind row occupying self-service built-in draft version"
        )

        readiness = W4CeremonyVersion.readiness_for(company: conflict_demo, kind: "self_service")
        expect(readiness.ready).to be(false)
        expect(readiness.status).to eq(:version_conflict)
        expect(W4GoLiveGates.for(conflict_demo).checks_for(W4GoLiveGates::SELF_SERVICE).find { |c| c.key == "counsel_text" }.status).to eq("failed")
        expect(W4CeremonyVersion.resolve_for(company: conflict_demo, kind: "self_service", create_demo_draft: true)).to be_nil
      end

      # 2. Future-dated approval on a demo company fails closed (never falls back to draft).
      future_demo = create_minimal_demo_company!(name: "Future Approval Demo", fixture_key: "future-approval-demo")
      TenantScope.with_company(future_demo.id) do
        future_row = W4CeremonyVersion.create!(
          company: future_demo,
          ceremony_kind: "self_service",
          version: "approved-future-v1",
          status: "approved",
          approved_at: 2.days.from_now,
          approval_reference: "Future counsel approval",
          text: W4EmployeeSigning::DRAFT_TEXT
        )

        readiness = W4CeremonyVersion.readiness_for(company: future_demo, kind: "self_service")
        expect(readiness.ready).to be(false)
        expect(readiness.status).to eq(:future_approved)
        expect(W4GoLiveGates.for(future_demo).checks_for(W4GoLiveGates::SELF_SERVICE).find { |c| c.key == "counsel_text" }.status).to eq("failed")
        expect(W4CeremonyVersion.resolve_for(company: future_demo, kind: "self_service", create_demo_draft: true)).to be_nil
        expect(W4CeremonyVersion.ensure_demo_draft!(company: future_demo, kind: "self_service")).to eq([ future_row, false ])
        expect(W4CeremonyVersion.where(company_id: future_demo.id, status: "draft")).to be_empty
      end

      # 3. Stale/mutated in-memory live company is rechecked under lock and cannot create a draft.
      stale_live = Company.find(live_company.id)
      stale_live.demo = true
      TenantScope.with_company(live_company.id) do
        expect(W4CeremonyVersion.resolve_for(company: stale_live, kind: "self_service", create_demo_draft: true)).to be_nil
        expect(W4CeremonyVersion.where(company_id: live_company.id)).to be_empty
      end

      # 4. Two simultaneously offered editions with different jurats validate and resolve the exact edition.
      overlap_demo = create_minimal_demo_company!(name: "Overlap Edition Demo", fixture_key: "overlap-edition-demo")
      allow(PayrollBusinessClock).to receive(:today).and_return(Date.new(2026, 12, 15))
      edition_2026 = W4FormEdition.fetch(2026)
      edition_2027 = W4FormEdition::Edition.new(
        year: 2027,
        available_on: Date.new(2026, 12, 1),
        exempt_renewal_deadline: Date.new(2028, 2, 15),
        step3_child_amount: BigDecimal("2200"),
        page_count: 5,
        source_url: "https://www.irs.gov/pub/irs-pdf/fw4.pdf",
        jurat: "Under penalties of perjury, I declare that this 2027 certificate has an updated jurat."
      )
      allow(W4FormEdition).to receive(:offered_on).and_return([ edition_2026, edition_2027 ])

      TenantScope.with_company(overlap_demo.id) do
        ceremony_2026 = W4GoLiveGates.for(overlap_demo).ceremony_for(W4GoLiveGates::SELF_SERVICE, create_demo_draft: true, edition: edition_2026)
        ceremony_2027 = W4GoLiveGates.for(overlap_demo).ceremony_for(W4GoLiveGates::SELF_SERVICE, create_demo_draft: true, edition: edition_2027)
        expect(ceremony_2026.version).to eq("self-service-2026-12-draft")
        expect(ceremony_2026.text).to start_with(edition_2026.jurat)
        expect(ceremony_2027.version).to eq("self-service-2027-draft-v1")
        expect(ceremony_2027.text).to start_with(edition_2027.jurat)
        expect(W4CeremonyVersion.usable?(ceremony_2026, edition: edition_2027)).to be(false)
        expect(W4CeremonyVersion.usable?(ceremony_2027, edition: edition_2026)).to be(false)
      end

      # When 2026's planned draft version is occupied by a conflicting row during an overlap,
      # the edition-agnostic runtime gate still passes for the usable 2027 edition.
      overlap_conflict_demo = create_minimal_demo_company!(name: "Overlap Conflict Demo", fixture_key: "overlap-conflict-demo")
      TenantScope.with_company(overlap_conflict_demo.id) do
        W4CeremonyVersion.create!(
          company: overlap_conflict_demo,
          ceremony_kind: "assisted_in_person",
          version: W4EmployeeSigning::DRAFT_VERSION,
          status: "draft",
          text: "Conflicting row occupying 2026 self-service version"
        )
        gate_check = W4GoLiveGates.for(overlap_conflict_demo).checks_for(W4GoLiveGates::SELF_SERVICE).find { |c| c.key == "counsel_text" }
        expect(gate_check.status).to eq("passed")
        expect(gate_check.detail).to include("self-service-2027-draft-v1")
        ceremony_2027 = W4GoLiveGates.for(overlap_conflict_demo).ceremony_for(W4GoLiveGates::SELF_SERVICE, create_demo_draft: true, edition: edition_2027)
        expect(ceremony_2027.version).to eq("self-service-2027-draft-v1")
        expect(ceremony_2027.text).to start_with(edition_2027.jurat)
      end

      TenantScope.with_company(live_company.id) do
        W4CeremonyVersion.create!(
          company: live_company,
          ceremony_kind: "self_service",
          version: "live-2026-approved",
          status: "approved",
          approved_at: 1.day.ago,
          approval_reference: "Counsel 2026",
          text: W4EmployeeSigning::DRAFT_TEXT
        )
        expect(W4GoLiveGates.for(live_company).ceremony_for(W4GoLiveGates::SELF_SERVICE, edition: edition_2026)).to be_present
        expect(W4GoLiveGates.for(live_company).ceremony_for(W4GoLiveGates::SELF_SERVICE, edition: edition_2027)).to be_nil
      end
    end
  end

  describe "partial-state and fixture conflict resilience" do
    it "preserves an existing manual pay schedule, archived credential type, and archived confidentiality policy without aborting" do
      demo = create_minimal_demo_company!(name: "Edited Demo Co", fixture_key: "edited-demo")
      TenantScope.with_company(demo.id) do
        create(:employee, company: demo, status: "active")
        create(:employee, company: demo, status: "active")

        CompanyPaySchedule.create!(
          company: demo,
          frequency: "biweekly",
          period_rule: "manual",
          pay_date_rule: "manual",
          timezone: "Pacific/Guam",
          source: "legacy_system_default",
          confirmation_status: "needs_confirmation",
          effective_on: Date.new(2026, 1, 1)
        )
        CompanyCredentialType.create!(
          company: demo,
          name: described_class::DEMO_HEALTH_CERT_NAME,
          category: "health_certificate",
          owner_party: "client",
          applies_to: { "scope" => "all_active" },
          reminder_days: [ 30 ],
          status: "archived",
          archived_at: 1.day.ago,
          archived_by: admin
        )
        policy, = CompanyPolicies::Manager.create_with_initial_version!(
          company: demo,
          actor: admin,
          policy_attrs: { title: described_class::DEMO_CONFIDENTIALITY_TITLE, owner_party: "cornerstone", audience_rule: { "scope" => "all_active" }, ack_due_days: 14 },
          version_attrs: { version_label: "2026.1", effective_on: Date.new(2026, 1, 1), summary: "Archived policy", master_copy_location: "File" }
        )
        policy.update!(status: "archived", archived_at: 1.day.ago, archived_by: admin)
      end

      result = described_class.new(company: demo, actor: admin).call
      expect(result.switches_enabled).not_to include(RemittanceEstimateReadiness::KEY)
      expect(result.switches_left_off).to have_key(RemittanceEstimateReadiness::KEY)
      expect(result.switches_enabled).to include("hr.checklists", "hr.policies", "hr.credentials", "hr.w4_digital")
      expect(result.notes.join("\n")).to include("preserved existing pay schedule")
      expect(result.notes.join("\n")).to include("is archived and was preserved")
      expect(result.seeded_items[:expiring_credential_id]).to be_nil

      TenantScope.with_company(demo.id) do
        expect(CompanyPaySchedule.where(company: demo).count).to eq(1)
        expect(CompanyCredentialType.where(company: demo, name: described_class::DEMO_HEALTH_CERT_NAME).sole.status).to eq("archived")
        expect(PolicyAcknowledgment.where(company: demo)).to be_empty
      end
    end

    it "never attaches synthetic scans to existing non-fixture paper W-4s and handles lock-in rejection gracefully" do
      demo = create_minimal_demo_company!(name: "LockIn Paper Demo", fixture_key: "lockin-paper-demo")
      worker = nil
      prior_paper = nil
      TenantScope.with_company(demo.id) do
        worker = create(:employee, company: demo, status: "active", hire_date: Date.new(2026, 1, 5))
        prior_paper = EmployeeW4Election.create!(
          company: demo,
          employee: worker,
          effective_on: Date.new(2026, 2, 1),
          received_on: Date.new(2026, 1, 20),
          w4_signed_on: Date.new(2026, 1, 19),
          w4_form_version: 2026,
          filing_status: "single",
          allowances: 0,
          additional_withholding: 100,
          source: "paper",
          receipt_method: "paper",
          w4_source_reference: "Client office: Existing real walkthrough binder",
          reason: "Preexisting non-fixture paper W-4"
        )
        # Active IRS lock-in effective before today so new lower-withholding / exempt paper W-4 is rejected.
        EmployeeWithholdingLetter.create!(
          company: demo,
          employee: worker,
          recorded_by: admin,
          agency: "irs",
          letter_type: "lock_in",
          letter_date: Date.new(2026, 1, 10),
          received_on: Date.new(2026, 1, 12),
          begin_on: Date.new(2026, 3, 1),
          effective_on: Date.new(2026, 3, 1),
          filing_status: "single",
          adjustments: { "w4_step2_multiple_jobs" => true, "w4_dependent_credit" => "0.0", "w4_step4a_other_income" => "0.0", "w4_step4b_deductions" => "0.0", "additional_withholding" => "150.0" },
          reference: "PRIOR-2800C-26",
          outcome: "election_appended"
        )
      end

      result = described_class.new(company: demo, actor: admin).call
      expect(result.seeded_items[:paper_w4_upload_id]).to be_nil
      expect(result.seeded_items[:pending_w4_review_id]).to be_nil
      expect(result.notes.join("\n")).to include("blocked by an active withholding lock-in")

      TenantScope.with_company(demo.id) do
        expect(EmployeeSignedFormUpload.where(employee_w4_election_id: prior_paper.id)).to be_empty
        # Pre-checking lock-in guard creates zero rejected EmployeeChangeRequest rows even across reruns.
        expect(EmployeeChangeRequest.w4.where(company: demo)).to be_empty
      end

      # Rerunning with a distinct submitter also refuses to seed an unapprovable pending W-4 under the lock-in.
      create_demo_client_manager!(demo, email: "lockin-mgr@harborfinch-demo.example")
      rerun = described_class.new(company: demo, actor: admin).call
      expect(rerun.seeded_items[:pending_w4_review_id]).to be_nil
      expect(rerun.notes.join("\n")).to include("does not satisfy an active withholding lock-in letter")
      TenantScope.with_company(demo.id) do
        expect(EmployeeChangeRequest.w4.where(company: demo)).to be_empty
      end
    end

    it "preserves a closed historical pay schedule at the fixture anchor date without colliding on effective_on" do
      demo = create_minimal_demo_company!(name: "Historical Schedule Demo", fixture_key: "historical-schedule-demo")
      TenantScope.with_company(demo.id) do
        create(:employee, company: demo, status: "active")
        CompanyPaySchedule.create!(
          company: demo,
          frequency: "biweekly",
          period_rule: "manual",
          pay_date_rule: "manual",
          timezone: "Pacific/Guam",
          source: "legacy_system_default",
          confirmation_status: "needs_confirmation",
          effective_on: DemoCompany::Roster::CALENDAR_ANCHOR,
          ends_on: DemoCompany::Roster::CALENDAR_ANCHOR + 30.days
        )
      end

      result = described_class.new(company: demo, actor: admin).call
      expect(result.switches_left_off).to have_key(RemittanceEstimateReadiness::KEY)
      expect(result.notes.join("\n")).to include("preserved existing pay schedule")
      TenantScope.with_company(demo.id) do
        expect(CompanyPaySchedule.where(company: demo).count).to eq(1)
      end
    end

    it "separates lock-in and exempt personas on a 2-worker roster even when only 1 worker has a prior W-4" do
      demo = create_minimal_demo_company!(name: "Sparse Demo Co", fixture_key: "sparse-demo")
      emp_with_w4 = nil
      emp_without_w4 = nil
      TenantScope.with_company(demo.id) do
        emp_with_w4 = create(:employee, company: demo, status: "active", hire_date: Date.new(2026, 1, 5))
        emp_without_w4 = create(:employee, company: demo, status: "active", hire_date: Date.new(2026, 1, 5))
        EmployeeW4Election.create!(
          company: demo,
          employee: emp_with_w4,
          effective_on: Date.new(2026, 1, 5),
          received_on: Date.new(2026, 1, 5),
          w4_signed_on: Date.new(2026, 1, 4),
          w4_form_version: 2026,
          filing_status: "married",
          allowances: 0,
          source: "staff",
          receipt_method: "paper",
          reason: "Initial W-4"
        )
      end

      result = described_class.new(company: demo, actor: admin).call
      TenantScope.with_company(demo.id) do
        letter = EmployeeWithholdingLetter.find(result.seeded_items[:lock_in_letter_id])
        exempt = EmployeeW4Election.find(result.seeded_items[:exempt_w4_election_id])
        expect(letter.employee_id).to eq(emp_with_w4.id)
        expect(exempt.employee_id).to eq(emp_without_w4.id)
        expect(letter.comparison_grid["points"]).to be_present
        expect(W4ExemptRenewalListService.new(company: demo).call[:counts][:renewal_required]).to be >= 1
      end
    end

    it "skips a committed period with an existing DRT reservation and selects a clean committed period for remittance seeding" do
      kitchen, = seed_and_convert_harbor_finch!(include_lifecycle: false)

      latest_period = nil
      TenantScope.with_company(kitchen.id) do
        latest_period = kitchen.pay_periods.reportable_committed.order(pay_date: :desc, id: :desc).first
        PayrollLiabilityPostingService.post!(pay_period: latest_period, actor: admin) unless latest_period.payroll_liability_postings.source_postings.exists?
        entry = kitchen.payroll_liability_entries
          .joins(:payroll_liability_posting)
          .merge(PayrollLiabilityPosting.source_postings.where(pay_period_id: latest_period.id))
          .find_by!(authority: PayrollLiabilityPostingService::GUAM_DRT, category: RemittanceSettlements::FitCheckStatus::FIT_CATEGORY)
        # Create an unpaid prepared reservation on the latest committed period.
        check = NonEmployeeCheck.create!(
          company: kitchen,
          pay_period: latest_period,
          created_by: admin,
          payable_to: "Treasurer of Guam",
          amount: entry.amount,
          check_type: "tax_deposit",
          payment_method: "check"
        )
        PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: check, entry_ids: [ entry.id ])
      end

      result = described_class.new(company: kitchen, actor: admin).call
      TenantScope.with_company(kitchen.id) do
        settlement = RemittanceSettlement.find(result.seeded_items[:remittance_settlement_id])
        allocated_period_ids = settlement.intended_allocation.map { |line| line.fetch("pay_period_id") }
        expect(allocated_period_ids).not_to include(latest_period.id)
        expect(settlement.applications.active).to exist
        expect(settlement.unapplied_amount).to eq(0)
      end
    end

    it "rolls back an unapplied synthetic remittance receipt across ModuleSwitch.with_open! and outer transaction" do
      kitchen, = seed_and_convert_harbor_finch!(include_lifecycle: false)

      # Simulate RecordRemittanceService persisting an unapplied settlement (e.g., review hold).
      allow_any_instance_of(RemittanceSettlements::RecordRemittanceService).to receive(:call) do |svc|
        company_arg = svc.instance_variable_get(:@company)
        actor_arg = svc.instance_variable_get(:@actor)
        evidence_arg = svc.instance_variable_get(:@evidence)
        switch = CompanyModuleSwitch.open.find_by!(company_id: company_arg.id, key: RemittanceSettlement::SWITCH_KEY)
        unapplied = RemittanceSettlement.create!(
          company: company_arg,
          module_switch: switch,
          recorded_by: actor_arg,
          authority: evidence_arg.fetch(:authority),
          payer: evidence_arg.fetch(:payer),
          payer_name: evidence_arg.fetch(:payer_name),
          method: evidence_arg.fetch(:method),
          reference: evidence_arg.fetch(:reference),
          evidence_kind: evidence_arg.fetch(:evidence_kind),
          settled_on: Date.iso8601(evidence_arg.fetch(:settled_on)),
          amount: BigDecimal(evidence_arg.fetch(:amount)),
          idempotency_key: evidence_arg.fetch(:idempotency_key),
          request_fingerprint: Digest::SHA256.hexdigest("unapplied-test"),
          intended_allocation: evidence_arg.fetch(:intended_allocation),
          review_message: "Simulated unapplied hold"
        )
        RemittanceSettlements::RecordRemittanceService::Result.new(unapplied, unapplied.review_message)
      end

      result = described_class.new(company: kitchen, actor: admin).call
      expect(result.seeded_items[:remittance_settlement_id]).to be_nil
      expect(result.seeded_items[:wage_delivery_attestation_id]).to be_nil
      expect(result.notes.join("\n")).to include("Rolled back synthetic DRT settlement")

      TenantScope.with_company(kitchen.id) do
        expect(RemittanceSettlement.where(company: kitchen)).to be_empty
        expect(PayrollLiabilityObligationDueDate.where(company: kitchen)).to be_empty
      end
    end

    it "preserves unrelated exempt elections (both single-worker combined and multi-worker paths) and unrelated lock-in letters without adopting or stacking fixtures" do
      # Case 1: Single-worker demo with an existing non-fixture exempt election (no lock-in) must preserve it without appending.
      single_demo = create_minimal_demo_company!(name: "Single Exempt Demo", fixture_key: "single-exempt-demo")
      single_worker = nil
      TenantScope.with_company(single_demo.id) do
        single_worker = create(:employee, company: single_demo, status: "active", hire_date: Date.new(2026, 1, 5))
        EmployeeW4Election.create!(
          company: single_demo, employee: single_worker, effective_on: Date.new(2026, 2, 1), received_on: Date.new(2026, 1, 20),
          w4_signed_on: Date.new(2026, 1, 19), w4_form_version: 2026, filing_status: "single", allowances: 0,
          withholding_exempt: true, exempt_tax_year: 2026, source: "paper", receipt_method: "paper",
          w4_source_reference: "Client office: Unrelated exempt binder", reason: "Unrelated exempt W-4"
        )
      end

      single_result = described_class.new(company: single_demo, actor: admin).call
      expect(single_result.seeded_items[:paper_w4_election_id]).to be_nil
      expect(single_result.seeded_items[:exempt_w4_election_id]).to be_nil
      expect(single_result.notes.join("\n")).to include("Preserved existing non-fixture exempt W-4 election")
      TenantScope.with_company(single_demo.id) do
        expect(single_worker.employee_w4_elections.where(withholding_exempt: true).count).to eq(1)
      end

      # Case 2: Multi-worker demo where every worker has an unrelated lock-in letter preserves them without stacking DEMO_LOCK_IN_REFERENCE,
      # and an exempt worker assigned to @exempt_employee preserves their unrelated exempt election without adopting it.
      demo = create_minimal_demo_company!(name: "Unrelated W4 Demo", fixture_key: "unrelated-w4-demo")
      worker_b = nil
      worker_b_exempt = nil
      TenantScope.with_company(demo.id) do
        worker_a = create(:employee, company: demo, status: "active", hire_date: Date.new(2026, 1, 5))
        worker_b = create(:employee, company: demo, status: "active", hire_date: Date.new(2026, 1, 5))

        EmployeeW4Election.create!(
          company: demo, employee: worker_a, effective_on: Date.new(2026, 1, 5), received_on: Date.new(2026, 1, 5),
          w4_signed_on: Date.new(2026, 1, 4), w4_form_version: 2026, filing_status: "married", allowances: 0,
          source: "staff", receipt_method: "paper", reason: "Non-exempt W-4 on worker A"
        )
        worker_b_exempt = EmployeeW4Election.create!(
          company: demo, employee: worker_b, effective_on: Date.new(2026, 2, 1), received_on: Date.new(2026, 1, 20),
          w4_signed_on: Date.new(2026, 1, 19), w4_form_version: 2026, filing_status: "single", allowances: 0,
          withholding_exempt: true, exempt_tax_year: 2026, source: "paper", receipt_method: "paper",
          w4_source_reference: "Client office: Unrelated exempt binder B", reason: "Unrelated exempt W-4"
        )
        EmployeeWithholdingLetter.create!(
          company: demo, employee: worker_a, recorded_by: admin, agency: "irs", letter_type: "lock_in",
          letter_date: Date.new(2026, 1, 10), received_on: Date.new(2026, 1, 12),
          begin_on: Date.new(2026, 3, 1), effective_on: Date.new(2026, 3, 1), filing_status: "single",
          adjustments: { "w4_step2_multiple_jobs" => true, "w4_dependent_credit" => "0.0", "w4_step4a_other_income" => "0.0", "w4_step4b_deductions" => "0.0", "additional_withholding" => "100.0" },
          reference: "UNRELATED-2800C-26", outcome: "election_appended"
        )
        EmployeeWithholdingLetter.create!(
          company: demo, employee: worker_b, recorded_by: admin, agency: "irs", letter_type: "lock_in",
          letter_date: Date.new(2026, 1, 10), received_on: Date.new(2026, 1, 12),
          begin_on: Date.new(2026, 3, 1), effective_on: Date.new(2026, 3, 1), filing_status: "single",
          adjustments: { "w4_step2_multiple_jobs" => true, "w4_dependent_credit" => "0.0", "w4_step4a_other_income" => "0.0", "w4_step4b_deductions" => "0.0", "additional_withholding" => "100.0" },
          reference: "UNRELATED-2800C-27", outcome: "election_appended"
        )
      end

      result = described_class.new(company: demo, actor: admin).call
      expect(result.seeded_items[:lock_in_letter_id]).to be_nil
      expect(result.seeded_items[:exempt_w4_election_id]).to be_nil
      expect(result.notes.join("\n")).to include("Preserved existing non-fixture lock-in letter")
      expect(result.notes).to include(
        "Preserved existing non-fixture exempt W-4 election ##{worker_b_exempt.id} on " \
        "#{worker_b.full_name} (employee ##{worker_b.id}); skipped creating a demo exempt W-4."
      )

      TenantScope.with_company(demo.id) do
        expect(EmployeeWithholdingLetter.where(company: demo, reference: described_class::DEMO_LOCK_IN_REFERENCE)).to be_empty
      end
    end

    it "preserves an already-recorded I-9 first work day across new-hire, future-date, and prior-rehire paths" do
      demo = create_minimal_demo_company!(name: "I9 Preserve Demo", fixture_key: "i9-preserve-demo")
      business_today = Date.new(2026, 12, 3)
      future_first_work_day = Date.new(2026, 12, 8)
      prior_rehire_first_work_day = Date.new(2026, 12, 1)
      future_worker = nil
      rehired_worker = nil

      TenantScope.with_company(demo.id) do
        future_worker = create(:employee, company: demo, status: "active", hire_date: future_first_work_day)
        EmployeeI9Record.create!(
          company: demo,
          employee: future_worker,
          employment_span_start: future_first_work_day,
          first_work_day: future_first_work_day,
          form_choice: "new_form"
        )

        rehired_worker = create(:employee, company: demo, status: "active", hire_date: prior_rehire_first_work_day)
        EmployeeI9Record.create!(
          company: demo,
          employee: rehired_worker,
          employment_span_start: prior_rehire_first_work_day,
          first_work_day: prior_rehire_first_work_day,
          form_choice: "new_form"
        )
        EmployeeStatusEvent.create!(
          company: demo,
          employee: rehired_worker,
          actor: admin,
          event_type: "terminated",
          previous_status: "active",
          resulting_status: "terminated",
          source: "operator",
          effective_date: business_today - 1.day
        )
        EmployeeStatusEvent.create!(
          company: demo,
          employee: rehired_worker,
          actor: admin,
          event_type: "reactivated",
          previous_status: "terminated",
          resulting_status: "active",
          source: "operator",
          effective_date: business_today
        )
      end

      result = described_class.new(company: demo, actor: admin).call

      TenantScope.with_company(demo.id) do
        record = EmployeeI9Record.find(result.seeded_items[:i9_record_id])
        expect(record.first_work_day).to eq(future_first_work_day)
        expect(record.section1_completed_on).to eq(business_today)
        expect(record.section2_completed_on).to eq(business_today)
        section1_task = EmployeeHrTask.find_by!(company: demo, employee: future_worker, task_key: "i9_section_1")
        expect(section1_task.due_on).to eq(future_first_work_day)

        prior_record = EmployeeI9Record.find_by!(company: demo, employee: rehired_worker, employment_event_id: nil)
        expect(prior_record.first_work_day).to eq(prior_rehire_first_work_day)
        expect(prior_record.section1_completed_on).to eq(prior_rehire_first_work_day)
        expect(prior_record.section2_completed_on).to eq(business_today)
        prior_section1 = EmployeeHrTask.find_by!(
          company: demo,
          employee: rehired_worker,
          source_type: "employee_created",
          task_key: "i9_section_1"
        )
        expect(prior_section1.due_on).to eq(prior_rehire_first_work_day)
      end
    end

    it "only reuses an active contractor missing a W-9, creates the synthetic fixture otherwise, and never resets an existing contractor's W-9 status" do
      # Case 1: Only existing contractor already has w9_on_file=true -> leave untouched and create synthetic contractor.
      completed_demo = create_minimal_demo_company!(name: "W9 Complete Demo", fixture_key: "w9-complete-demo")
      completed_contractor = nil
      TenantScope.with_company(completed_demo.id) do
        create(:employee, company: completed_demo, status: "active")
        completed_contractor = create(:employee,
          company: completed_demo,
          employment_type: "contractor",
          contractor_type: "business",
          contractor_pay_type: "flat_fee",
          business_name: "Existing W9 Complete LLC",
          contractor_ein: "07-2026999",
          w9_on_file: true,
          status: "active")
      end

      result = described_class.new(company: completed_demo, actor: admin).call
      TenantScope.with_company(completed_demo.id) do
        expect(completed_contractor.reload.w9_on_file).to be(true)
        seeded = Employee.find(result.seeded_items[:w9_contractor_id])
        expect(seeded.id).not_to eq(completed_contractor.id)
        expect(seeded.contractor_ein).to eq(described_class::DEMO_CONTRACTOR_EIN)
        expect(seeded.w9_on_file).to be(false)

        # Completing the synthetic contractor's W-9 and rerunning still reuses it without resetting w9_on_file.
        seeded.update!(w9_on_file: true)
      end

      rerun = described_class.new(company: completed_demo, actor: admin).call
      TenantScope.with_company(completed_demo.id) do
        expect(rerun.seeded_items[:w9_contractor_id]).to eq(result.seeded_items[:w9_contractor_id])
        expect(Employee.find(rerun.seeded_items[:w9_contractor_id]).w9_on_file).to be(true)
        expect(Employee.where(company: completed_demo, employment_type: "contractor").count).to eq(2)
      end

      # Case 2: Active contractor with w9_on_file=false is reused without creating a synthetic duplicate.
      outstanding_demo = create_minimal_demo_company!(name: "W9 Outstanding Demo", fixture_key: "w9-outstanding-demo")
      outstanding_contractor = nil
      TenantScope.with_company(outstanding_demo.id) do
        create(:employee, company: outstanding_demo, status: "active")
        outstanding_contractor = create(:employee,
          company: outstanding_demo,
          employment_type: "contractor",
          contractor_type: "business",
          contractor_pay_type: "flat_fee",
          business_name: "Existing Needs W9 LLC",
          contractor_ein: "07-2026998",
          w9_on_file: false,
          status: "active")
      end

      outstanding_result = described_class.new(company: outstanding_demo, actor: admin).call
      TenantScope.with_company(outstanding_demo.id) do
        expect(outstanding_result.seeded_items[:w9_contractor_id]).to eq(outstanding_contractor.id)
        expect(Employee.where(company: outstanding_demo, employment_type: "contractor").count).to eq(1)
      end
    end

    it "attests the allocated pay period when reusing an older demo settlement outside the 12 newest committed periods" do
      kitchen, = seed_and_convert_harbor_finch!(include_lifecycle: false)

      first_run = described_class.new(company: kitchen, actor: admin).call
      allocated_period_id = nil
      newest_period = nil

      TenantScope.with_company(kitchen.id) do
        settlement = RemittanceSettlement.find(first_run.seeded_items[:remittance_settlement_id])
        allocated_period_id = settlement.intended_allocation.first.fetch("pay_period_id")

        # Add 13 newer committed periods after the settlement was seeded so the allocated period
        # falls outside the .limit(12) recent committed window on rerun.
        last_end = kitchen.pay_periods.maximum(:end_date)
        13.times do |idx|
          start_date = last_end + 1.day + (idx * 14).days
          end_date = start_date + 13.days
          newest_period = create(:pay_period,
            company: kitchen,
            start_date: start_date,
            end_date: end_date,
            pay_date: end_date + 6.days,
            status: "committed")
        end
      end

      rerun = described_class.new(company: kitchen, actor: admin).call
      TenantScope.with_company(kitchen.id) do
        expect(rerun.seeded_items[:remittance_settlement_id]).to eq(first_run.seeded_items[:remittance_settlement_id])
        expect(rerun.seeded_items[:wage_delivery_attestation_id]).to eq(first_run.seeded_items[:wage_delivery_attestation_id])
        attestation = WageDeliveryAttestation.find(rerun.seeded_items[:wage_delivery_attestation_id])
        expect(attestation.pay_period_id).to eq(allocated_period_id)
        expect(WageDeliveryAttestation.where(company: kitchen, pay_period_id: newest_period.id)).to be_empty
        expect(WageDeliveryAttestation.where(company: kitchen).count).to eq(1)
      end
    end

    it "clears wage_delivery_attestation_id when RecordRemittanceService raises Error and rolls back the savepoint" do
      kitchen, = seed_and_convert_harbor_finch!(include_lifecycle: false)

      allow_any_instance_of(RemittanceSettlements::RecordRemittanceService)
        .to receive(:call)
        .and_raise(RemittanceSettlements::RecordRemittanceService::Error, "Simulated remittance recording failure")

      result = described_class.new(company: kitchen, actor: admin).call
      expect(result.seeded_items[:remittance_settlement_id]).to be_nil
      expect(result.seeded_items[:wage_delivery_attestation_id]).to be_nil
      expect(result.notes.join("\n")).to include("Simulated remittance recording failure")

      TenantScope.with_company(kitchen.id) do
        expect(WageDeliveryAttestation.where(company: kitchen)).to be_empty
        expect(RemittanceSettlement.where(company: kitchen)).to be_empty
      end
    end
  end
end
