# frozen_string_literal: true

module PlatformEntitlements
  # Validates typed four-surface downgrade confirmations, acquires canonical
  # downstream locks before re-evaluating conflicts, and atomically executes
  # the revocation cascade with plan_revoked insert-only audit history.
  #
  # Canonical lock order (callers hold Organization lock at transaction entry):
  #   Organization PATCH:
  #     1. Organization (FOR NO KEY UPDATE)
  #     2. OrganizationEntitlement (current row, FOR UPDATE)
  #     3. OrganizationModuleSwitch (unentitled open rows, sorted by key, id, FOR UPDATE)
  #     4. Company (only companies with unentitled org-dependent switches, sorted by id, FOR UPDATE)
  #     5. ModuleSwitch family advisory locks (only affected (company_id, root_key), sorted)
  #     6. CompanyModuleSwitch (only affected open (company_id, key) rows, sorted by company_id, key, id, FOR UPDATE)
  #   Company PATCH:
  #     1. Organization (FOR SHARE)
  #     2. Company (FOR UPDATE)
  #     3. CompanyEntitlement (current row, FOR UPDATE)
  #     4. ModuleSwitch family advisory locks (only unentitled open company-scoped switches, sorted by company_id, root_key)
  #     5. CompanyModuleSwitch (only unentitled open company-scoped switches, sorted by company_id, key, id, FOR UPDATE)
  #     6. ClientOperatingProfile (only when company.portals_and_hr is unentitled, sorted by effective_on, version, id, FOR UPDATE)
  #     7. EmployeeAppActivation (only when company.portals_and_hr is unentitled, sorted by id, FOR UPDATE)
  class DowngradeCascade
    SURFACE_KEYS = %w[
      organization_switch_ids
      company_switch_ids
      employee_app_activation_ids
      client_portal_profile_ids
    ].freeze

    PORTAL_AND_EMPLOYEE_APP_OFF_VALUES = EmployeeAppSwitch::KEYS
      .index_with(false)
      .merge(EmployeeAppSwitch::ProfileWriter::CLIENT_PORTAL => false)
      .freeze

    OFF_REASON_PREFIX = "plan_revoked"
    OFF_REASON_MAX_LENGTH = OrganizationModuleSwitch::REASON_MAX_LENGTH

    class << self
      # Returns:
      # - nil when confirm_downgrade was not supplied
      # - :invalid when supplied with wrong type, missing/extra keys, non-integer elements, or duplicates
      # - normalized Hash (string keys => sorted Array<Integer>) when valid
      def parse_confirmation(raw)
        return nil if raw.nil?

        hash = if raw.is_a?(ActionController::Parameters)
          raw.to_unsafe_h
        elsif raw.is_a?(Hash)
          raw
        else
          return :invalid
        end

        stringified = hash.stringify_keys
        return :invalid unless stringified.keys.sort == SURFACE_KEYS.sort

        parsed = {}
        SURFACE_KEYS.each do |key|
          ids = stringified[key]
          return :invalid unless ids.is_a?(Array)
          return :invalid unless ids.all? { |id| id.is_a?(Integer) && id.positive? }
          return :invalid unless ids.uniq.size == ids.size

          parsed[key] = ids.sort
        end

        parsed
      end

      def matches?(parsed_confirmation, expected_payload)
        return false unless parsed_confirmation.is_a?(Hash)

        expected = expected_payload.stringify_keys
        SURFACE_KEYS.all? { |key| parsed_confirmation[key] == Array(expected[key]).sort }
      end

      def format_off_reason(reason)
        trimmed = reason.to_s.strip
        text = trimmed.empty? ? OFF_REASON_PREFIX : "#{OFF_REASON_PREFIX}: #{trimmed}"
        text.first(OFF_REASON_MAX_LENGTH).strip
      end

      # Call inside an open transaction already holding Organization FOR NO KEY UPDATE
      # and OrganizationEntitlement FOR UPDATE. Locks only switches whose keys are
      # unentitled under proposed_view so upgrades, limit edits, and unaffected
      # switches (such as Core Payroll remittance switches) are never locked.
      def lock_organization_surfaces!(organization:, proposed_view:)
        unentitled_org_keys = unentitled_organization_switch_keys(proposed_view)
        org_switches = if unentitled_org_keys.any?
          OrganizationModuleSwitch
            .where(organization_id: organization.id, key: unentitled_org_keys, turned_off_at: nil)
            .order(:key, :id)
            .lock("FOR UPDATE")
            .to_a
        else
          []
        end

        affected_company_keys = affected_organization_company_switch_keys(proposed_view)
        locked_company_switches = if affected_company_keys.any?
          candidate_switches = CompanyModuleSwitch
            .joins(:company)
            .where(turned_off_at: nil, key: affected_company_keys, companies: { organization_id: organization.id })
            .includes(:company)
            .to_a
            .reject { |switch| switch.company.practice_copy? }

          records_by_company_id = if candidate_switches.any?
            CompanyEntitlement
              .current
              .where(company_id: candidate_switches.map(&:company_id).uniq)
              .index_by(&:company_id)
          else
            {}
          end

          relevant_pairs = candidate_switches.each_with_object([]) do |switch, pairs|
            company_view = CompanyView.new(switch.company, records_by_company_id[switch.company_id], proposed_view)
            next if company_view.switch_entitled?(switch.key)

            pairs << [ switch.company_id, switch.key ]
          end.uniq

          if relevant_pairs.any?
            company_ids = relevant_pairs.map(&:first).uniq.sort
            Company.where(id: company_ids).order(:id).lock("FOR UPDATE").load
            ModuleSwitch.acquire_family_advisory_locks!(relevant_pairs)
            lock_company_switch_pairs!(relevant_pairs)
          else
            []
          end
        else
          []
        end

        {
          organization_switches: org_switches,
          company_switches: locked_company_switches,
          proposed_view: proposed_view
        }
      end

      # Call inside an open transaction already holding Organization FOR SHARE,
      # Company FOR UPDATE, and CompanyEntitlement FOR UPDATE. Locks only
      # company-scoped switches unentitled under proposed_view (never Core Payroll
      # switches or any switch on upgrades/limit edits) and portal surfaces only
      # when company.portals_and_hr is unentitled.
      def lock_company_surfaces!(company:, proposed_view:)
        unentitled_keys = unentitled_company_switch_keys(proposed_view)
        affected_open_keys = if unentitled_keys.any?
          CompanyModuleSwitch
            .where(company_id: company.id, key: unentitled_keys, turned_off_at: nil)
            .distinct
            .pluck(:key)
        else
          []
        end

        locked_company_switches = if affected_open_keys.any?
          ModuleSwitch.acquire_family_advisory_locks!(affected_open_keys.map { |key| [ company.id, key ] })
          CompanyModuleSwitch
            .where(company_id: company.id, key: affected_open_keys, turned_off_at: nil)
            .order(:company_id, :key, :id)
            .lock("FOR UPDATE")
            .to_a
        else
          []
        end

        locked_profiles = []
        locked_activations = []
        unless proposed_view.entitled?("company.portals_and_hr")
          locked_profiles = company.client_operating_profiles
            .order(:effective_on, :version, :id)
            .lock("FOR UPDATE")
            .to_a
          locked_activations = EmployeeAppActivation
            .where(company_id: company.id, revoked_at: nil)
            .order(:id)
            .lock("FOR UPDATE")
            .to_a
        end

        {
          company_switches: locked_company_switches,
          operating_profiles: locked_profiles,
          employee_app_activations: locked_activations
        }
      end

      def apply_for_organization!(organization:, conflicts:, proposed_view:, actor:, reason:, locked_surfaces:)
        payload = conflicts.fetch(:confirmation_payload)
        org_switch_ids = payload.fetch(:organization_switch_ids)
        company_switch_ids = payload.fetch(:company_switch_ids)
        off_reason = format_off_reason(reason)
        now = ApplicationRecord.database_now

        revoked_org_ids = []
        cleared_tax_flag = false

        if org_switch_ids.any?
          switches_by_id = locked_surfaces.fetch(:organization_switches).index_by(&:id)
          target_switches = org_switch_ids.map { |id| switches_by_id.fetch(id) }.sort_by { |sw| [ sw.key, sw.id ] }
          target_switches.each do |switch|
            closed_flag = close_organization_switch!(
              organization: organization,
              switch: switch,
              actor: actor,
              now: now,
              off_reason: off_reason
            )
            cleared_tax_flag ||= closed_flag
            revoked_org_ids << switch.id
          end
        end

        if !proposed_view.entitled?("org.tax_practice") && organization.tax_staff_shared_login_enabled?
          clear_legacy_tax_shared_login_flag!(organization: organization, actor: actor, off_reason: off_reason)
          cleared_tax_flag = true
        end

        revoked_company_ids = close_company_switches!(
          organization: organization,
          company_switch_ids: company_switch_ids,
          locked_switches: locked_surfaces.fetch(:company_switches),
          actor: actor,
          now: now,
          off_reason: off_reason
        )

        {
          revoked_organization_switch_ids: revoked_org_ids.sort,
          revoked_company_switch_ids: revoked_company_ids.sort,
          revoked_employee_app_activation_ids: [],
          updated_profile_ids: [],
          cleared_tax_staff_shared_login_flag: cleared_tax_flag,
          invalidate_subdomains: false
        }
      end

      def apply_for_company!(company:, organization:, conflicts:, actor:, reason:, today:, locked_surfaces:)
        payload = conflicts.fetch(:confirmation_payload)
        company_switch_ids = payload.fetch(:company_switch_ids)
        activation_ids = payload.fetch(:employee_app_activation_ids)
        profile_ids = payload.fetch(:client_portal_profile_ids)
        off_reason = format_off_reason(reason)
        now = ApplicationRecord.database_now

        revoked_company_ids = close_company_switches!(
          organization: organization,
          company_switch_ids: company_switch_ids,
          locked_switches: locked_surfaces.fetch(:company_switches),
          actor: actor,
          now: now,
          off_reason: off_reason
        )

        updated_profile_ids = []
        revoked_activation_ids = []
        revoked_parts = []

        if profile_ids.any?
          written = EmployeeAppSwitch::ProfileWriter.apply!(
            company: company,
            actor: actor,
            values: PORTAL_AND_EMPLOYEE_APP_OFF_VALUES,
            reason: off_reason,
            today: today
          )
          updated_profile_ids = written.map(&:id)
        end

        if activation_ids.any?
          locked_by_id = locked_surfaces.fetch(:employee_app_activations).index_by(&:id)
          target_activations = activation_ids.map { |id| locked_by_id.fetch(id) }
          revoked_parts = target_activations.map(&:part).uniq

          # ProfileWriter#apply! already calls EmployeeAppActivation.revoke! when
          # profiles were updated; revoke directly when only activations existed.
          if profile_ids.empty?
            EmployeeAppActivation.revoke!(
              company: company,
              parts: EmployeeAppSwitch::KEYS,
              actor: actor,
              reason: off_reason,
              now: now
            )
          end

          revoked_activation_ids = activation_ids.sort
          audit_employee_app_revocations!(
            company: company,
            organization: organization,
            actor: actor,
            off_reason: off_reason,
            revoked_parts: revoked_parts,
            activation_ids: revoked_activation_ids
          )
        end

        invalidate_subdomains = profile_ids.any? || activation_ids.any?
        if invalidate_subdomains
          ActiveRecord.after_all_transactions_commit { TenantSubdomainRegistry.invalidate! }
        end

        {
          revoked_organization_switch_ids: [],
          revoked_company_switch_ids: revoked_company_ids.sort,
          revoked_employee_app_activation_ids: revoked_activation_ids,
          updated_profile_ids: updated_profile_ids,
          cleared_tax_staff_shared_login_flag: false,
          invalidate_subdomains: invalidate_subdomains
        }
      end

      private

      def unentitled_organization_switch_keys(proposed_view)
        PlatformModuleCatalog.switch_keys_for(:organization_module_switch).reject do |key|
          proposed_view.entitled?(PlatformModuleCatalog.owning_module(key))
        end
      end

      def affected_organization_company_switch_keys(proposed_view)
        PlatformModuleCatalog.switch_keys_for(:module_switch).select do |key|
          definition = PlatformModuleCatalog.switch_definition(key)
          org_modules = ([ definition[:owning_module] ] + definition[:also_entitled_by])
            .select { |module_key| PlatformModuleCatalog.scope_of(module_key) == :organization }
          org_modules.any? && org_modules.none? { |module_key| proposed_view.entitled?(module_key) }
        end
      end

      def unentitled_company_switch_keys(proposed_view)
        PlatformModuleCatalog.switch_keys_for(:module_switch).select do |key|
          definition = PlatformModuleCatalog.switch_definition(key)
          PlatformModuleCatalog.scope_of(definition[:owning_module]) == :company &&
            !proposed_view.switch_entitled?(key)
        end
      end

      def lock_company_switch_pairs!(pairs)
        return [] if pairs.empty?

        predicates = pairs.sort.uniq.map do |company_id, key|
          CompanyModuleSwitch.where(company_id: company_id, key: key, turned_off_at: nil)
        end
        predicates.reduce { |acc, relation| acc.or(relation) }
          .order(:company_id, :key, :id)
          .lock("FOR UPDATE")
          .to_a
      end

      def close_organization_switch!(organization:, switch:, actor:, now:, off_reason:)
        is_tax_shared_login = switch.key == OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY
        before_values = { "on" => true }
        before_values["tax_staff_shared_login_enabled"] = organization.tax_staff_shared_login_enabled? if is_tax_shared_login

        switch.update!(
          turned_off_at: [ now, switch.turned_on_at ].max,
          turned_off_by: actor,
          off_reason: off_reason
        )

        cleared_tax_flag = false
        if is_tax_shared_login && organization.tax_staff_shared_login_enabled?
          organization.update!(tax_staff_shared_login_enabled: false)
          cleared_tax_flag = true
        end

        after_values = { "on" => false }
        after_values["tax_staff_shared_login_enabled"] = organization.tax_staff_shared_login_enabled? if is_tax_shared_login

        AuditLog.record!(
          user: actor,
          organization_id: organization.id,
          company_id: nil,
          action: "organization_module_switch#turned_off",
          record_type: "OrganizationModuleSwitch",
          record_id: switch.id,
          subject_name: "#{organization.name} (#{switch.key})",
          event_category: is_tax_shared_login ? "security" : "configuration",
          metadata: {
            "switch_key" => switch.key,
            "switch_id" => switch.id,
            "before_values" => before_values,
            "after_values" => after_values,
            "reason" => off_reason,
            "off_reason" => off_reason,
            "cascade_source" => OFF_REASON_PREFIX
          }
        )

        cleared_tax_flag
      end

      def clear_legacy_tax_shared_login_flag!(organization:, actor:, off_reason:)
        organization.update!(tax_staff_shared_login_enabled: false)
        AuditLog.record!(
          user: actor,
          organization_id: organization.id,
          company_id: nil,
          action: "organization_module_switch#turned_off",
          record_type: "OrganizationModuleSwitch",
          record_id: nil,
          subject_name: "#{organization.name} (#{OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY})",
          event_category: "security",
          metadata: {
            "switch_key" => OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY,
            "before_values" => { "on" => false, "tax_staff_shared_login_enabled" => true },
            "after_values" => { "on" => false, "tax_staff_shared_login_enabled" => false },
            "reason" => off_reason,
            "off_reason" => off_reason,
            "cascade_source" => OFF_REASON_PREFIX,
            "legacy_flag_only" => true
          }
        )
      end

      def close_company_switches!(organization:, company_switch_ids:, locked_switches:, actor:, now:, off_reason:)
        return [] if company_switch_ids.empty?

        switches_by_id = locked_switches.index_by(&:id)
        targets = company_switch_ids.map { |id| switches_by_id.fetch(id) }
          .sort_by { |sw| [ sw.company_id, sw.key, sw.id ] }

        targets.map do |switch|
          switch.update!(
            turned_off_at: [ now, switch.turned_on_at ].max,
            turned_off_by: actor,
            off_reason: off_reason
          )
          AuditLog.record!(
            user: actor,
            organization_id: organization.id,
            company_id: switch.company_id,
            action: "module_switch#turned_off",
            record_type: "CompanyModuleSwitch",
            record_id: switch.id,
            event_category: "configuration",
            metadata: {
              key: switch.key,
              reason: off_reason,
              cascade_source: OFF_REASON_PREFIX
            }
          )
          switch.id
        end
      end

      def audit_employee_app_revocations!(company:, organization:, actor:, off_reason:, revoked_parts:, activation_ids:)
        AuditLog.record!(
          user: actor,
          organization_id: organization.id,
          company_id: company.id,
          action: EmployeeAppSwitch::AUDIT_ACTION,
          record_type: "Company",
          record_id: company.id,
          subject_name: company.name,
          event_category: "security",
          metadata: {
            reason: off_reason,
            turned_on: [],
            turned_off: revoked_parts,
            revoked_activation_ids: activation_ids,
            cascade_source: OFF_REASON_PREFIX
          }
        )
      end
    end
  end
end
