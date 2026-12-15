# frozen_string_literal: true

module PlatformEntitlements
  # Evaluates conflicts between a proposed entitlement change and currently
  # active tenant state across switches, Employee App activations, current and
  # future-scheduled operating profiles, switchless Firm Operations usage, and
  # organization capacity limits.
  class ConflictChecker
    class << self
      def for_organization(organization:, proposed_view:, previous_record:, today: PayrollBusinessClock.today)
        organization_switches = organization_switch_conflicts(organization, proposed_view)
        company_switches = organization_company_switch_conflicts(organization, proposed_view)
        firm_ops_usage = firm_ops_usage_signals(organization, proposed_view)
        limit_conflicts = organization_limit_conflicts(organization, proposed_view, previous_record: previous_record, today: today)

        build_payload(
          organization_switches: organization_switches,
          company_switches: company_switches,
          employee_app_activations: [],
          operating_profiles: [],
          firm_ops_usage: firm_ops_usage,
          limit_conflicts: limit_conflicts
        )
      end

      def for_company(company:, proposed_view:, today: PayrollBusinessClock.today)
        company_switches = company_switch_conflicts(company, proposed_view)
        employee_app_activations = employee_app_activation_conflicts(company, proposed_view)
        operating_profiles = operating_profile_conflicts(company, proposed_view, today: today)

        build_payload(
          organization_switches: [],
          company_switches: company_switches,
          employee_app_activations: employee_app_activations,
          operating_profiles: operating_profiles,
          firm_ops_usage: [],
          limit_conflicts: []
        )
      end

      private

      def build_payload(organization_switches:, company_switches:, employee_app_activations:, operating_profiles:, firm_ops_usage:, limit_conflicts:)
        blocking_items = organization_switches + company_switches + employee_app_activations + operating_profiles
        has_blocking_conflicts = blocking_items.any? { |item| item[:blocking] }
        confirmation_flags = []
        confirmation_flags << "confirm_downgrade" if has_blocking_conflicts
        if limit_conflicts.any? { |item| item[:requires_confirmation] }
          confirmation_flags << "confirm_limit_below_current"
        end
        has_conflicts = blocking_items.any? || firm_ops_usage.any? || limit_conflicts.any?
        confirmation_payload = {
          organization_switch_ids: organization_switches.filter_map { |item| item[:id] }.uniq.sort,
          company_switch_ids: company_switches.filter_map { |item| item[:id] }.uniq.sort,
          employee_app_activation_ids: employee_app_activations.filter_map { |item| item[:id] }.uniq.sort,
          client_portal_profile_ids: operating_profiles.filter_map { |item| item[:id] }.uniq.sort
        }

        {
          has_conflicts: has_conflicts,
          has_blocking_conflicts: has_blocking_conflicts,
          requires_confirmation: confirmation_flags.any?,
          confirmation_flags_required: confirmation_flags,
          confirmation_payload: confirmation_payload,
          organization_switches: organization_switches,
          company_switches: company_switches,
          employee_app_activations: employee_app_activations,
          operating_profiles: operating_profiles,
          firm_ops_usage: firm_ops_usage,
          limit_conflicts: limit_conflicts
        }
      end

      def organization_switch_conflicts(organization, proposed_view)
        switches = OrganizationModuleSwitch
          .open
          .where(organization_id: organization.id)
          .order(:key, :id)
          .to_a

        conflicts = switches.each_with_object([]) do |switch, items|
          owning_module = PlatformModuleCatalog.owning_module(switch.key)
          next if proposed_view.entitled?(owning_module)

          item = {
            id: switch.id,
            key: switch.key,
            label: OrganizationModuleSwitchService::LABELS[switch.key] || switch.key,
            owning_module: owning_module,
            turned_on_at: switch.turned_on_at.iso8601,
            blocking: true
          }
          if switch.key == OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY
            item[:active_grants_count] = TaxStaffAccessGrant.active.where(organization_id: organization.id).count
          end
          items << item
        end

        has_tax_switch = conflicts.any? { |item| item[:key] == OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY }
        if !has_tax_switch && organization.tax_staff_shared_login_enabled? && !proposed_view.entitled?("org.tax_practice")
          conflicts << {
            id: nil,
            key: OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY,
            label: OrganizationModuleSwitchService::LABELS[OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY],
            owning_module: "org.tax_practice",
            turned_on_at: nil,
            active_grants_count: TaxStaffAccessGrant.active.where(organization_id: organization.id).count,
            blocking: true,
            legacy_flag_only: true
          }
        end

        conflicts
      end

      def organization_company_switch_conflicts(organization, proposed_view)
        switches = CompanyModuleSwitch
          .open
          .joins(:company)
          .where(companies: { organization_id: organization.id })
          .includes(:company)
          .order(:company_id, :id)
          .to_a
          .reject { |switch| switch.company.practice_copy? || ModuleSwitch.inert_activation?(switch.company, switch) }
        return [] if switches.empty?

        records_by_company_id = CompanyEntitlement
          .current
          .where(company_id: switches.map(&:company_id).uniq)
          .index_by(&:company_id)

        switches.each_with_object([]) do |switch, conflicts|
          definition = PlatformModuleCatalog.switch_definition(switch.key)
          next unless switch_depends_on_organization_module?(definition)

          company_view = CompanyView.new(switch.company, records_by_company_id[switch.company_id], proposed_view)
          next if company_view.switch_entitled?(switch.key)

          conflicts << serialize_company_switch_conflict(switch, definition, blocking: true)
        end
      end

      def company_switch_conflicts(company, proposed_view)
        CompanyModuleSwitch.open.where(company_id: company.id).order(:id).each_with_object([]) do |switch, conflicts|
          next if ModuleSwitch.inert_activation?(company, switch)

          definition = PlatformModuleCatalog.switch_definition(switch.key)
          next unless PlatformModuleCatalog.scope_of(definition[:owning_module]) == :company
          next if proposed_view.switch_entitled?(switch.key)

          conflicts << serialize_company_switch_conflict(switch, definition, blocking: true)
        end
      end

      def employee_app_activation_conflicts(company, proposed_view)
        return [] if proposed_view.entitled?("company.portals_and_hr")

        EmployeeAppActivation.open.where(company_id: company.id).order(:id).map do |activation|
          {
            id: activation.id,
            company_id: company.id,
            company_name: company.name,
            part: activation.part,
            activated_at: activation.activated_at.iso8601,
            module_key: "company.portals_and_hr",
            blocking: true
          }
        end
      end

      def operating_profile_conflicts(company, proposed_view, today:)
        return [] if proposed_view.entitled?("company.portals_and_hr")

        ClientOperatingProfile
          .where(company_id: company.id)
          .where("ends_on IS NULL OR ends_on >= ?", today)
          .order(:effective_on, :version, :id)
          .to_a
          .each_with_object([]) do |profile, items|
            enabled_employee_app_keys = EmployeeAppSwitch::KEYS.select { |key| EmployeeAppSwitch.profile_value(profile, key) }
            next unless profile.client_portal_enabled? || profile.employee_portal_enabled? || enabled_employee_app_keys.any?

            items << {
              id: profile.id,
              company_id: company.id,
              company_name: company.name,
              version: profile.version,
              effective_on: profile.effective_on.iso8601,
              ends_on: profile.ends_on&.iso8601,
              client_portal_enabled: profile.client_portal_enabled,
              employee_portal_enabled: profile.employee_portal_enabled,
              employee_app_switch_keys: enabled_employee_app_keys,
              module_key: "company.portals_and_hr",
              blocking: true
            }
          end
      end

      def firm_ops_usage_signals(organization, proposed_view)
        return [] if proposed_view.entitled?("org.firm_ops")

        enforced = proposed_view.enforced?
        checks = [
          [ "active_invoice_recurrences",
            InvoiceRecurrence.where(organization_id: organization.id, active: true).count,
            ->(n) { "#{n} active invoice #{n == 1 ? 'recurrence' : 'recurrences'} scheduled" } ],
          [ "scheduled_invoice_sends",
            InvoiceSendSchedule.where(organization_id: organization.id, status: %w[pending queued sending]).count,
            ->(n) { "#{n} pending or in-flight invoice send #{n == 1 ? 'schedule' : 'schedules'}" } ],
          [ "active_finance_api_tokens",
            FinanceApiToken.where(organization_id: organization.id, revoked_at: nil).where("expires_at > ?", Time.current).count,
            ->(n) { "#{n} active Finance API #{n == 1 ? 'token' : 'tokens'}" } ],
          [ "custom_finance_books",
            FinanceBook.active.where(organization_id: organization.id, is_default: false).count,
            ->(n) { "#{n} active non-default financial #{n == 1 ? 'book' : 'books'}" } ],
          [ "open_invoices",
            Invoice.where(organization_id: organization.id, status: %w[draft open]).count,
            ->(n) { "#{n} draft or open #{n == 1 ? 'invoice' : 'invoices'}" } ],
          [ "active_expenses",
            Expense.active.where(organization_id: organization.id).count,
            ->(n) { "#{n} active #{n == 1 ? 'expense' : 'expenses'}" } ],
          [ "draft_general_transmittals",
            GeneralTransmittal.joins(:company).where(companies: { organization_id: organization.id }, status: "draft").count,
            ->(n) { "#{n} draft general #{n == 1 ? 'transmittal' : 'transmittals'}" } ],
          [ "client_profitability_settings",
            ClientProfitabilitySetting.where(organization_id: organization.id)
              .where("practice_company_id IS NOT NULL OR finance_book_id IS NOT NULL").count,
            ->(_) { "Client profitability settings are configured for this organization" } ]
        ]

        checks.each_with_object([]) do |(surface, count, formatter), signals|
          next unless count.positive?

          signals << {
            surface: surface,
            count: count,
            module_key: "org.firm_ops",
            enforced: enforced,
            blocking: false,
            message: formatter.call(count)
          }
        end
      end

      def organization_limit_conflicts(organization, proposed_view, previous_record:, today:)
        conflicts = []

        live_count = Capacity.active_live_payroll_client_count(organization)
        proposed_client_limit = proposed_view.limits["client_limit"]
        # Legacy organizations have no entitlement row yet; their prior limit is the organization column.
        previous_client_limit = previous_record ? previous_record.limits["client_limit"] : organization.client_limit
        if !proposed_client_limit.nil? && live_count > proposed_client_limit
          requires_confirmation = previous_client_limit.nil? || proposed_client_limit < previous_client_limit
          conflicts << {
            limit_key: "client_limit",
            current_count: live_count,
            proposed_limit: proposed_client_limit,
            requires_confirmation: requires_confirmation,
            message: "Organization has #{live_count} active live payroll #{live_count == 1 ? 'company' : 'companies'}, " \
              "exceeding proposed client limit of #{proposed_client_limit}. Existing companies will not be deleted; " \
              "future additions or reactivations will be blocked."
          }
        end

        seat_count = Capacity.billable_staff_seat_count(organization)
        proposed_seat_capacity = Capacity.staff_seat_capacity(proposed_view, on: today)
        if !proposed_seat_capacity.nil? && seat_count > proposed_seat_capacity
          conflicts << {
            limit_key: "staff_seat_limit",
            current_count: seat_count,
            proposed_limit: proposed_seat_capacity,
            regular_limit: proposed_view.limits["staff_seat_limit"],
            seasonal_limit: proposed_view.limits["seasonal_seat_limit"],
            seasonal_boost_active: Capacity.seasonal_boost_active?(proposed_view, on: today),
            requires_confirmation: false,
            message: "Organization has #{seat_count} active billable staff #{seat_count == 1 ? 'seat' : 'seats'}, " \
              "exceeding proposed staff seat capacity of #{proposed_seat_capacity}. Existing staff will not be locked out; " \
              "future additions or promotions will be blocked while enforced."
          }
        end

        conflicts
      end

      def switch_depends_on_organization_module?(definition)
        PlatformModuleCatalog.scope_of(definition[:owning_module]) == :organization ||
          definition[:also_entitled_by].any? { |module_key| PlatformModuleCatalog.scope_of(module_key) == :organization }
      end

      def serialize_company_switch_conflict(switch, definition, blocking:)
        {
          id: switch.id,
          company_id: switch.company_id,
          company_name: switch.company.name,
          key: switch.key,
          label: ModuleSwitch::LABELS[switch.key] || switch.key,
          owning_module: definition[:owning_module],
          also_entitled_by: definition[:also_entitled_by],
          blocking: blocking
        }
      end
    end
  end
end
