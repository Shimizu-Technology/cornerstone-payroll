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

        CompanyFeatures.with_cache do
          preload_gates_for(candidates)
          candidates.select { |note| note_visible?(note) }
        end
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

      CompanyFeatures.with_cache do
        preload_gates_for([ note ])
        gates_pass?(note)
      end
    end

    def read_record
      return nil unless eligible_context?
      return @read_record if defined?(@read_record)

      @read_record = ReleaseNoteRead.for_user_and_audience(
        organization_id: organization.id,
        user_id: user.id,
        audience: audience
      ).first
    end

    def last_seen_at
      read_record&.last_seen_at
    end

    def note_unread?(note)
      return false if note.summary?
      return false unless note.published_at.present?

      last_seen_at.nil? || note.published_at > last_seen_at
    end

    def unread_count
      visible_regular_notes.count { |note| note_unread?(note) }
    end

    def major_banner_note
      dismissed_id = read_record&.dismissed_major_note_id
      dismissed_at = read_record&.dismissed_major_at

      visible_regular_notes.find do |note|
        note.major? &&
          note_unread?(note) &&
          note.id != dismissed_id &&
          (dismissed_at.nil? || note.published_at > dismissed_at)
      end
    end

    def mark_all_read!
      return nil unless eligible_context?

      latest_published = visible_regular_notes.filter_map(&:published_at).max
      @read_record = ReleaseNoteRead.mark_all_seen!(
        organization_id: organization.id,
        user: user,
        audience: audience,
        seen_at: latest_published || Time.current
      )
    end

    def dismiss_major_note!(note_id)
      return nil unless eligible_context?

      note = visible_regular_notes.find { |candidate| candidate.id == note_id && candidate.major? }
      return nil unless note

      @read_record = ReleaseNoteRead.dismiss_major!(
        organization_id: organization.id,
        user: user,
        audience: audience,
        note: note
      )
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
      else
        ids = user.accessible_company_ids
        ids.empty? ? [] : organization.companies.where(id: ids).to_a
      end
    end

    def candidate_notes
      scope = ReleaseNote.for_organization(organization)
        .for_audience(audience)
        .published
        .newest_first

      if audience == "client_portal"
        scope = scope.where.not(approved_by_id: nil).where.not(approved_at: nil)
      end

      scope.to_a
    end

    def base_note_visible?(note)
      return false unless note.organization_id == organization.id
      return false unless note.published? && note.published_at.present?
      return false unless note.audience == audience
      return false if audience == "client_portal" && !note.approved_for_client_portal?

      true
    end

    def note_visible?(note)
      base_note_visible?(note) && gates_pass?(note)
    end

    def preload_gates_for(notes)
      @preloaded_company_switches ||= {}
      @preloaded_org_switches ||= nil
      @preloaded_company_entitlements ||= nil
      @organization_view ||= nil

      company_switch_keys = notes.filter_map(&:module_switch_key).select { |k| ModuleSwitch::KEYS.include?(k) }.uniq
      missing_switch_keys = company_switch_keys - @preloaded_company_switches.keys
      if missing_switch_keys.any? && evaluated_companies.any?
        company_ids = evaluated_companies.map(&:id)
        open_rows = CompanyModuleSwitch.open.where(company_id: company_ids, key: missing_switch_keys).pluck(:key, :company_id)
        by_key = Hash.new { |h, k| h[k] = Set.new }
        open_rows.each { |key, cid| by_key[key] << cid }
        missing_switch_keys.each do |key|
          allowed_ids = evaluated_companies.filter_map do |comp|
            comp.id if by_key[key].include?(comp.id) && ModuleSwitch.key_allowed_for_company?(comp, key)
          end
          @preloaded_company_switches[key] = allowed_ids.to_set
        end
      elsif missing_switch_keys.any?
        missing_switch_keys.each { |key| @preloaded_company_switches[key] = Set.new }
      end

      if @preloaded_org_switches.nil? && notes.any? { |n| OrganizationModuleSwitch::KEYS.include?(n.module_switch_key) }
        @preloaded_org_switches = OrganizationModuleSwitch.for_organization(organization).open.pluck(:key).to_set
      end

      needs_entitlements = notes.any? { |n| n.platform_module_key.present? }
      if needs_entitlements && @organization_view.nil?
        @organization_view = PlatformEntitlements.for_organization(organization)
      end

      needs_company_entitlements = notes.any? do |n|
        n.platform_module_key.present? && PlatformModuleCatalog.scope_of(n.platform_module_key) == :company
      end
      if needs_company_entitlements && @preloaded_company_entitlements.nil?
        @preloaded_company_entitlements = if evaluated_companies.empty?
          {}
        else
          CompanyEntitlement.current.where(company_id: evaluated_companies.map(&:id)).index_by(&:company_id)
        end
      end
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
      if note.platform_module_key.present? && PlatformModuleCatalog.scope_of(note.platform_module_key) == :organization
        return false unless organization_view.permits?(note.platform_module_key)
      end

      if note.module_switch_key.present? && OrganizationModuleSwitch::KEYS.include?(note.module_switch_key)
        return false unless open_org_switches.include?(note.module_switch_key)
      end

      true
    end

    def company_gates_pass?(note)
      company_module_key = if note.platform_module_key.present? &&
          PlatformModuleCatalog.scope_of(note.platform_module_key) == :company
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

      features = CompanyFeatures.for(comp)
      case switch_key
      when "client_portal_enabled"
        features.client_portal_enabled?
      when "employee_portal_enabled"
        features.employee_portal_enabled?
      when "subdomain_enabled"
        features.subdomain_enabled?
      else
        if switch_key.start_with?("employee_portal.features.")
          features.employee_portal_feature?(switch_key.delete_prefix("employee_portal.features."))
        else
          false
        end
      end
    end

    def organization_view
      @organization_view ||= PlatformEntitlements.for_organization(organization)
    end

    def open_org_switches
      @preloaded_org_switches ||= OrganizationModuleSwitch.for_organization(organization).open.pluck(:key).to_set
    end
  end
end
