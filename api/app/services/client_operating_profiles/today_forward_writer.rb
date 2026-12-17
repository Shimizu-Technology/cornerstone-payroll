# frozen_string_literal: true

module ClientOperatingProfiles
  # Saves the few settings that never touch pay from today on, without waiting
  # for a draft pay period. UpdateService calls it under its own locks, after
  # its permission and conflict checks.
  #
  # - The version in effect today is split at today, or amended when it already
  #   starts today. Every scheduled version gets the same change in place and
  #   keeps the rest of its own.
  # - Each version's stored options are copied as they are and only the named
  #   settings are written. Rebuilding them from resolved values would store
  #   defaults that are unset today, and payroll reads an unset value
  #   differently from a stored one.
  # - Before each write, every other setting must resolve the same, for every
  #   pay period the version reaches. The same goes for earlier days that had
  #   no saved version and get one. Otherwise nothing is saved.
  class TodayForwardWriter
    # Add a key only if payroll, tax and filing amounts never read it.
    KEYS = %w[
      employee_portal.phone_sign_in
      employee_portal.former_access_years
      year_end.contact.name
      year_end.contact.phone
      year_end.contact.email
    ].freeze
    AUDIT_SOURCE = "today_forward_settings"

    def self.only?(keys) = keys.any? && (keys - KEYS).empty?

    def initialize(company:, actor:, changes:, reason:, lock_version:, today:)
      raise ArgumentError, "only today-forward settings can be saved here" unless self.class.only?(changes.keys)

      @company = company
      @actor = actor
      @changes = changes
      @reason = reason
      @lock_version = lock_version
      @today = today
    end

    # Returns the version in effect today if it changed, or else the first
    # scheduled version that did.
    def call
      profiles = @company.client_operating_profiles.order(:effective_on, :version, :id).lock.to_a
      saved_before = profiles.any?
      profiles = [ ClientOperatingProfile.create!(LegacyProfileBuilder.baseline_attributes_for(@company, before: @today)) ] unless saved_before
      @periods = @company.pay_periods.where(end_date: @today..).order(:id).lock.to_a

      current = profiles.find { |profile| profile.effective_on <= @today && (profile.ends_on.nil? || profile.ends_on >= @today) }
      unless current
        raise UpdateService::Invalid, "This company's operating profile has no version for today. Ask support to repair it before changing settings."
      end

      later = profiles.select { |profile| profile.effective_on > @today }
      written = [ write_today(current, profiles, later, resolved_before: (current if saved_before)), *later.map { |profile| amend(profile) } ].compact
      raise UpdateService::Invalid, "Change at least one setting before saving." if written.empty?

      # The newest version carries the editor's conflict check, so it moves on
      # even when it already had these values.
      later.last.touch if later.any? && written.exclude?(later.last)
      written.first
    end

    private

    def write_today(current, profiles, later, resolved_before:)
      return amend(current) if current.effective_on == @today && current.version > 1

      starts_today = current.effective_on == @today
      if starts_today && !(current.changed_by_id.nil? && current.reason == LegacyProfileBuilder::BACKFILL_REASON)
        raise UpdateService::Invalid, "This company's first operating profile version starts today. Save this change tomorrow."
      end

      version = profiles.map(&:version).max + 1
      attributes = attributes_for(current, options: split_options(current)).merge(
        effective_on: @today, ends_on: current.ends_on, version: version,
        lock_version: later.empty? ? @lock_version + 1 : 0
      )
      change = check!(current, attributes, resolved_before: resolved_before)
      return unless change

      # These days had no saved version until now, and payroll can resolve a
      # saved one differently.
      if starts_today
        refuse_changes_before_today!(current, from: @today - 1, otherwise: "Save it tomorrow instead.")
      elsif resolved_before.nil?
        refuse_changes_before_today!(current, from: current.effective_on, otherwise: "Choose the start of a draft pay period.")
      end

      if starts_today
        current.update!(effective_on: @today - 1, ends_on: @today - 1)
      else
        current.update!(ends_on: @today - 1)
      end
      profile = ClientOperatingProfile.create!(
        current.attributes.except("id", "created_at", "updated_at").merge(attributes.stringify_keys)
      )
      parent_version = current.version if version != current.version + 1
      audit!(profile, change, amended: false, parent_version: parent_version)
      profile
    end

    def amend(profile)
      attributes = attributes_for(profile, options: profile.options.deep_dup)
      change = check!(profile, attributes, resolved_before: profile)
      return unless change

      profile.update!(attributes)
      audit!(profile, change, amended: true)
      profile
    end

    def attributes_for(profile, options:)
      @changes.each { |key, value| OperatingProfileCatalog.write_option(options, key, value) }
      keys = Array(profile.explicit_override_keys)
      unless profile.legacy_pinned
        keys = (keys | PlatformConfigCatalog.coupled_keys(@changes.keys & PlatformConfigCatalog::SETTING_KEYS)).sort
      end
      { options: options, explicit_override_keys: keys, changed_by_id: @actor.id, reason: @reason }
    end

    # A version split from a version 1 workbook baseline stores what payroll
    # resolved from it; see BaselineSplit.
    def split_options(current)
      options = current.options.deep_dup
      BaselineSplit.values(company: @company, baseline: current, values: {}, on: @today)
        .each { |key, value| OperatingProfileCatalog.write_option(options, key, value) }
      options
    end

    # What changes, or nil when this version already has it. Raises if the
    # values aren't allowed or any other setting would resolve differently.
    def check!(previous, attributes, resolved_before:)
      candidate = ResolvedSettings.candidate(previous, attributes)
      on = [ previous.effective_on, @today ].max
      before = OperatingProfileCatalog.values_for(previous, on: on)
      after = OperatingProfileCatalog.values_for(candidate, on: on)
      provenance = [ previous, candidate ].map { |profile| Array(profile.explicit_override_keys) }
      return if @changes.all? { |key, value| before.fetch(key) == value } && provenance.first.sort == provenance.last.sort

      errors = OperatingProfileCatalog.change_errors(after, before: before)
      raise UpdateService::Invalid, errors.to_sentence if errors.present?

      refuse_other_changes!(previous, candidate, on: on, resolved_before: resolved_before)
      changed = after.keys.reject { |key| after.fetch(key) == before.fetch(key) }
      { before: before.slice(*changed), after: after.slice(*changed), explicit_override_keys: provenance,
        resolved: resolved_changes(previous, candidate, on: on, resolved_before: resolved_before) }
    end

    # What the named settings resolved to before and after. A company that
    # followed its firm can pin the value its own version already stored.
    def resolved_changes(previous, candidate, on:, resolved_before:)
      sources = ResolvedSettings.source_types(@company, previous, candidate)
      before, after = [ resolved_before, candidate ].map { |profile| resolve(profile, sources, on: on) }
      changed = ResolvedSettings.changed_keys(before, after)
      { before: ResolvedSettings.slice(before, changed), after: ResolvedSettings.slice(after, changed) }
    end

    def refuse_other_changes!(previous, candidate, on:, resolved_before:)
      sources = ResolvedSettings.source_types(@company, previous, candidate)
      periods = @periods.select { |period| period.end_date >= on && (previous.ends_on.nil? || period.end_date <= previous.ends_on) }
      checks = [ on, *later_firm_default_dates(on, previous.ends_on) ].map { |date| { on: date } } +
        periods.map { |period| { pay_period: period } }
      refuse_differences!(checks, resolved_before, candidate, sources, allowed: @changes.keys,
        otherwise: "Choose the start of a draft pay period.")
    end

    def refuse_changes_before_today!(baseline, from:, otherwise:)
      yesterday = @today - 1
      checks = [ from, yesterday ].uniq.map { |date| { on: date } } +
        @company.pay_periods.where(end_date: from..yesterday).order(:id).map { |period| { pay_period: period } }
      refuse_differences!(checks, nil, baseline, ResolvedSettings.source_types(@company, baseline), allowed: [], otherwise: otherwise)
    end

    def refuse_differences!(checks, before, after, sources, allowed:, otherwise:)
      same = checks.all? do |at|
        (ResolvedSettings.changed_keys(resolve(before, sources, **at), resolve(after, sources, **at)) - allowed).empty?
      end
      return if same

      raise UpdateService::Invalid, "Saving this today would also change a pay setting, so nothing was saved. #{otherwise}"
    end

    # ResolvedSettings plus the files each upload format asks for.
    def resolve(profile, sources, **at)
      ResolvedSettings.values(company: @company, profile: profile, source_types: sources, **at).tap do |result|
        sources.each do |source|
          settings = PayrollIntake::EffectiveSettings.for(company: @company, source_type: source, preloaded_profile: profile,
            pay_period: at[:pay_period], on: at[:on] || at[:pay_period].end_date)
          result.fetch(source)["intake.required_sources"] = settings.required_sources
        end
      end
    end

    def later_firm_default_dates(after, ends_on)
      OrganizationConfigDefault.current
        .where(organization_id: @company.organization_id, effective_on: (after + 1)..ends_on).distinct.pluck(:effective_on)
    end

    def audit!(profile, change, amended:, parent_version: nil)
      changed = change.fetch(:before).keys
      metadata = {
        version: profile.version, effective_on: profile.effective_on.iso8601, reason: profile.reason, amended: amended,
        source: AUDIT_SOURCE, changed_fields: changed, before_values: change.fetch(:before), after_values: change.fetch(:after)
      }
      metadata[:parent_version] = parent_version if parent_version
      overrides_before, overrides_after = change.fetch(:explicit_override_keys)
      if overrides_before.sort != overrides_after.sort
        metadata.merge!(explicit_override_keys: { before: overrides_before, after: overrides_after }, provenance_only: changed.empty?,
          resolved_before_values: change.dig(:resolved, :before), resolved_after_values: change.dig(:resolved, :after))
      end
      AuditLog.record!(
        user: @actor, company_id: @company.id, organization_id: @company.organization_id,
        action: UpdateService::AUDIT_ACTION, record_type: profile.class.name, record_id: profile.id,
        subject_name: @company.name, event_category: "configuration", metadata: metadata
      )
    end
  end
end
