# frozen_string_literal: true

module Api
  module V1
    class CompaniesController < ApplicationController
      include CompanyRlsScoped
      def index
        return render json: { error: "Not authenticated" }, status: :unauthorized unless current_user
        # A Tax-only login has no Payroll company access at all (#970).
        if current_user.tax_only? && !Current.view_as_grant
          return render json: { error: "Payroll companies aren't available to Tax-only staff.", code: "tax_only_payroll_forbidden" },
            status: :forbidden
        end

        companies = Company.includes(:organization, :migration_source_company, :created_by).where(id: current_user.accessible_company_ids)
                           .yield_self { |scope| params[:active].present? ? scope.where(active: ActiveModel::Type::Boolean.new.cast(params[:active])) : scope }
                           .order(:name)
        companies = companies.where(id: Current.pinned_company_id) if Current.pinned_company_id
        @creators = RecordCreator.for_companies(companies.to_a) if StaffRolePolicy.allowed?(current_user, :staff_workspace)
        company_ids = companies.pluck(:id)
        total_employee_counts = employee_counts_by_company(company_ids)
        active_employee_counts = employee_counts_by_company(company_ids, active_only: true)
        today = PayrollBusinessClock.today
        preloaded_profiles = PayrollIntake::EffectiveSettings.preload_profiles(company_ids, on: today)
        if StaffEmployeeLifecycle.unlocked? && StaffRolePolicy.allowed?(current_user, :payroll_operations) && !Current.view_as_grant
          @open_employee_verification_company_ids = EmployeeVerificationItem.open_items.where(company_id: company_ids).distinct.pluck(:company_id).to_set
          @staff_employee_lifecycle_company_ids = StaffEmployeeLifecycle.companies(Company.where(id: company_ids)).pluck(:id).to_set
          @active_employee_lifecycle_company_ids = companies.filter_map do |company|
            profile = preloaded_profiles[company.id]
            company.id if profile && CompanyFeatures.new(company: company, profile: profile, as_of: today).client_managed_employee_lifecycle?
          end.to_set
        end
        descriptor_audience = current_user.staff_member? ? :staff : :client
        @w4_summary_company_ids = w4_summary_enabled_company_ids(companies)
        @w4_digital_company_ids = w4_digital_enabled_company_ids(companies)
        @w4_assisted_signing_company_ids = w4_assisted_signing_enabled_company_ids(companies)
        @w9_digital_company_ids = w9_digital_enabled_company_ids(companies)
        @signed_form_uploads_company_ids = signed_form_uploads_enabled_company_ids(companies)
        @w4_signed_form_uploads_company_ids = w4_signed_form_uploads_enabled_company_ids(companies)
        @w9_signed_form_uploads_company_ids = w9_signed_form_uploads_enabled_company_ids(companies)
        @hr_checklists_company_ids = hr_checklists_enabled_company_ids(companies)
        @form_941x_company_ids = form_941x_workspace_company_ids(companies)
        @firm_ops_company_ids = firm_ops_enabled_company_ids(companies)
        @accounting_entries_company_ids = accounting_entries_company_ids(companies)
        @time_menu_company_ids = time_menu_company_ids(companies)
        @employee_portal_enabled_company_ids = employee_portal_enabled_company_ids(
          companies,
          preloaded_profiles: preloaded_profiles,
          today: today
        )

        render json: {
          companies: companies.map do |company|
            company_summary(
              company,
              total_employee_counts: total_employee_counts,
              active_employee_counts: active_employee_counts,
              preloaded_profile: preloaded_profiles[company.id],
              descriptor_audience: descriptor_audience
            )
          end,
          can_manage_clients: current_user.organization_admin?,
          # Matches Admin::CompaniesController#staff_client_access? so assigned
          # managers and accountants can find the client edit page.
          can_view_client_management: current_user.organization_admin? || current_user.manager? || current_user.accountant?,
          can_switch_company: !Current.pinned_company_id && current_user.accessible_company_ids.size > 1,
          # Firm finance (books, invoices, customer links) may target live
          # clients only; navigation keeps every accessible company.
          billing_company_ids: companies.select(&:live_payroll?).map(&:id),
          current_company_id: company_ids.include?(current_company_id) ? current_company_id : company_ids.first
        }
      end

      private

      def rls_system_reason
        "Count employees across the signed-in user's accessible companies"
      end

      def company_summary(company, total_employee_counts:, active_employee_counts:, preloaded_profile:, descriptor_audience:)
        branding = company.branding.is_a?(Hash) ? company.branding.stringify_keys : {}
        summary = {
          id: company.id,
          organization_id: company.organization_id,
          organization_name: company.organization&.name,
          name: company.name,
          brand_display_name: TenantSubdomainRegistry.display_text(branding["display_name"], TenantSubdomainRegistry::DISPLAY_NAME_MAX),
          brand_logo_digest: company.brand_logo_digest,
          brand_external_logo_url: TenantSubdomainRegistry.https_url(branding["logo_url"]),
          active: company.active,
          active_employees: active_employee_counts.fetch(company.id, 0),
          total_employees: total_employee_counts.fetch(company.id, 0),
          pay_frequency: company.pay_frequency,
          payroll_intake_source_types: company.payroll_intake_source_types,
          payroll_intake_primary_portal_source: company.payroll_intake_primary_portal_source,
          portal_payroll_files_enabled: company.portal_payroll_files_enabled?,
          client_portal_enabled: preloaded_profile&.client_portal_enabled,
          payroll_intake_adapters: company.payroll_intake_descriptors.map do |descriptor|
            effective = PayrollIntake::EffectiveSettings.for(
              company: company,
              source_type: descriptor.key,
              preloaded_profile: preloaded_profile
            )
            descriptor.serialize(
              required_sources: effective.required_sources,
              tips_default: effective.tips_default,
              overtime_mode: effective.overtime_mode,
              workweek_alignment: effective.workweek_alignment,
              audience: descriptor_audience
            )
          end,
          employee_lifecycle_mode: employee_lifecycle_mode(company, preloaded_profile),
          historical_payroll_enabled: company.historical_payroll_enabled,
          client_capabilities: StaffRolePolicy.capabilities_for(current_user, company: company),
          client_management: StaffRolePolicy.client_management_allowed?(current_user, company),
          **CompanyWorkspacePresentation.fields(company),
          practice_portal: current_user.client? && current_user.practice_company_id == company.id,
          # The switch's own company rule, so a "turn it on" step only
          # appears where the employee app can be switched on.
          employee_app_switch_eligible: EmployeeAppSwitch.eligible_company?(company),
          employee_portal_enabled: @employee_portal_enabled_company_ids.include?(company.id),
          # Authoritative p3.11 demo gate (raw demo flag true and not a practice
          # copy; excludes real clients, practice copies, and legacy demos).
          final_pay_rehearsal_enabled: Timekeeping::FinalPayRehearsal.demo_gate?(company),
          # A client viewer reads everything and writes nothing (ClientPortalAccess).
          client_view_only: current_user.client_viewer?,
          # Whether clients approve each payroll here; the invite form names
          # approving only where they do.
          client_payroll_approval_required: company.client_payroll_approval_required?,
          workspace_can_write: company_write_allowed?(company),
          workspace_write_permissions: workspace_write_permissions(company)
        }
        summary[:creator] = @creators[company.id] if @creators
        summary[:has_open_employee_verifications] = true if @open_employee_verification_company_ids&.include?(company.id)
        summary[:client_managed_employee_lifecycle] = true if @active_employee_lifecycle_company_ids&.include?(company.id)
        summary[:staff_employee_lifecycle_available] = true if @staff_employee_lifecycle_company_ids&.include?(company.id)
        summary[:w4_summary_enabled] = true if @w4_summary_company_ids&.include?(company.id)
        if @w4_digital_company_ids&.include?(company.id)
          summary[:w4_digital_enabled] = true
          # New-hire and client-review paper entry default to the current Guam year's edition.
          summary[:w4_editions] = (@w4_editions_payload ||= W4PaperEntryService.editions_payload)
        end
        summary[:w4_assisted_signing_enabled] = true if @w4_assisted_signing_company_ids&.include?(company.id)
        summary[:w9_digital_enabled] = true if @w9_digital_company_ids&.include?(company.id)
        summary[:signed_form_uploads_enabled] = true if @signed_form_uploads_company_ids&.include?(company.id)
        summary[:w4_signed_form_uploads_enabled] = true if @w4_signed_form_uploads_company_ids&.include?(company.id)
        summary[:w9_signed_form_uploads_enabled] = true if @w9_signed_form_uploads_company_ids&.include?(company.id)
        summary[:hr_checklists_enabled] = true if @hr_checklists_company_ids&.include?(company.id)
        summary[:form_941x_workspace_available] = true if @form_941x_company_ids&.include?(company.id)
        summary[:firm_ops_enabled] = true if @firm_ops_company_ids&.include?(company.id)
        summary[:accounting_entries_available] = true if @accounting_entries_company_ids.include?(company.id)
        if current_user.client?
          summary[:manage_client_timekeeping] = Timekeeping::ClientAccess.available?(current_user, company, history: true)
        end
        if @time_menu_company_ids
          summary[:timekeeping_used] = @time_menu_company_ids[:timekeeping].include?(company.id)
          summary[:phone_clock_on] = @time_menu_company_ids[:phone_clock_on].include?(company.id)
          summary[:cutoff_controls_on] = @time_menu_company_ids[:cutoff_controls_on].include?(company.id)
          summary[:clock_rules_on] = @time_menu_company_ids[:clock_rules_on].include?(company.id)
          summary[:final_pay_rehearsal_on] = @time_menu_company_ids[:final_pay_rehearsal_on].include?(company.id)
          summary[:external_workforce_history_enabled] = external_workforce_history_enabled?(company)
          summary[:can_lock_time] = @time_menu_company_ids[:time_lock].include?(company.id)
          summary[:timekeeping_practice_company] = @time_menu_company_ids[:practice].include?(company.id)
          summary[:aire_source_active] = @time_menu_company_ids[:aire].include?(company.id)
        end
        if @active_employee_lifecycle_company_ids
          if preloaded_profile&.client_portal_enabled? && preloaded_profile.lifecycle_mode_activation_failed_at.present? &&
              preloaded_profile.lifecycle_mode_activated_at.nil? && preloaded_profile.option_value("client_portal.employee_lifecycle_mode") == "client_managed"
            summary[:has_blocked_lifecycle_activation] = true
          end
        end
        summary
      end

      def employee_lifecycle_mode(company, profile)
        return "approval_first" unless profile

        CompanyFeatures.new(company: company, profile: profile, as_of: PayrollBusinessClock.today).employee_lifecycle_mode
      end

      def company_write_allowed?(company)
        return false if Current.view_as_grant || current_user.client_viewer?

        return false unless current_user.payroll_access_allowed? && company.active? && company.organization&.active? && current_user.can_access_company?(company.id)
        return true unless company.practice_copy?

        StaffRolePolicy.allowed?(current_user, :payroll_operations) &&
          TestWorkspaceAccessPolicy.allowed?(user: current_user, company: company, request_method: "POST", capability: :payroll_operations)
      end

      def workspace_write_permissions(company)
        return nil unless company.practice_copy?

        accessible = !!(current_user.payroll_access_allowed? && company.active? && company.organization&.active? && current_user.can_access_company?(company.id))
        StaffRolePolicy::CAPABILITY_ROLES.keys.index_with do |capability|
          accessible && StaffRolePolicy.allowed?(current_user, capability) &&
            TestWorkspaceAccessPolicy.allowed?(user: current_user, company: company, request_method: "POST", capability: capability)
        end
      end

      def employee_counts_by_company(company_ids, active_only: false)
        return {} if company_ids.empty?

        scope = Employee.where(company_id: company_ids).not_w9_intake
        scope = scope.active if active_only
        scope.group(:company_id).count
      end

      def w4_summary_enabled_company_ids(companies)
        eligible_ids = companies.reject(&:practice_copy?).map(&:id)
        return Set.new if eligible_ids.empty?

        if current_user.client?
          w4_ids = CompanyModuleSwitch.open.where(company_id: eligible_ids, key: "hr.w4_summary").distinct.pluck(:company_id).to_set
          return Set.new if w4_ids.empty?

          CompanyModuleSwitch.open.where(company_id: w4_ids.to_a, key: "hr.checklists.client_view").distinct.pluck(:company_id).to_set
        elsif StaffRolePolicy.allowed?(current_user, :payroll_operations)
          CompanyModuleSwitch.open.where(company_id: eligible_ids, key: "hr.w4_summary").distinct.pluck(:company_id).to_set
        else
          Set.new
        end
      end

      def w4_digital_enabled_company_ids(companies)
        return Set.new if Current.view_as_grant || (current_user.client? && current_user.client_viewer?)
        return Set.new unless current_user.client? || StaffRolePolicy.allowed?(current_user, :payroll_operations)

        eligible_ids = companies.reject(&:practice_copy?).map(&:id)
        return Set.new if eligible_ids.empty?

        CompanyModuleSwitch.open.where(company_id: eligible_ids, key: W4PaperEntryService::KEY).distinct.pluck(:company_id).to_set
      end

      def w4_assisted_signing_enabled_company_ids(companies)
        digital_ids = @w4_digital_company_ids
        return Set.new if digital_ids.blank?

        switched_on_ids = CompanyModuleSwitch.open.where(company_id: digital_ids.to_a, key: W4AssistedSigning::SWITCH_KEY)
          .distinct.pluck(:company_id).to_set
        companies.filter_map do |company|
          company.id if switched_on_ids.include?(company.id) && W4GoLiveGates.for(company).ready?(W4GoLiveGates::ASSISTED)
        end.to_set
      end

      def signed_form_uploads_enabled_company_ids(companies)
        return Set.new unless current_user.client? || StaffRolePolicy.allowed?(current_user, :payroll_operations)

        eligible_ids = companies.reject(&:practice_copy?).map(&:id)
        return Set.new if eligible_ids.empty?

        if current_user.client?
          # Client signed form uploads require the client W-4 view gates (hr.w4_summary + hr.checklists.client_view).
          eligible_ids = eligible_ids.select { |id| @w4_summary_company_ids&.include?(id) }
          return Set.new if eligible_ids.empty?
        end

        CompanyModuleSwitch.open.where(company_id: eligible_ids, key: EmployeeSignedFormUpload::SWITCH_KEY).distinct.pluck(:company_id).to_set
      end

      def w4_signed_form_uploads_enabled_company_ids(companies)
        upload_ids = @signed_form_uploads_company_ids
        return Set.new if upload_ids.blank?

        CompanyModuleSwitch.open.where(company_id: upload_ids.to_a, key: W4PaperEntryService::KEY).distinct.pluck(:company_id).to_set
      end

      def w9_digital_enabled_company_ids(companies)
        return Set.new unless current_user.client? || StaffRolePolicy.allowed?(current_user, :payroll_operations)

        eligible_ids = companies.reject(&:practice_copy?).map(&:id)
        return Set.new if eligible_ids.empty?

        CompanyModuleSwitch.open.where(company_id: eligible_ids, key: W9Digital::KEY).distinct.pluck(:company_id).to_set
      end

      def w9_signed_form_uploads_enabled_company_ids(companies)
        w9_ids = @w9_digital_company_ids
        return Set.new if w9_ids.blank?

        CompanyModuleSwitch.open.where(company_id: w9_ids.to_a, key: EmployeeSignedFormUpload::SWITCH_KEY).distinct.pluck(:company_id).to_set
      end

      # Staff see the Form 941-X workspace while the switch is on, and keep
      # read-only access to recorded corrections after switch-off.
      def form_941x_workspace_company_ids(companies)
        return Set.new if current_user.client? || Current.view_as_grant
        return Set.new unless StaffRolePolicy.allowed?(current_user, :payroll_operations)

        eligible = companies.reject { |company| company.practice_copy? || company.legacy_demo? }
        return Set.new if eligible.empty?

        enabled = ModuleSwitch.enabled_company_ids(eligible, Form941xCorrection::SWITCH_KEY)
        recorded = Form941xCorrection.where(company_id: eligible.map(&:id)).distinct.pluck(:company_id)
        (enabled + recorded).to_set
      end

      def hr_checklists_enabled_company_ids(companies)
        return Set.new if current_user.client? || Current.view_as_grant
        return Set.new unless StaffRolePolicy.allowed?(current_user, :payroll_operations)

        live_companies = companies.select(&:live_payroll?)
        return Set.new if live_companies.empty?

        ModuleSwitch.enabled_company_ids(live_companies, HrTaskSources::KEY).to_set
      end

      def accounting_entries_company_ids(companies)
        return Set.new unless StaffRolePolicy.allowed?(current_user, :payroll_operations)

        own_firm = companies.select { |company| company.organization_id == current_user.organization_id }
        ModuleSwitch.enabled_company_ids(own_firm, ModuleSwitch::ACCOUNTING_ENTRIES_KEY).to_set
      end

      # Display hint for the staff Time & shifts menu: the timekeeping pages
      # once the phone clock has ever been on (its history stays reviewable),
      # pages that need the clock on right now (phone_clock_on), the leave and
      # pay stub pages a real company opts into with cutoff notices
      # (cutoff_controls_on, Timekeeping::RealCompanyRollout), and time history
      # review while an AIRE connection is active. clock_rules_on is a real
      # company's timekeeping.clock_rules switch (Timekeeping::ClockRules) and
      # final_pay_rehearsal_on its timekeeping.final_pay_rehearsal switch
      # (Timekeeping::FinalPayRehearsal);
      # active_organizations feeds the Workforce history hint.
      def time_menu_company_ids(companies)
        return nil if current_user.client? || Current.view_as_grant

        key = Timekeeping::PhoneClock::SWITCH_KEY
        phone_clock_on = ModuleSwitch.enabled_company_ids(companies, key).to_set
        {
          timekeeping: ModuleSwitch.ever_activated_company_ids(companies, key).to_set,
          phone_clock_on: phone_clock_on,
          time_lock: time_lock_company_ids(companies.select { |company| phone_clock_on.include?(company.id) }),
          cutoff_controls_on: ModuleSwitch.enabled_company_ids(companies, Timekeeping::RealCompanyRollout::SWITCH_KEY).to_set,
          clock_rules_on: ModuleSwitch.enabled_company_ids(companies, ModuleSwitch::CLOCK_RULES_KEY).to_set,
          final_pay_rehearsal_on: ModuleSwitch.enabled_company_ids(companies, ModuleSwitch::FINAL_PAY_REHEARSAL_KEY).to_set,
          active_organizations: Organization.active.where(id: companies.filter_map(&:organization_id).uniq).pluck(:id).to_set,
          # Client & task choices and Tax time history answer only the organization's practice company.
          practice: practice_company_ids(companies),
          aire: TimeTrackingSource.active.where(company_id: companies.map(&:id), source_type: "aire_services").distinct.pluck(:company_id).to_set
        }
      end

      # Display hint only: where this person was given time-lock rights, so the
      # menu can offer them the Time lock page. Organization admins need no
      # grant and reach the same controls on Review shifts. Only companies with
      # a live grant are checked one by one, so the index adds one query for
      # everyone else. Each endpoint asks LockAuthority itself.
      def time_lock_company_ids(companies)
        return Set.new if companies.empty? || Timekeeping::LockAuthority::ALWAYS_ALLOWED_ROLES.include?(current_user.role)

        granted = TimekeepingLockGrant.active.where(user_id: current_user.id, company_id: companies.map(&:id), grantee_kind: "staff").pluck(:company_id)
        companies.select { |company| granted.include?(company.id) && Timekeeping::LockAuthority.allowed?(user: current_user, company: company) }
          .to_set(&:id)
      end

      # Display hint only: ExternalWorkforceHistory::Gate.enabled? answered
      # from the preloaded time menu sets, so the index adds no query per
      # company. The workspace and its API still check the gate itself.
      def external_workforce_history_enabled?(company)
        ids = @time_menu_company_ids
        return false if company.practice_copy? || !ids[:active_organizations].include?(company.organization_id)

        phone_clock_on = ids[:phone_clock_on].include?(company.id)
        return phone_clock_on if company.demo?
        return false unless company.active? && company.operating?

        ids[:aire].include?(company.id) || (phone_clock_on && ids[:cutoff_controls_on].include?(company.id))
      end

      def practice_company_ids(companies)
        organization_ids = companies.filter_map(&:organization_id).uniq
        ClientProfitabilitySetting.where(organization_id: organization_ids).includes(:practice_company)
          .filter_map { |setting| setting.effective_practice_company&.id }.to_set
      end

      # Display hint for client Team Access and the staff Client Inbox Payroll Run
      # Board tab; each endpoint re-checks access and the switch itself.
      def firm_ops_enabled_company_ids(companies)
        return Set.new unless current_user.client? || (!Current.view_as_grant && StaffRolePolicy.allowed?(current_user, :payroll_operations))

        operating = companies.select(&:operating?)
        return Set.new if operating.empty?

        ModuleSwitch.enabled_company_ids(operating, ModuleSwitch::FIRM_OPS_KEY).to_set
      end

      # Batch-resolves EmployeeAccountLink.portal_enabled_for? (active company & org,
      # non-practice-copy, today's profile flag, open switch activation, and runtime gate).
      def employee_portal_enabled_company_ids(companies, preloaded_profiles:, today:)
        candidates = companies.select do |company|
          company.active? &&
            company.organization&.active? &&
            !company.practice_copy? &&
            preloaded_profiles[company.id]&.employee_portal_enabled == true
        end
        return Set.new if candidates.empty?

        activated_ids = EmployeeAppActivation.open
          .where(company_id: candidates.map(&:id), part: EmployeeAppSwitch::MASTER)
          .distinct
          .pluck(:company_id)
          .to_set
        return Set.new if activated_ids.empty?

        activated = candidates.select { |company| activated_ids.include?(company.id) }
        EmployeeAppSwitch::Enforcement.open_company_ids(activated, today: today, retire_windows: false)
      end
    end
  end
end
