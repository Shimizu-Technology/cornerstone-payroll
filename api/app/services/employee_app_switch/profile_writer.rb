# frozen_string_literal: true

module EmployeeAppSwitch
  # Writes switch values from today forward. These switches open or close
  # employee access and never change a payroll calculation, so unlike the
  # operating profile editor they take effect today rather than at the start
  # of a draft pay period. Call under the company lock.
  #
  # Each written row gets the editor's own audit (client_operating_profile.
  # update, with before and after values), so operating_profiles:parity
  # still explains every version:
  # - the version in effect today is split at today (a new, next-numbered
  #   version), or amended when it already starts today;
  # - a version 1 baseline that starts today moves to yesterday first, as
  #   the editor does, so the baseline itself never changes;
  # - later scheduled versions get the same values in place.
  # Turning on refuses to split ahead of a scheduled version, which would
  # number versions out of date order. Turning off always proceeds, and
  # revokes the part's activation (EmployeeAppActivation) even when no row
  # changes, so a part turned off can't come back through a profile write.
  # A split ahead of a scheduled version still takes the next number; its
  # audit names the version it came from (parent_version) so parity replays
  # it from there. Locked forthcoming switches are written off on every row
  # it touches.
  #
  # It also turns the client portal off (client_portal_enabled: false) for a
  # plan downgrade, clearing the lifecycle mode's activation on each row it
  # writes. Turning the client portal on stays with the profile editor.
  # Settings that depend on a portal stay as they were, dormant.
  #
  # Turning a part on re-reads the company's entitlements under the caller's
  # locks (Organization FOR SHARE, then Company) and refuses it without
  # Portals & HR while the plan is enforced. Turning off never checks, so a
  # downgrade or kill switch always goes through.
  class ProfileWriter
    CLIENT_PORTAL = "client_portal_enabled"
    WRITABLE_KEYS = (KEYS + [ CLIENT_PORTAL ]).freeze
    def self.apply!(company:, actor:, values:, reason:, today: PayrollBusinessClock.today)
      new(company: company, actor: actor, values: values, reason: reason, today: today).apply!
    end

    def initialize(company:, actor:, values:, reason:, today:)
      @company = company
      @actor = actor
      @values = values.stringify_keys.slice(*WRITABLE_KEYS)
      @reason = reason
      @today = today
      if @values.key?(CLIENT_PORTAL) && @values[CLIENT_PORTAL] != false
        raise Invalid, "Turn the client portal on from the operating profile editor."
      end
    end

    def apply!
      require_entitled! if turning_on?
      profiles = @company.client_operating_profiles.order(:effective_on, :version, :id).lock.to_a
      profiles = [ create_baseline! ] if profiles.empty?

      current = profiles.find { |profile| profile.effective_on <= @today && (profile.ends_on.nil? || profile.ends_on >= @today) }
      later = profiles.select { |profile| profile.effective_on > @today }
      if current.nil? && later.empty?
        raise Invalid, "This company's operating profile has no version for today. Ask support to repair it before changing the switch."
      end

      written = []
      written << write_today!(current, profiles, later) if current
      later.each { |profile| written << amend!(profile) }
      revoke_turned_off!
      written.compact
    end

    private

    def turning_on?
      @values.value?(true)
    end

    # Callers hold Organization FOR SHARE already (EmployeeAppSwitch::Update),
    # so this acquire is a no-op there and raises rather than upgrading a
    # weaker held lock.
    def require_entitled!
      OrganizationLock.acquire!(@company.organization_id, mode: "FOR SHARE")
      @values.each { |key, value| PlatformEntitlements.require_switch!(@company, key) if value == true }
    end

    def closing_client_portal?
      @values[CLIENT_PORTAL] == false
    end

    def revoke_turned_off!
      parts = @values.slice(*KEYS).select { |_key, value| value == false }.keys
      return if parts.empty?

      EmployeeAppActivation.revoke!(company: @company, parts: parts, actor: @actor, reason: @reason)
    end

    def create_baseline!
      ClientOperatingProfile.create!(ClientOperatingProfiles::LegacyProfileBuilder.baseline_attributes_for(@company, before: @today))
    end

    def write_today!(current, profiles, later)
      before = OperatingProfileCatalog.values_for(current, on: @today)
      return if merged_values(before) == before
      return amend!(current) if current.effective_on == @today && current.version > 1

      if later.any? && turning_on?
        raise Invalid, "A change to this company's operating profile is scheduled for #{later.first.effective_on.iso8601}. " \
          "Turn this on after that date."
      end

      # A version 1 baseline itself never changes: the new version carries
      # what payroll resolved from it (BaselineSplit), audited below.
      after = merged_values(ClientOperatingProfiles::BaselineSplit.values(company: @company, baseline: current,
        values: before, on: @today))
      version = profiles.map(&:version).max + 1
      ends_on = current.ends_on
      if current.effective_on == @today
        current.update!(effective_on: @today - 1, ends_on: @today - 1)
      else
        current.update!(ends_on: @today - 1)
      end
      profile = @company.client_operating_profiles.create!(
        **profile_attributes(current, after, before),
        **current.carried_provenance,
        effective_on: @today,
        ends_on: ends_on,
        version: version,
        # The newest version carries the editor's optimistic lock forward.
        lock_version: later.empty? ? current.lock_version : 0,
        changed_by: @actor,
        reason: @reason,
        confirmed_at: current.confirmed_at,
        # The switch never changes the lifecycle mode, so its activation
        # carries forward; without it a client-managed company reads as
        # approval-first.
        **lifecycle_activation(current)
      )
      parent_version = current.version if later.any? || version != current.version + 1
      audit!(profile, before, after, amended: false, parent_version: parent_version)
      profile
    end

    def amend!(profile)
      before = OperatingProfileCatalog.values_for(profile)
      after = merged_values(before)
      return if after == before

      attributes = profile_attributes(profile, after, before)
      attributes.merge!(cleared_lifecycle_activation) if closing_client_portal?
      profile.update!(**attributes, changed_by: @actor, reason: @reason)
      audit!(profile, before, after, amended: true)
      profile
    end

    def lifecycle_activation(profile)
      return cleared_lifecycle_activation if closing_client_portal?

      {
        lifecycle_mode_activated_at: profile.lifecycle_mode_activated_at,
        lifecycle_mode_activation_failed_at: profile.lifecycle_mode_activation_failed_at,
        lifecycle_mode_activation_blockers: profile.lifecycle_mode_activation_blockers
      }
    end

    def cleared_lifecycle_activation
      { lifecycle_mode_activated_at: nil, lifecycle_mode_activation_failed_at: nil, lifecycle_mode_activation_blockers: {} }
    end

    def merged_values(before)
      locked_defaults = CompanyFeatures::LOCKED_OFF.index_with { |key| OperatingProfileCatalog.locked_default_for(key) }
      before.merge(@values).merge(locked_defaults)
    end

    def profile_attributes(profile, after, before)
      errors = OperatingProfileCatalog.change_errors(after, before: before)
      raise Invalid, errors.to_sentence if errors.present?

      OperatingProfileCatalog.attributes_from(after, inherit_workbook_defaults: profile.inherits_legacy_workbook_defaults?,
        previous: profile, before: before, explicit_keys: profile.legacy_pinned ? [] : profile.explicit_override_keys)
    end

    def audit!(profile, before, after, amended:, parent_version: nil)
      changed = after.keys.reject { |key| after.fetch(key) == before.fetch(key) }
      who = @actor ? { user: @actor } : { actor: AuditActor.system_job(self.class.name), user: nil }
      metadata = {
        version: profile.version, effective_on: profile.effective_on.iso8601, reason: @reason, amended: amended,
        source: "employee_app_switch", changed_fields: changed,
        before_values: before.slice(*changed), after_values: after.slice(*changed)
      }
      metadata[:parent_version] = parent_version if parent_version
      AuditLog.record!(
        **who, company_id: @company.id, organization_id: @company.organization_id,
        action: ClientOperatingProfiles::UpdateService::AUDIT_ACTION, record_type: profile.class.name, record_id: profile.id,
        subject_name: @company.name, event_category: "configuration",
        metadata: metadata
      )
    end
  end
end
