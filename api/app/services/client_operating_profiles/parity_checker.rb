# frozen_string_literal: true

module ClientOperatingProfiles
  # Read-only parity check comparing each live company's persisted current
  # operating profile against legacy configuration plus intentional audited edits.
  # Makes zero database writes and reports the company, affected fields, and
  # any identified reason for a difference.
  class ParityChecker
    Difference = Data.define(:company_id, :company_name, :field, :reason)
    Result = Data.define(:checked_count, :skipped_test_workspace_count, :differences) do
      def passed?
        differences.empty?
      end
    end

    def self.call(companies: Company.all, on: PayrollBusinessClock.today)
      new(companies: companies, on: on).call
    end

    def initialize(companies: Company.all, on: PayrollBusinessClock.today)
      @companies = companies
      @as_of = on.to_date
    end

    def call
      active_aire_company_ids = TimeTrackingSource.active
        .where(source_type: "aire_services")
        .distinct
        .pluck(:company_id)
        .to_set

      checked_count = 0
      skipped_test_workspace_count = 0
      differences = []

      companies.find_each do |company|
        if company.contained?
          skipped_test_workspace_count += 1
          next
        end

        checked_count += 1
        persisted = ClientOperatingProfile.for_date(company.id, as_of)
        if persisted.nil?
          differences << Difference.new(company_id: company.id, company_name: company.name, field: "profile", reason: nil)
          next
        end

        legacy = LegacyProfileBuilder.build(company, active_aire_company_ids: active_aire_company_ids, schedule_on: as_of)
        differences.concat(compare_company(company, persisted, legacy))
      end

      Result.new(
        checked_count: checked_count,
        skipped_test_workspace_count: skipped_test_workspace_count,
        differences: differences
      )
    end

    private

    attr_reader :companies, :as_of

    def compare_company(company, persisted, legacy)
      profiles = company.client_operating_profiles.order(:version).to_a
      audits = AuditLog.where(
        company_id: company.id,
        action: UpdateService::AUDIT_ACTION,
        actor_type: "staff_user",
        record_type: ClientOperatingProfile.name,
        record_id: profiles.drop(1).map(&:id)
      ).order(:id).group_by(&:record_id)

      differences = []
      baseline = profiles.first
      by_version = profiles.index_by(&:version)
      # Each version replays from the version it was written from: the one
      # before it, or the parent its first audit names (a split ahead of a
      # scheduled version takes the next number but starts from the earlier one).
      # Unset follows-default settings resolve on as_of on every side: their
      # firm default is dated, so mixing dates would report false differences.
      values_by_version = { baseline.version => OperatingProfileCatalog.values_for(baseline, default_on: as_of) }
      overrides_by_version = { baseline.version => {} }
      replays_by_version = {}
      stored_chain_start_by_version = { baseline.version => (baseline if stored_workbook_defaults?(baseline)) }
      effective_overrides = {}
      persisted_chain_start = stored_chain_start_by_version[baseline.version] if baseline.id == persisted.id
      differences << "profile.version" unless baseline.version == 1

      profiles.each_cons(2) do |previous, profile|
        differences << "profile.version" unless profile.version == previous.version + 1
        rows = audits.fetch(profile.id, [])
        differences << "profile.audit.v#{profile.version}" if rows.empty?
        parent_version = parent_version_for(profile, rows.first, previous)
        parent = by_version[parent_version] if values_by_version.key?(parent_version)
        unless parent
          differences << "profile.audit.v#{profile.version}"
          parent = previous
          parent_version = previous.version
        end

        values = if parent.inherits_legacy_workbook_defaults?
          OperatingProfileCatalog.values_for(parent, on: profile.effective_on, default_on: as_of)
        else
          values_by_version.fetch(parent_version).dup
        end
        overrides = overrides_by_version.fetch(parent_version).dup
        rewind_later_amendments!(replays_by_version[parent_version], rows, values, overrides)
        replay = { values: values.dup, overrides: overrides.dup, applied: [] }
        rows.each do |audit|
          changes = audited_changes(profile, parent, audit.metadata, values)
          if changes
            replay[:applied] << [ audit, changes ]
            values.merge!(changes)
            overrides.merge!(changes)
          else
            differences << "profile.audit.v#{profile.version}"
          end
        end
        differences.concat(changed_keys(OperatingProfileCatalog.values_for(profile, default_on: as_of), values))
        if profile.inherits_legacy_workbook_defaults?
          overrides.except!(*OperatingProfileCatalog::WORKBOOK_DEFAULT_KEYS)
        elsif parent.inherits_legacy_workbook_defaults?
          # Leaving inheritance stores the resolved values even if the audit
          # only names the intake adapter or an individual setting that changed.
          overrides.merge!(values.slice(*OperatingProfileCatalog::WORKBOOK_DEFAULT_KEYS))
        end
        # Stored workbook defaults were resolved where the stored chain began,
        # not at a later version that only carried them forward.
        stored_chain_start = stored_workbook_defaults?(profile) ? (stored_chain_start_by_version[parent_version] || profile) : nil
        values_by_version[profile.version] = values
        overrides_by_version[profile.version] = overrides
        replays_by_version[profile.version] = replay
        stored_chain_start_by_version[profile.version] = stored_chain_start
        if profile.id == persisted.id
          effective_overrides = overrides.dup
          persisted_chain_start = stored_chain_start
        end
      end

      expected = OperatingProfileCatalog.values_for(legacy, default_on: as_of).merge(effective_overrides)
      actual = OperatingProfileCatalog.values_for(persisted, on: as_of)
      current_differences = changed_keys(actual, expected)
      schedule_fields = (current_differences & OperatingProfileCatalog::WORKBOOK_DEFAULT_KEYS) - differences - effective_overrides.keys
      schedule_fields = changed_schedule_fields(company, persisted, legacy, actual, schedule_fields,
        chain_start: persisted_chain_start || persisted)

      (differences | current_differences).map do |field|
        Difference.new(company_id: company.id, company_name: company.name, field: field,
          reason: schedule_fields.include?(field) ? "pay schedule changed" : nil)
      end
    end

    # A start-today save (TodayForwardWriter) amends a version and every later
    # one, each with its own audit. A version already written from the amended
    # one started without that change, so take it back out of the parent's
    # replayed values and let the version's own audit apply it. A setting no
    # audit of its own names stays, so a version the save missed is reported.
    # Only that writer's audits are taken out; every other one replays as it
    # always has.
    def rewind_later_amendments!(parent_replay, rows, values, overrides)
      return unless parent_replay && rows.any?

      named = rows.flat_map { |audit| audit.metadata.is_a?(Hash) ? Array(audit.metadata["changed_fields"]) : [] }

      later, kept = parent_replay.fetch(:applied).partition do |audit, _changes|
        audit.id > rows.first.id && audit.metadata["amended"] == true && audit.metadata["source"] == TodayForwardWriter::AUDIT_SOURCE
      end
      kept_changes = kept.map(&:last).reduce({}, :merge)
      values_then = parent_replay.fetch(:values).merge(kept_changes)
      overrides_then = parent_replay.fetch(:overrides).merge(kept_changes)
      later.flat_map { |_audit, changes| changes.keys }.uniq.intersection(named).each do |key|
        values[key] = values_then.fetch(key)
        overrides_then.key?(key) ? overrides[key] = overrides_then.fetch(key) : overrides.delete(key)
      end
    end

    # Without a named parent a version follows the one numbered before it
    # (profile.version - 1, or the previous version when numbers skip).
    def parent_version_for(profile, audit, previous)
      parent = audit&.metadata.is_a?(Hash) ? audit.metadata["parent_version"] : nil
      return previous.version if parent.nil?

      parent.is_a?(Integer) && parent < profile.version ? parent : nil
    end

    def stored_workbook_defaults?(profile)
      profile.intake_adapter == "cornerstone_workbook" && !profile.inherits_legacy_workbook_defaults?
    end

    def changed_schedule_fields(company, persisted, legacy, actual, fields, chain_start:)
      return [] if fields.empty? || persisted.inherits_legacy_workbook_defaults?
      return [] unless persisted.intake_adapter == "cornerstone_workbook" && legacy.intake_adapter == persisted.intake_adapter

      # Older profiles stored the workbook defaults as values. The resolution date
      # wasn't recorded: backfills resolved on the day they ran but dated the
      # baseline earlier. A match on any candidate date distinguishes schedule
      # drift from a settings mismatch.
      dates = [ chain_start.effective_on, chain_start.created_at && PayrollBusinessClock.date_for(chain_start.created_at),
                persisted.effective_on ].compact.uniq
      candidates = dates.map do |date|
        defaults = PayrollIntake::EffectiveSettings.legacy_workbook_defaults(company: company, start_date: date)
        { "overtime.mode" => defaults.fetch(:overtime_mode), "workweek.alignment" => defaults.fetch(:workweek_alignment) }
      end
      fields.select { |field| candidates.any? { |defaults| actual.fetch(field) == defaults.fetch(field) } }
    end

    def changed_keys(actual, expected)
      actual.keys.reject { |key| actual.fetch(key) == expected.fetch(key) }
    end

    # A follows-default setting a save stored because it became an explicit
    # override (materialized_values) replays with the audited changes.
    def audited_changes(profile, parent, metadata, values)
      changes = audited_field_changes(profile, parent, metadata, values)
      materialized = metadata["materialized_values"] if metadata.is_a?(Hash)
      return changes unless changes && materialized.is_a?(Hash)

      changes.merge(materialized.slice(*OperatingProfileCatalog::FOLLOWS_DEFAULT_IDS))
    end

    def audited_field_changes(profile, parent, metadata, values)
      return unless metadata.is_a?(Hash)
      return unless metadata["version"] == profile.version && metadata["effective_on"] == profile.effective_on.iso8601

      before = metadata["before_values"]
      after = metadata["after_values"]
      fields = metadata["changed_fields"]
      return unless before.is_a?(Hash) && after.is_a?(Hash) && fields.is_a?(Array)
      if fields.empty? && before.empty? && after.empty?
        # Reset to inherited and Adopt firm defaults change only provenance
        # (legacy_pinned, explicit_override_keys): the stored options replay
        # unchanged, and the resolved values they moved sit in their own keys.
        return {} if metadata["provenance_only"] == true

        return baseline_split_changes(parent, metadata, values)
      end
      return unless fields.tally == before.keys.tally && fields.tally == after.keys.tally
      # An unset follows-default value was resolved on the edit's date; the
      # replay resolves it on as_of, so its before value isn't comparable.
      unset = OperatingProfileCatalog::FOLLOWS_DEFAULT_IDS.reject { |key| OperatingProfileCatalog.option_stored?(parent.options, key) }
      return unless before.except(*unset) == values.slice(*fields).except(*unset) && fields.all? { |key| before[key] != after[key] }

      after
    end

    # A version split from a version 1 workbook baseline can change only the
    # values the split resolved, leaving every stored option as the baseline
    # had it. Its audit names those resolved values, and the stored options
    # replay unchanged.
    def baseline_split_changes(parent, metadata, values)
      return unless parent.legacy_workbook_baseline? && metadata["baseline_split"] == true

      before = metadata["resolved_before_values"]
      after = metadata["resolved_after_values"]
      return unless before.is_a?(Hash) && after.is_a?(Hash) && before.present? && before.keys.tally == after.keys.tally
      return unless after == values.slice(*after.keys) && after.all? { |key, value| before[key] != value }

      {}
    end
  end
end
