# frozen_string_literal: true

class PayrollSourceFreshness
  # Converted AIRE history (W-F design 2.5). Conversion writes real native
  # shifts on dates AIRE already paid. A shift is "unedited converted" when a
  # converted ExternalWorkforceConversionItem targets it and the shift's own
  # evidence rows still match the versioned fingerprint conversion saved in
  # the item's facts. Such shifts never start a hold, and seals that exclude
  # converted history leave them out of their evidence.
  module ConvertedHistory
    FINGERPRINT_VERSION = 1
    FINGERPRINT_KEY = "native_fingerprint"
    FINGERPRINT_VERSION_KEY = "native_fingerprint_version"
    # The evidence row kinds (PayrollSourceFreshness#shift_entries) each
    # fingerprint version hashes. A later release that adds a kind keeps the
    # old list for old versions, so existing fingerprints still match.
    FINGERPRINT_KINDS = {
      1 => %w[shift break correction review work_choice category_switch exception].freeze
    }.freeze
    SHIFT_TARGET = "TimekeepingShift"

    module_function

    # { shift_id => fingerprint } for the given shifts, by `version`'s recipe.
    # Unknown versions return no fingerprints.
    def fingerprints(company_id, shift_ids, version: FINGERPRINT_VERSION)
      kinds = FINGERPRINT_KINDS[version.to_i]
      ids = Array(shift_ids).compact.map(&:to_i).uniq
      return {} if kinds.nil? || ids.empty?

      shifts = TimekeepingShift.where(company_id: company_id, id: ids).order(:id).to_a
      return {} if shifts.empty?

      employee_by_subject = TimekeepingClockSubject.where(company_id: company_id, id: shifts.map(&:clock_subject_id))
        .pluck(:id, :employee_id).to_h
      owners = {}
      rows = PayrollSourceFreshness.shift_evidence_rows(company_id, shifts, employee_by_subject, owners)
      by_shift = rows.select { |row| kinds.include?(row.fetch("kind")) }.group_by { |row| owners.fetch(row.fetch("key")) }
      shifts.to_h do |shift|
        pairs = Array(by_shift[shift.id]).map { |row| [ row.fetch("key"), row.fetch("fingerprint") ] }.sort
        [ shift.id, Digest::SHA256.hexdigest(JSON.generate([ "converted_shift_v#{version.to_i}", company_id, shift.id, pairs ])) ]
      end
    end

    # The facts a conversion item stores for a converted shift.
    def facts_for(company_id, shift_id)
      { FINGERPRINT_KEY => fingerprints(company_id, [ shift_id ]).fetch(shift_id.to_i),
        FINGERPRINT_VERSION_KEY => FINGERPRINT_VERSION }
    end

    # Whether `facts` (a converted shift's item facts) still match the shift.
    # A missing or unknown version never matches.
    def unedited_facts?(company_id, shift_id, facts)
      facts = facts.to_h
      version = facts[FINGERPRINT_VERSION_KEY]
      stored = facts[FINGERPRINT_KEY]
      return false unless version.is_a?(Integer) && FINGERPRINT_KINDS.key?(version) && stored.is_a?(String)

      current = fingerprints(company_id, [ shift_id ], version: version)[shift_id.to_i]
      current.present? && ActiveSupport::SecurityUtils.secure_compare(current, stored)
    end

    # The given shifts that are unedited converted shifts.
    def unedited_shift_ids(company_id, shift_ids)
      ids = Array(shift_ids).compact.map(&:to_i).uniq
      return Set.new if ids.empty?

      items = ExternalWorkforceConversionItem.where(company_id: company_id, target_type: SHIFT_TARGET, target_id: ids,
        disposition: "converted").where.not(converted_at: nil).pluck(:target_id, :facts)
      return Set.new if items.empty?

      # A shift is converted at most once; any item that matches counts.
      stored = items.group_by(&:first).transform_values { |rows| rows.map(&:last) }
      by_version = stored.flat_map { |id, facts| facts.map { |row| [ id, row.to_h ] } }
        .group_by { |_id, facts| facts[FINGERPRINT_VERSION_KEY] }
      by_version.each_with_object(Set.new) do |(version, rows), unedited|
        next unless version.is_a?(Integer) && FINGERPRINT_KINDS.key?(version)

        current = fingerprints(company_id, rows.map(&:first), version: version)
        rows.each do |id, facts|
          value = facts[FINGERPRINT_KEY]
          unedited << id if value.is_a?(String) && current[id] && ActiveSupport::SecurityUtils.secure_compare(current[id], value)
        end
      end
    end

    # Shift ids a native worksheet day was projected from.
    def contributing_shift_ids(record)
      Array(record.projection_evidence.to_h["contributing_shifts"]).filter_map do |trace|
        trace.is_a?(Hash) ? Integer(trace["shift_id"].to_s, 10, exception: false) : nil
      end
    end

    # A worksheet day is converted history only when it lists contributing
    # shifts and every one of them is unedited converted. A cleared day lists
    # none, and "all of none" never counts as converted. The raw list is read
    # as stored, so an entry that isn't a hash with an integer shift ID makes
    # the day count as time (fails closed).
    def converted_daily_record?(record, unedited_ids)
      raw = record.projection_evidence.to_h["contributing_shifts"]
      raw.is_a?(Array) && raw.any? && raw.all? do |trace|
        id = trace.is_a?(Hash) ? Integer(trace["shift_id"].to_s, 10, exception: false) : nil
        !id.nil? && unedited_ids.include?(id)
      end
    end

    # The given worksheet days that are converted history.
    def converted_daily_record_ids(company_id, records)
      records = records.to_a
      return Set.new if records.empty?

      unedited = unedited_shift_ids(company_id, records.flat_map { |record| contributing_shift_ids(record) })
      records.select { |record| converted_daily_record?(record, unedited) }.to_set(&:id)
    end
  end
end
