# frozen_string_literal: true

module ClientOperatingProfiles
  # Saves an operating profile change as a new effective-dated version (or
  # amends a scheduled one), under Organization FOR SHARE then Company.
  #
  # Firm-defaultable settings (PlatformConfigCatalog) also carry provenance:
  # - reset_override_keys (Reset to inherited) and adopt_firm_defaults (all of
  #   them) are the only ways a version stops being legacy-pinned. Unpinning
  #   keeps every other firm-defaultable setting as an explicit override at
  #   the value it resolves to now (and the workbook schedule marker unless
  #   the overtime pair is reset), so a reset changes nothing else.
  # - on an unpinned version, editing a firm-defaultable setting makes it (and
  #   its coupled partner, at its resolved value) an explicit override.
  # - a reset or adoption alone may take effect today: it amends a version
  #   after the first that starts today, or writes a new version, only when no
  #   version is scheduled later and the pay-calculation values payroll
  #   resolves stay the same on every affected pay period (every period for an
  #   amendment, calculated or later ones for a new version). Otherwise it
  #   starts at a draft pay period, like any other change. A version 1
  #   baseline or a version that started before today is never amended.
  # - a provenance-only version stores the same options as its parent; its
  #   audit says provenance_only and records the resolved values it changed
  #   (resolved_before_values / resolved_after_values), so
  #   operating_profiles:parity keeps replaying stored options.
  # - a change to nothing but TodayForwardWriter::KEYS (settings pay never
  #   reads) may start today. Saved with anything else, it follows the
  #   draft pay period rule above and the whole save is refused without one.
  class UpdateService
    class Invalid < StandardError; end
    class Forbidden < StandardError; end
    class Conflict < StandardError; end

    AUDIT_ACTION = "client_operating_profile.update"
    PROFILE_SWITCH_IDS = (OperatingProfileCatalog::M4_TO_M6_TOGGLE_IDS | EmployeeAppSwitch::KEYS).freeze
    # Profile flags that turn on a plan-gated module (Portals & HR).
    ENTITLEMENT_GATED_IDS = ([ EmployeeAppSwitch::ProfileWriter::CLIENT_PORTAL ] | EmployeeAppSwitch::KEYS).freeze
    LIFECYCLE_MODE = "client_portal.employee_lifecycle_mode"
    PHONE_SIGN_IN = "employee_portal.phone_sign_in"

    def initialize(company:, actor:, effective_on:, changes:, reason:, lock_version:, reset_override_keys: nil,
      adopt_firm_defaults: false)
      @company = company
      @actor = actor
      @effective_on = effective_on
      @changes = changes
      @reason = reason
      @lock_version = lock_version
      @reset_override_keys = reset_override_keys
      @adopt_firm_defaults = adopt_firm_defaults
    end

    def call
      validate_request!
      check_phone_sign_in!
      Company.transaction(requires_new: true) do
        # Organization FOR SHARE before the company, matching the entitlement
        # writers, so the re-read in save_profile! sees a committed plan.
        OrganizationLock.acquire!(@company.organization_id, mode: "FOR SHARE")
        @company.lock!
        reload_actor!
        authorize!
        previous = @company.client_operating_profiles.history_order.first
        unless @lock_version == (previous&.lock_version || 0)
          raise Conflict, "The operating profile changed. Reload the latest version before saving."
        end
        confirm_phone_sign_in_check!

        blocked = blocked_lifecycle_revert_profile
        next save_profile!(blocked, amend: true) if blocked
        next save_provenance_today!(previous) if provenance_only? && @effective_on == PayrollBusinessClock.today

        next save_today_forward! if today_forward_only? && @effective_on == PayrollBusinessClock.today

        # Reset keys count as changes, so a lifecycle rollback riding with a
        # reset never takes the immediate-rollback or failed-activation amend.
        dates = EffectiveDates.new(company: @company, latest: previous, changed_keys: (@changes.keys + @reset_keys).uniq,
          changes: @changes)
        validate_dates!(dates)
        previous ||= create_baseline!
        save_profile!(previous, amend: dates.amend?(@effective_on))
      end
    end

    private

    # Phone sign-in turns on only once a phone sign-up works at Clerk and its
    # password can't be reset by text. It calls Clerk, so it runs before any
    # lock, for someone allowed to make the change (checked again under them).
    # A save that starts today can turn on today's version and any scheduled
    # one, so it's skipped only when all of them already have it on.
    def check_phone_sign_in!
      return unless @changes[PHONE_SIGN_IN] == true

      authorize!
      return if phone_sign_in_on_from_today?

      result = PhoneSignInReadiness.check
      raise Invalid, "Phone sign-in can't be turned on yet. #{result.problem}" unless result.ready?

      @phone_sign_in_checked = true
    end

    # Under the company's lock: if the check was skipped because the setting
    # was already on, and another save has turned it off since, stop.
    def confirm_phone_sign_in_check!
      return if @changes[PHONE_SIGN_IN] != true || @phone_sign_in_checked || phone_sign_in_on_from_today?

      raise Conflict, "The operating profile changed. Reload the latest version before saving."
    end

    def phone_sign_in_on_from_today?
      # Uncached: the second read, under the lock, must not replay the first.
      versions = ClientOperatingProfile.uncached do
        @company.client_operating_profiles.where("ends_on IS NULL OR ends_on >= ?", PayrollBusinessClock.today).to_a
      end
      versions.any? && versions.all? { |version| version.option_value(PHONE_SIGN_IN) == true }
    end

    def provenance_only?
      @changes.empty?
    end

    def today_forward_only?
      @reset_keys.empty? && TodayForwardWriter.only?(@changes.keys)
    end

    def save_today_forward!
      require_setting_modules!
      TodayForwardWriter.new(company: @company, actor: @actor, changes: @changes, reason: @reason.strip,
        lock_version: @lock_version, today: @effective_on).call
    end

    def validate_dates!(dates)
      dates.validate!(@effective_on)
    rescue Invalid
      raise unless @effective_on == PayrollBusinessClock.today && (@changes.keys & TodayForwardWriter::KEYS).any?

      raise Invalid, "Nothing was saved. Phone sign-in, former employee access and the year-end contact can start today only when " \
        "you save them on their own. Save the other changes separately, from the start of a draft pay period."
    end

    # A reset or adoption alone, effective today. See the class comment.
    def save_provenance_today!(latest)
      if latest && latest.effective_on > @effective_on
        raise Invalid, "A change to this company's operating profile is scheduled for #{latest.effective_on.iso8601}. " \
          "Reset settings from a draft pay period start on or after that date."
      end
      if latest&.ends_on && latest.ends_on < @effective_on
        raise Invalid, "This company's operating profile has no version for today. Ask support to repair it before changing settings."
      end

      # Only a backfilled baseline moves aside for a version starting the same
      # day (its settings kept on yesterday); any other first version stays.
      if latest&.version == 1 && latest.effective_on == @effective_on &&
          !(latest.changed_by_id.nil? && latest.reason == LegacyProfileBuilder::BACKFILL_REASON)
        raise Invalid, "This company's first operating profile version starts today. Reset settings from a later draft pay period start."
      end

      @immediate_periods = @company.pay_periods.where(end_date: @effective_on..).order(:id).lock.to_a
      previous = latest || create_baseline!
      # With no saved version before this save, compare against what payroll
      # resolved without one, not the baseline just created.
      save_profile!(previous, amend: previous.version > 1 && previous.effective_on == @effective_on, immediate: true,
        resolved_before: latest)
    end

    # A reset or adoption (adopt fills @reset_keys) never rides the in-place
    # lifecycle rollback: it follows the dated-version rules instead.
    def blocked_lifecycle_revert_profile
      return if @reset_keys.any?
      return unless @changes == { "client_portal.employee_lifecycle_mode" => "approval_first" }

      active = @company.client_operating_profiles.active_on(PayrollBusinessClock.today).first
      return unless active&.effective_on == @effective_on && active.client_portal_enabled? &&
        active.option_value("client_portal.employee_lifecycle_mode") == "client_managed" &&
        active.lifecycle_mode_activated_at.nil? && active.lifecycle_mode_activation_failed_at.present?

      active
    end

    def validate_request!
      unless @effective_on.is_a?(String) && @effective_on.match?(/\A\d{4}-\d{2}-\d{2}\z/)
        raise Invalid, "Enter an effective date in YYYY-MM-DD format."
      end
      @effective_on = Date.iso8601(@effective_on)
      raise Invalid, "Provide a valid lock_version." unless @lock_version.is_a?(Integer) && @lock_version >= 0
      raise Invalid, "Enter a reason for the change." unless @reason.is_a?(String) && @reason.strip.present?
      validate_provenance_request!
      unless (@changes.is_a?(Hash) && @changes.present?) || @reset_keys.any?
        raise Invalid, "Provide at least one setting to change."
      end

      raise Invalid, "changes must be an object of settings." unless @changes.is_a?(Hash)

      @changes = @changes.stringify_keys
      @entries = @changes.keys.map do |key|
        OperatingProfileCatalog.find(key) || raise(Invalid, "Unknown operating profile setting: #{key}")
      end
      @reset_keys -= PlatformConfigCatalog.coupled_keys(@changes.keys) if @adopt_firm_defaults
      if (@reset_keys & @changes.keys).any?
        raise Invalid, "Reset a setting to inherited or change it, not both."
      end
    rescue Date::Error
      raise Invalid, "Enter a valid effective date."
    end

    def validate_provenance_request!
      unless @adopt_firm_defaults == true || @adopt_firm_defaults == false || @adopt_firm_defaults.nil?
        raise Invalid, "adopt_firm_defaults must be true or false."
      end
      reset = @reset_override_keys
      unless reset.nil? || (reset.is_a?(Array) && reset.all?(String))
        raise Invalid, "reset_override_keys must be a list of settings."
      end
      unknown = Array(reset) - PlatformConfigCatalog::SETTING_KEYS
      raise Invalid, "#{unknown.first} can't be reset to inherited." if unknown.any?

      @reset_keys = PlatformConfigCatalog.coupled_keys(Array(reset))
      @reset_keys = PlatformConfigCatalog::SETTING_KEYS.dup if @adopt_firm_defaults
      @changes = {} if @changes.nil? && @reset_keys.any?
    end

    def reload_actor!
      @actor = User.lock.find_by(id: @actor&.id)
      @company.company_assignments.where(user_id: @actor&.id).lock.load
    end

    def authorize!
      unless @actor&.payroll_access_allowed? && @actor.can_access_company?(@company.id) &&
          StaffRolePolicy.allowed?(@actor, :payroll_operations)
        raise Forbidden, "Payroll operations access to this client is required."
      end

      unless TestWorkspaceAccessPolicy.allowed?(user: @actor, company: @company, request_method: "PATCH",
          capability: :payroll_operations)
        raise Forbidden, @company.demo? ? Company::DEMO_ACCESS_DENIED_MESSAGE : "Your test workspace access does not allow this action."
      end
      if @company.test_workspace? && !@company.test_workspace_ready?
        raise Conflict, "This test workspace is still being prepared."
      end

      editable = OperatingProfileCatalog.editable_keys_for(user: @actor, company: @company)
      @reset_keys.each do |key|
        unless editable.include?(key)
          raise Forbidden, "You do not have permission to change #{OperatingProfileCatalog.fetch(key).label}."
        end
      end
      @entries.each do |entry|
        unless editable.include?(entry.id)
          raise Forbidden, "You do not have permission to change #{entry.label}."
        end

        if OperatingProfileCatalog.locked_milestone_for(entry)
          locked_default = OperatingProfileCatalog.locked_default_for(entry.id)
          if !PROFILE_SWITCH_IDS.include?(entry.id) || @changes.fetch(entry.id) != locked_default
            if EmployeeAppSwitch::KEYS.include?(entry.id)
              raise Invalid, "#{entry.label} is locked here. Turn it on from the Employee app switch screen."
            end
            raise Invalid, "#{entry.label} is locked until its milestone launches."
          end
        end
      end
    end

    def create_baseline!
      # A company may have opened its first run on the day the change begins.
      # Give its legacy baseline a non-overlapping interval in that case.
      ClientOperatingProfile.create!(LegacyProfileBuilder.baseline_attributes_for(@company, before: @effective_on))
    end

    def save_profile!(previous, amend:, immediate: false, resolved_before: previous)
      before = OperatingProfileCatalog.values_for(previous, on: @effective_on)
      base = amend ? before : BaselineSplit.values(company: @company, baseline: previous, values: before, on: @effective_on)
      after = base.merge(@changes)
      require_entitled!(before, after)
      provenance = next_provenance(previous)
      materialize_coupled_partners!(previous, after, provenance)
      apply_workbook_overtime_defaults(previous, after, provenance)
      # A switch the Employee app switch turned on (M4-9d) may stay on through
      # an ordinary profile edit; every other forthcoming switch stays at its locked default.
      if PROFILE_SWITCH_IDS.any? { |key| after[key] != OperatingProfileCatalog.locked_default_for(key) && !switch_kept_on?(key, before, after) }
        raise Invalid, "All forthcoming feature switches must be off."
      end
      errors = OperatingProfileCatalog.change_errors(after, before: before)
      raise Invalid, errors.to_sentence if errors.present?
      changed_fields = after.keys.reject { |key| after.fetch(key) == before.fetch(key) }
      inherit_workbook_defaults = previous.inherits_legacy_workbook_defaults? &&
        intake_rules_format(after) == "cornerstone_workbook" &&
        ((@changes.keys | @reset_keys) & OperatingProfileCatalog::WORKBOOK_DEFAULT_KEYS).empty?
      provenance[:explicit_override_keys] -= OperatingProfileCatalog::WORKBOOK_DEFAULT_KEYS if inherit_workbook_defaults
      # Resetting the overtime pair leaves the workbook schedule marker too.
      provenance_changed = provenance != previous.carried_provenance.merge(explicit_override_keys: previous.explicit_override_keys.sort) ||
        (previous.inherits_legacy_workbook_defaults? && (@reset_keys & OperatingProfileCatalog::WORKBOOK_DEFAULT_KEYS).any?)
      # A baseline split's own carried values aren't a change anyone asked for.
      # Resetting the payday rule (or adopting firm defaults) on a company that
      # predates it ends its stored baseline on the effective date, so it
      # inherits from then on and keeps no_shift before it.
      clears_payday_baseline = @company.payday_rule_baseline_on(@effective_on).present? &&
        @reset_keys.include?(PaydayRule::RULE_SETTING)
      raise Invalid, "Change at least one setting before saving." if after == base && !provenance_changed && !clears_payday_baseline

      lifecycle_attrs = resolve_lifecycle_activation_attributes!(previous: previous, before: before, after: after)
      attributes = OperatingProfileCatalog.attributes_from(after, inherit_workbook_defaults: inherit_workbook_defaults,
        previous: previous, before: before, explicit_keys: provenance[:legacy_pinned] ? [] : provenance[:explicit_override_keys])
        .merge(lifecycle_attrs)
        .merge(provenance)
      candidate = ResolvedSettings.candidate(previous, attributes.merge(
        effective_on: @effective_on, ends_on: amend ? previous.ends_on : nil,
        version: amend ? previous.version : next_version, changed_by_id: @actor.id, reason: @reason.strip
      ))
      baseline_until_before = @company.payday_rule_baseline_until
      # The cutover is written between the before and after resolutions, so
      # the candidate resolves with it; the transaction undoes it on refusal.
      resolved = check_resolution!(previous, candidate, amend: amend, immediate: immediate, resolved_before: resolved_before,
        before_candidate: clears_payday_baseline ? -> { @company.update_column(:payday_rule_baseline_until, @effective_on) } : nil)
      before_provenance = { legacy_pinned: previous.legacy_pinned, explicit_override_keys: Array(previous.explicit_override_keys).dup }
      # An amendment rewrites previous in place; compare against its options as they were.
      previous_options = previous.options.deep_dup
      attributes.merge!(changed_by: @actor, reason: @reason.strip)
      profile = if amend
        previous.update!(**attributes)
        previous
      else
        append_profile!(previous, attributes)
      end
      # A version that doesn't follow its parent's number names the parent, so
      # operating_profiles:parity replays it from there.
      metadata = {
        version: profile.version, effective_on: profile.effective_on.iso8601, reason: profile.reason,
        amended: amend, changed_fields: changed_fields, before_values: before.slice(*changed_fields), after_values: after.slice(*changed_fields)
      }
      metadata[:parent_version] = previous.version unless amend || profile.version == previous.version + 1
      materialized = OperatingProfileCatalog::FOLLOWS_DEFAULT_IDS.select do |key|
        !OperatingProfileCatalog.option_stored?(previous_options, key) && OperatingProfileCatalog.option_stored?(profile.options, key)
      end - changed_fields
      metadata[:materialized_values] = after.slice(*materialized) if materialized.any?
      if clears_payday_baseline
        metadata[:payday_rule_baseline_until] = { before: baseline_until_before&.iso8601, after: @effective_on.iso8601 }
      end
      # Setting a value the baseline already stores, but the split would have
      # resolved differently (a workbook tip default, say), changes no stored
      # field. Record what it changed from the resolved values instead.
      if provenance_changed
        metadata.merge!(
          legacy_pinned: { before: before_provenance.fetch(:legacy_pinned), after: profile.legacy_pinned },
          explicit_override_keys: { before: before_provenance.fetch(:explicit_override_keys), after: profile.explicit_override_keys },
          reset_override_keys: @reset_keys, adopt_firm_defaults: @adopt_firm_defaults == true
        )
      end
      if changed_fields.empty? && !amend && previous.legacy_workbook_baseline? && after != base
        resolved_fields = after.keys.reject { |key| after.fetch(key) == base.fetch(key) }
        metadata.merge!(baseline_split: true, resolved_before_values: base.slice(*resolved_fields),
          resolved_after_values: after.slice(*resolved_fields))
      elsif provenance_changed || clears_payday_baseline
        # Provenance changes stored options no further, so parity replays the
        # parent's; the resolved values it changed are recorded apart.
        metadata.merge!(provenance_only: changed_fields.empty?, resolved_before_values: resolved.fetch(:before),
          resolved_after_values: resolved.fetch(:after))
      end
      AuditLog.record!(
        user: @actor, company_id: @company.id, organization_id: @company.organization_id,
        action: AUDIT_ACTION, record_type: profile.class.name, record_id: profile.id,
        subject_name: @company.name, event_category: "configuration",
        metadata: metadata
      )
      profile
    end

    # Turning the client portal (or an employee app part) on, today or in a
    # scheduled version, needs Portals & HR while the plan is enforced, and so
    # does switching to client-managed lifecycle mode, even where the portal
    # stayed on through a downgrade. Turning things off, or editing other
    # settings around a flag that's already on, never does.
    #
    # Overriding a firm-defaultable setting its owning module covers (the
    # portal preferences) needs that module too; setting it back to the
    # platform default, or resetting it to inherited, never does.
    def require_entitled!(before, after)
      ENTITLEMENT_GATED_IDS.each do |key|
        PlatformEntitlements.require_switch!(@company, key) if after[key] == true && before[key] != true
      end
      if after[LIFECYCLE_MODE] == "client_managed" && before[LIFECYCLE_MODE] != "client_managed"
        PlatformEntitlements.require_switch!(@company, EmployeeAppSwitch::ProfileWriter::CLIENT_PORTAL)
      end
      require_setting_modules!
    end

    def require_setting_modules!
      @changes.each do |key, value|
        option = PlatformConfigCatalog.option_for(key)
        next unless option && option.owning_module != "core.payroll"
        next if value == PlatformConfigCatalog.platform_default(key)

        PlatformEntitlements.require_module!(@company, option.owning_module)
      end
    end

    def next_version
      @company.client_operating_profiles.maximum(:version).to_i + 1
    end

    # legacy_pinned and explicit_override_keys for the version being written.
    def next_provenance(previous)
      keys = Array(previous.explicit_override_keys)
      pinned = previous.legacy_pinned
      if @reset_keys.any?
        # Unpinning keeps every other setting where it resolves now.
        keys |= PlatformConfigCatalog::SETTING_KEYS if pinned
        keys -= @reset_keys
        pinned = false
      end
      keys |= PlatformConfigCatalog.coupled_keys(@changes.keys & PlatformConfigCatalog::SETTING_KEYS) unless pinned
      { legacy_pinned: pinned, explicit_override_keys: keys.sort }
    end

    # A coupled setting becoming an explicit override on an unpinned version
    # takes its partner at the value payroll resolves for it now, not a stale
    # stored one: an intake setting through the version's intake format
    # (PayrollIntake::EffectiveSettings), so an inherited workbook schedule
    # (source_reports on semimonthly and monthly) isn't swapped for the
    # platform default.
    def materialize_coupled_partners!(previous, after, provenance)
      return if provenance[:legacy_pinned]

      resolver = PlatformConfigResolver.new(company: @company, profile: previous, as_of: @effective_on)
      format = previous.effective_intake_rules_format
      intake = if format.present? && PayrollIntake::Registry.keys.include?(format)
        PayrollIntake::EffectiveSettings.for(company: @company, source_type: format, on: @effective_on, preloaded_profile: previous)
      end
      PlatformConfigCatalog.coupled_keys(@changes.keys & PlatformConfigCatalog::SETTING_KEYS).each do |key|
        next if @changes.key?(key) || resolver.explicit?(key)

        intake_field = ResolvedSettings::INTAKE_FIELDS[key]
        after[key] = intake_field && intake ? intake.public_send(intake_field) : resolver.resolve(key).value
      end
    end

    # Resolved values before and after, checked where this version applies:
    # - a reset leaves every other firm-defaultable setting as it resolves now;
    # - the overtime pair stays compatible (29 CFR 778.104) on this date and
    #   on each later firm default date;
    # - a reset or adoption effective today leaves the pay-calculation values
    #   payroll resolves unchanged on every period it would reach (every
    #   period for an amendment; calculated or later ones for a new version).
    # before_candidate: run after the before resolution and ahead of the
    # candidate's (the payday baseline cutover).
    def check_resolution!(previous, candidate, amend:, immediate:, resolved_before:, before_candidate: nil)
      sources = ResolvedSettings.source_types(@company, previous, candidate)
      before = ResolvedSettings.values(company: @company, profile: resolved_before, source_types: sources, on: @effective_on)
      before_candidate&.call
      after = ResolvedSettings.values(company: @company, profile: candidate, source_types: sources, on: @effective_on)
      changed = ResolvedSettings.changed_keys(before, after)
      if @reset_keys.any? && (unexpected = changed - @reset_keys - @changes.keys).any?
        raise Invalid, "Resetting would change #{OperatingProfileCatalog.fetch(unexpected.first).label}. Reload and try again."
      end

      check_overtime_pair!(candidate)
      check_immediate_periods!(previous, candidate, sources, amend: amend, resolved_before: resolved_before) if immediate
      { before: ResolvedSettings.slice(before, changed), after: ResolvedSettings.slice(after, changed), changed: changed }
    end

    def later_firm_default_dates(ends_on)
      OrganizationConfigDefault.current
        .where(organization_id: @company.organization_id, effective_on: (@effective_on + 1)..ends_on).distinct.pluck(:effective_on)
    end

    def check_overtime_pair!(candidate)
      ([ @effective_on ] + later_firm_default_dates(candidate.ends_on)).each do |date|
        resolver = PlatformConfigResolver.new(company: @company, profile: candidate, as_of: date)
        pair = PlatformConfigCatalog::OVERTIME_PAIR.map { |key| resolver.resolve(key).value }
        raise Invalid, PlatformConfigCatalog::PAIR_ERROR if PlatformConfigCatalog.incompatible_pair?(*pair)
      end
    end

    # An amendment also checks today and each later firm default date in the
    # version's range, so a pay value can't change in place where no period
    # exists yet.
    def check_immediate_periods!(previous, candidate, sources, amend:, resolved_before:)
      periods = @immediate_periods.select { |period| previous.ends_on.nil? || period.end_date <= previous.ends_on }
      periods = periods.select { |period| immutable_period?(period) } unless amend
      checks = periods.map { |period| { pay_period: period } }
      checks += ([ @effective_on ] + later_firm_default_dates(previous.ends_on)).map { |date| { on: date } } if amend
      unchanged = checks.all? do |at|
        before = ResolvedSettings.values(company: @company, profile: resolved_before, source_types: sources, **at)
        after = ResolvedSettings.values(company: @company, profile: candidate, source_types: sources, **at)
        (ResolvedSettings.changed_keys(before, after) & PlatformConfigCatalog::PAY_CALC_KEYS).empty?
      end
      return if unchanged

      next_draft = EffectiveDates.new(company: @company, latest: previous, changed_keys: []).available.first
      step = next_draft ? "Choose the start of the next draft pay period (#{next_draft.iso8601})." : "Create the next draft pay period first."
      raise Invalid, "This would change pay settings payroll already uses from today. #{step}"
    end

    def immutable_period?(period)
      period.status.in?(%w[calculated approved committed retired_history]) || period.training_baseline?
    end

    def intake_rules_format(values)
      format = values.fetch(OperatingProfileCatalog::INTAKE_RULES_FORMAT)
      format == "inherit" ? values.fetch("intake_adapter") : format
    end

    def apply_workbook_overtime_defaults(previous, after, provenance)
      adapter = intake_rules_format(after)
      return unless adapter == "cornerstone_workbook"

      # A mode saved for the previous hours source isn't a workbook choice.
      workbook_options = previous.effective_intake_rules_format == adapter ? previous.options : {}
      return if workbook_options.dig("overtime", "mode").present?
      # An unpinned workbook version already resolves its current pair through
      # materialize_coupled_partners!; don't rewrite an untouched alignment
      # when only overtime.mode changes.
      return if previous.effective_intake_rules_format == adapter && !provenance[:legacy_pinned]

      defaults = if previous.inherits_legacy_workbook_defaults?
        PayrollIntake::EffectiveSettings.legacy_workbook_defaults(company: @company, start_date: @effective_on)
      else
        PayrollIntake::EffectiveSettings.period_totals_workbook_defaults(company: @company, source_type: adapter, start_date: @effective_on)
      end
      return unless defaults

      overtime = @changes.fetch("overtime.mode", defaults.fetch(:overtime_mode))
      default_alignment = if overtime == defaults.fetch(:overtime_mode)
        defaults.fetch(:workweek_alignment)
      else
        PayrollIntake::EffectiveSettings.default_workweek_alignment(overtime)
      end
      after["overtime.mode"] = overtime
      after["workweek.alignment"] = @changes.fetch("workweek.alignment") do
        workbook_options.dig("workweek", "alignment").presence || default_alignment
      end
    end

    def resolve_lifecycle_activation_attributes!(previous:, before:, after:)
      mode = after["client_portal.employee_lifecycle_mode"]
      unless mode == "client_managed" && after["client_portal_enabled"] == true
        return {
          lifecycle_mode_activated_at: nil,
          lifecycle_mode_activation_failed_at: nil,
          lifecycle_mode_activation_blockers: {}
        }
      end

      already_activated = previous.persisted? &&
        before["client_portal_enabled"] == true &&
        before["client_portal.employee_lifecycle_mode"] == "client_managed" &&
        previous.lifecycle_mode_activated_at.present?
      if already_activated
        return {
          lifecycle_mode_activated_at: previous.lifecycle_mode_activated_at,
          lifecycle_mode_activation_failed_at: nil,
          lifecycle_mode_activation_blockers: {}
        }
      end

      activating = @effective_on <= PayrollBusinessClock.today
      # Activating inline skips LifecycleModeActivationService, so re-check
      # its entitlement guard here (a retry after a blocked activation, say).
      PlatformEntitlements.require_switch!(@company, EmployeeAppSwitch::ProfileWriter::CLIENT_PORTAL) if activating
      preflight = LifecycleModePreflight.evaluate(@company)
      raise Invalid, preflight.error_messages.join(" ") unless preflight.passed?

      {
        lifecycle_mode_activated_at: (activating ? Time.current : nil),
        lifecycle_mode_activation_failed_at: nil,
        lifecycle_mode_activation_blockers: {}
      }
    end

    def switch_kept_on?(key, before, after)
      EmployeeAppSwitch::KEYS.include?(key) && before[key] == true && after[key] == true
    end

    def append_profile!(previous, attributes)
      # A backfilled baseline can already start on the first draft date. Retain
      # its settings and provenance on the preceding day, as for a lazy baseline.
      if previous.effective_on == @effective_on
        previous.update!(effective_on: @effective_on - 1, ends_on: @effective_on - 1)
      elsif previous.ends_on.nil? || previous.ends_on >= @effective_on
        previous.update!(ends_on: @effective_on - 1)
      end

      # The employee app switch can split an earlier version ahead of a
      # scheduled one, so the next number follows the highest, not the parent.
      @company.client_operating_profiles.create!(
        **attributes,
        effective_on: @effective_on,
        version: @company.client_operating_profiles.maximum(:version).to_i + 1,
        lock_version: @lock_version + 1
      )
    end
  end
end
