# frozen_string_literal: true

require "set"

module ReleaseNotes
  # Evaluates server-side visibility rules, unread counts, and one-time major
  # login banner eligibility for a signed-in user.
  #
  # Visibility rule: a person sees a note only if:
  # 1. It belongs to their organization and is published (and approved when client_portal);
  # 2. Its audience matches them (firm_staff for staff, client_portal for client users);
  # 3. Every optional visibility gate (required_capability, platform_module_key,
  #    module_switch_key) is satisfied for them — for staff across at least one
  #    accessible company in the organization, and for client users strictly for
  #    their active company context.
  class Visibility
    MAX_MARK_READ_IDS = 200

    attr_reader :user, :organization, :audience, :company

    def initialize(user:, organization:, audience:, company: nil)
      @user = user
      @organization = organization
      @audience = audience
      @company = company
    end

    def visible_notes
      @visible_notes ||= begin
        return [] unless eligible_context?

        candidates = candidate_notes
        return [] if candidates.empty?

        preload_gates_for(candidates)
        candidates.select { |note| note_visible?(note) }
      end
    end

    def visible_regular_notes
      @visible_regular_notes ||= visible_notes.reject(&:summary?)
    end

    def visible_earlier_changes
      @visible_earlier_changes ||= visible_notes.select(&:summary?)
    end

    def visible?(note)
      return false unless eligible_context? && note.is_a?(ReleaseNote)
      return false unless base_note_visible?(note)

      preload_gates_for([ note ])
      gates_pass?(note)
    end

    def receipts_by_note_id
      return {} unless eligible_context?
      return @receipts_by_note_id if defined?(@receipts_by_note_id)

      note_ids = visible_regular_notes.map(&:id)
      @receipts_by_note_id = if note_ids.empty?
        {}
      else
        ReleaseNoteRead
          .for_user(organization_id: organization.id, user_id: user.id)
          .where(release_note_id: note_ids)
          .pluck(:release_note_id, :read_at, :dismissed_at)
          .each_with_object({}) do |(note_id, read_at, dismissed_at), map|
            map[note_id] = { read_at: read_at, dismissed_at: dismissed_at }
          end
      end
    end

    def note_unread?(note)
      return false if note.summary?
      return false unless note.published_at.present?

      receipts_by_note_id.dig(note.id, :read_at).nil?
    end

    def unread_count
      visible_regular_notes.count { |note| note_unread?(note) }
    end

    def snapshot_unread_note_ids(limit: MAX_MARK_READ_IDS)
      visible_regular_notes
        .select { |note| note_unread?(note) }
        .first(limit)
        .map(&:id)
    end

    def major_banner_note
      visible_regular_notes.find do |note|
        note.major? &&
          note_unread?(note) &&
          receipts_by_note_id.dig(note.id, :dismissed_at).nil?
      end
    end

    def mark_read!(note_ids:)
      return [] unless eligible_context?

      requested_ids = Array(note_ids).first(MAX_MARK_READ_IDS).filter_map do |raw|
        str = raw.to_s.strip
        str.to_i if str.match?(/\A[1-9]\d{0,17}\z/)
      end.uniq
      return [] if requested_ids.empty?

      eligible_ids = visible_regular_notes.map(&:id) & requested_ids
      return [] if eligible_ids.empty?

      ReleaseNoteRead.mark_read!(
        organization_id: organization.id,
        user: user,
        release_note_ids: eligible_ids
      )
      remove_instance_variable(:@receipts_by_note_id) if defined?(@receipts_by_note_id)
      eligible_ids
    end

    def dismiss_major_note!(note_id)
      return nil unless eligible_context?

      note = visible_regular_notes.find { |candidate| candidate.id == note_id && candidate.major? }
      return nil unless note

      ReleaseNoteRead.dismiss_major!(
        organization_id: organization.id,
        user: user,
        note: note
      )
      remove_instance_variable(:@receipts_by_note_id) if defined?(@receipts_by_note_id)
      note
    end

    private

    def eligible_context?
      return false unless user.present? && organization.present? && ReleaseNote::ACTIVE_AUDIENCES.include?(audience)
      return false if audience == "client_portal" && !valid_client_company?

      true
    end

    def valid_client_company?
      company.present? &&
        company.organization_id == organization.id &&
        user.can_access_company?(company.id)
    end

    def evaluated_companies
      @evaluated_companies ||= if audience == "client_portal"
        valid_client_company? ? [ company ] : []
      elsif user.super_admin? && !user.practice_company_id?
        organization.companies.to_a
      else
        ids = user.accessible_company_ids
        ids.empty? ? [] : organization.companies.where(id: ids).to_a
      end
    end

    def evaluation_date
      @evaluation_date ||= PayrollBusinessClock.today
    end

    def candidate_notes
      scope = ReleaseNote.for_organization(organization)
        .for_audience(audience)
        .published
        .includes(:release_note_screenshots)
        .newest_first

      if audience == "client_portal"
        scope = scope.where.not(approved_by_id: nil).where.not(approved_at: nil)
      end

      scope.to_a
    end

    def base_note_visible?(note)
      return false if note.archived?
      return false unless note.organization_id == organization.id
      return false unless note.published? && note.published_at.present? && note.published_at <= Time.current
      return false unless note.audience == audience
      return false if audience == "client_portal" && !note.approved_for_client_portal?

      true
    end

    def note_visible?(note)
      base_note_visible?(note) && gates_pass?(note)
    end

    def module_scope(module_key)
      return nil if module_key.blank?
      return :unknown unless PlatformModuleCatalog::MODULES.key?(module_key)

      PlatformModuleCatalog.scope_of(module_key)
    end

    def employee_portal_feature_key?(switch_key)
      return false unless switch_key.is_a?(String) && switch_key.start_with?("employee_portal.features.")

      feature = switch_key.delete_prefix("employee_portal.features.")
      OperatingProfileCatalog::EMPLOYEE_PORTAL_FEATURES.include?(feature)
    end

    def feature_switch_key?(switch_key)
      switch_key == "client_portal_enabled" ||
        switch_key == "employee_portal_enabled" ||
        switch_key == "subdomain_enabled" ||
        employee_portal_feature_key?(switch_key)
    end

    def preload_gates_for(notes)
      @preloaded_company_switches ||= {}
      @preloaded_org_switches ||= nil
      @preloaded_company_entitlements ||= nil
      @organization_view ||= nil

      company_switch_keys = notes.filter_map(&:module_switch_key).select { |k| ModuleSwitch::KEYS.include?(k) }.uniq
      missing_switch_keys = company_switch_keys - @preloaded_company_switches.keys
      missing_switch_keys.each do |key|
        @preloaded_company_switches[key] = if evaluated_companies.any?
          ModuleSwitch.enabled_company_ids(evaluated_companies, key).to_set
        else
          Set.new
        end
      end

      if @preloaded_org_switches.nil? && notes.any? { |n| OrganizationModuleSwitch::KEYS.include?(n.module_switch_key) }
        @preloaded_org_switches = OrganizationModuleSwitch.for_organization(organization).open.pluck(:key).to_set
      end

      feature_switch_keys = notes.filter_map(&:module_switch_key).select { |k| feature_switch_key?(k) }.uniq
      if feature_switch_keys.any? && evaluated_companies.any?
        preload_operating_profiles!
        preload_client_portal_enabled! if feature_switch_keys.include?("client_portal_enabled")
        if feature_switch_keys.any? { |k| k != "client_portal_enabled" }
          preload_employee_app_activations!
        end
      end

      known_module_keys = notes.filter_map(&:platform_module_key)
        .select { |k| PlatformModuleCatalog::MODULES.key?(k) }
        .uniq
      if known_module_keys.any? && @organization_view.nil?
        @organization_view = PlatformEntitlements.for_organization(organization)
      end

      needs_company_entitlements = known_module_keys.any? { |k| module_scope(k) == :company }
      if needs_company_entitlements && @preloaded_company_entitlements.nil?
        @preloaded_company_entitlements = if evaluated_companies.empty?
          {}
        else
          CompanyEntitlement.current.where(company_id: evaluated_companies.map(&:id)).index_by(&:company_id)
        end
      end
    end

    def preload_operating_profiles!
      return unless @preloaded_operating_profiles.nil?

      profiles = {}
      ClientOperatingProfile.active_on(evaluation_date)
        .where(company_id: evaluated_companies.map(&:id))
        .each do |profile|
          profiles[profile.company_id] ||= profile
        end
      @preloaded_operating_profiles = profiles
    end

    def preload_client_portal_enabled!
      return unless @client_portal_enabled_company_ids.nil?

      enabled = Set.new
      unprofiled = []

      evaluated_companies.each do |comp|
        profile = @preloaded_operating_profiles[comp.id]
        if profile
          enabled << comp.id if profile.client_portal_enabled == true
        elsif comp.client_payroll_approval_required?
          enabled << comp.id
        else
          unprofiled << comp
        end
      end

      if unprofiled.any?
        active_aire_ids = TimeTrackingSource.active
          .where(company_id: unprofiled.map(&:id), source_type: "aire_services")
          .distinct
          .pluck(:company_id)
          .to_set

        still_checking = []
        unprofiled.each do |comp|
          offering = ClientOperatingProfiles::LegacyProfileBuilder
            .new(comp, active_aire_company_ids: active_aire_ids)
            .classify
            .first
          if offering == "payroll_portals"
            enabled << comp.id
          else
            still_checking << comp
          end
        end

        if still_checking.any?
          client_role = User.roles.fetch("client")
          sandbox_ids = still_checking.filter_map do |comp|
            comp.id if comp.sandbox? && comp.active? && comp.test_workspace_ready? && !comp.test_workspace_read_only?
          end
          if sandbox_ids.any?
            CompanyAssignment.active_access
              .joins(:user)
              .where(company_id: sandbox_ids, users: { role: client_role, active: true })
              .where("users.company_id = company_assignments.company_id AND users.practice_company_id = company_assignments.company_id")
              .distinct
              .pluck(:company_id)
              .each { |cid| enabled << cid }
          end

          unarchived_ids = still_checking.filter_map do |comp|
            comp.id if !enabled.include?(comp.id) && comp.test_workspace_archived_at.nil?
          end
          if unarchived_ids.any?
            CompanyAssignment.active_access
              .joins(:user)
              .where(
                company_id: unarchived_ids,
                users: {
                  role: client_role,
                  active: true,
                  practice_company_id: nil,
                  organization_id: organization.id
                }
              )
              .distinct
              .pluck(:company_id)
              .each { |cid| enabled << cid }
          end
        end
      end

      @client_portal_enabled_company_ids = enabled
    end

    def preload_employee_app_activations!
      return unless @preloaded_employee_app_parts.nil?

      parts_by_company = Hash.new { |h, k| h[k] = Set.new }
      candidate_ids = evaluated_companies.filter_map do |comp|
        comp.id if !comp.practice_copy? && @preloaded_operating_profiles.key?(comp.id)
      end

      if candidate_ids.any?
        EmployeeAppActivation.open
          .where(company_id: candidate_ids)
          .pluck(:company_id, :part)
          .each do |company_id, part|
            parts_by_company[company_id] << part
          end
      end

      @preloaded_employee_app_parts = parts_by_company
    end

    def gates_pass?(note)
      return false unless capability_gate_passes?(note.required_capability)
      return false unless organization_gates_pass?(note)

      company_gates_pass?(note)
    end

    def capability_gate_passes?(capability_key)
      return true if capability_key.blank?
      return false unless audience == "firm_staff"

      capability = capability_key.to_sym
      return false unless StaffRolePolicy::CAPABILITY_ROLES.key?(capability)
      return true if StaffRolePolicy.allowed?(user, capability)
      return false unless StaffRolePolicy::DELEGATABLE_CAPABILITIES.include?(capability) && user.accountant?

      delegated_client_management_company_ids.any?
    end

    def delegated_client_management_company_ids
      @delegated_client_management_company_ids ||= begin
        eligible_ids = evaluated_companies.filter_map do |comp|
          comp.id if comp.active? && comp.operating? && comp.test_workspace_archived_at.nil? &&
            comp.organization_id == user.organization_id
        end
        if eligible_ids.empty?
          Set.new
        else
          CompanyAssignment.active_access
            .where(user_id: user.id, company_id: eligible_ids, client_management: true)
            .pluck(:company_id)
            .to_set
        end
      end
    end

    def organization_gates_pass?(note)
      if note.platform_module_key.present?
        scope = module_scope(note.platform_module_key)
        return false if scope == :unknown
        return false if scope == :organization && !organization_view.permits?(note.platform_module_key)
      end

      if note.module_switch_key.present? && OrganizationModuleSwitch::KEYS.include?(note.module_switch_key)
        return false unless open_org_switches.include?(note.module_switch_key)
      end

      true
    end

    def company_gates_pass?(note)
      company_module_key = if note.platform_module_key.present? &&
          module_scope(note.platform_module_key) == :company
        note.platform_module_key
      end

      company_switch_key = if note.module_switch_key.present? &&
          !OrganizationModuleSwitch::KEYS.include?(note.module_switch_key)
        note.module_switch_key
      end

      return true if company_module_key.nil? && company_switch_key.nil?
      return false if evaluated_companies.empty?

      evaluated_companies.any? do |comp|
        company_module_permitted?(comp, company_module_key) &&
          company_switch_on?(comp, company_switch_key)
      end
    end

    def company_module_permitted?(comp, module_key)
      return true if module_key.nil?
      return module_key == "core.payroll" if comp.practice_copy?

      record = (@preloaded_company_entitlements || {})[comp.id]
      PlatformEntitlements::CompanyView.new(comp, record, organization_view).permits?(module_key)
    end

    def company_switch_on?(comp, switch_key)
      return true if switch_key.nil?

      if ModuleSwitch::KEYS.include?(switch_key)
        return (@preloaded_company_switches || {}).fetch(switch_key, Set.new).include?(comp.id)
      end

      case switch_key
      when "client_portal_enabled"
        (@client_portal_enabled_company_ids || Set.new).include?(comp.id)
      when "employee_portal_enabled"
        employee_portal_enabled_for?(comp)
      when "subdomain_enabled"
        subdomain_enabled_for?(comp)
      else
        return false unless employee_portal_feature_key?(switch_key)

        employee_portal_feature_enabled_for?(comp, switch_key)
      end
    end

    def employee_portal_enabled_for?(comp)
      return false if comp.practice_copy?

      profile = (@preloaded_operating_profiles || {})[comp.id]
      return false unless profile&.employee_portal_enabled == true

      parts = (@preloaded_employee_app_parts || {})[comp.id]
      parts&.include?(EmployeeAppSwitch::MASTER) == true && employee_app_runtime_open?(comp)
    end

    def subdomain_enabled_for?(comp)
      return false if comp.practice_copy?

      profile = (@preloaded_operating_profiles || {})[comp.id]
      return false unless profile&.option_value("subdomain_enabled", on: evaluation_date) == true

      parts = (@preloaded_employee_app_parts || {})[comp.id]
      parts&.include?(EmployeeAppSwitch::SUBDOMAIN) == true && employee_app_runtime_open?(comp)
    end

    def employee_portal_feature_enabled_for?(comp, option_key)
      return false if CompanyFeatures::LOCKED_OFF.include?(option_key)
      return false unless employee_portal_enabled_for?(comp)

      profile = (@preloaded_operating_profiles || {})[comp.id]
      return false unless profile&.option_value(option_key, on: evaluation_date) == true

      parts = (@preloaded_employee_app_parts || {})[comp.id]
      parts&.include?(option_key) == true
    end

    def employee_app_runtime_open?(comp)
      if comp.demo?
        return true if EmployeeAppSwitch::Enforcement.verified?
        return false unless EmployeeAppSwitch::Enforcement.waiver_state?

        window = demo_early_access_window
        return false unless window&.covers?(comp, today: evaluation_date) == true

        demo_reader_allowed?(comp)
      else
        live_runtime_allowed?(comp)
      end
    end

    def demo_early_access_window
      return @demo_early_access_window if defined?(@demo_early_access_window)

      @demo_early_access_window = EmployeeAppEarlyAccessWindow.current_for(organization.id)
    end

    def demo_reader_allowed?(comp)
      return @demo_reader_allowed if defined?(@demo_reader_allowed)

      @demo_reader_allowed = EmployeeAppSwitch::Enforcement.demo_reader_allowed?(comp)
    end

    def live_runtime_allowed?(comp)
      return @live_runtime_allowed if defined?(@live_runtime_allowed)

      @live_runtime_allowed = EmployeeAppSwitch::Enforcement.live_runtime_allowed?(comp)
    end

    def organization_view
      @organization_view ||= PlatformEntitlements.for_organization(organization)
    end

    def open_org_switches
      @preloaded_org_switches ||= OrganizationModuleSwitch.for_organization(organization).open.pluck(:key).to_set
    end
  end
end
