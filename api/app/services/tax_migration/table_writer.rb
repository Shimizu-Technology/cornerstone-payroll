# frozen_string_literal: true

module TaxMigration
  # The row plumbing every table importer shares (#994, #995): reading each
  # legacy row with scrubbed errors, writing a native row only when it
  # changed (with its crosswalk entry in the same transaction), the
  # legacy_tax_id_mappings crosswalk, and the text and number cleanups that
  # make a rerun compare equal to what was saved.
  #
  # An includer sets @source, @organization, @crosswalk ({}), @stats
  # ({ table => outcome counts }) and @adjustments (Hash.new(0)).
  module TableWriter
    OUTCOMES = %w[created updated unchanged skipped].freeze

    def self.empty_stats(tables)
      tables.index_with { OUTCOMES.index_with { 0 } }
    end

    private

    def each_row(table, rows = @source.rows(table))
      rows.each do |row|
        yield row
      rescue ActiveRecord::RecordInvalid, ActiveRecord::StatementInvalid, ActiveRecord::RecordNotFound, ArgumentError,
             TypeError => error
        # cause: nil keeps PostgreSQL's DETAIL (row values) off the error chain.
        raise TaxMigration.record_failed(table, row["id"], error), cause: nil
      rescue DecryptionFailed, DocumentVerificationFailed, SourceError, TaxDocumentStorage::StorageError => error
        # Already scrubbed; name the row and keep the class.
        raise error.class, TaxMigration.row_failure(table, row["id"], error.message), cause: nil
      end
    end

    # Saves record if it changed, and records its crosswalk entry in the
    # same transaction. Returns the outcome. touch: false keeps the legacy
    # updated_at on a second write of the same row.
    def write(table, record, entity_type = nil, row = nil, validate: true, tally: true, touch: true)
      outcome = if record.new_record? then "created"
      elsif record.changed? then "updated"
      else "unchanged"
      end
      ActiveRecord::Base.transaction(requires_new: true) do
        record.save!(validate: validate, touch: touch) unless outcome == "unchanged"
        map!(entity_type, row.fetch("id"), record.id) if entity_type
      end
      count(table, outcome) if tally
      outcome
    end

    def count(table, outcome)
      @stats.fetch(table)[outcome] += 1
    end

    def fail_row!(table, row, detail)
      raise RecordFailed, TaxMigration.row_failure(table, row["id"], detail)
    end

    def crosswalk(entity_type)
      @crosswalk[entity_type] ||= LegacyTaxIdMapping.native_ids(@organization, entity_type)
    end

    def mapped(entity_type, legacy_id)
      legacy_id.nil? ? nil : crosswalk(entity_type)[Integer(legacy_id)]
    end

    def required_mapping(entity_type, legacy_id)
      mapped(entity_type, legacy_id) || raise(RecordFailed, "Unmigrated #{entity_type} legacy row #{legacy_id.inspect}")
    end

    def map!(entity_type, legacy_id, native_id)
      legacy_id = Integer(legacy_id)
      current = crosswalk(entity_type)[legacy_id]
      return if current == native_id
      raise RecordFailed, "#{entity_type} legacy row #{legacy_id} is already mapped elsewhere" if current

      LegacyTaxIdMapping.create!(organization: @organization, entity_type: entity_type, legacy_id: legacy_id, native_id: native_id)
      crosswalk(entity_type)[legacy_id] = native_id
    end

    def mapped_records(model, entity_type)
      model.for_organization(@organization).where(id: crosswalk(entity_type).values).index_by(&:id)
    end

    def legacy_records(model)
      model.for_organization(@organization).where.not(legacy_source_id: nil).index_by(&:legacy_source_id)
    end

    # A row written earlier by legacy_source_id without a crosswalk entry
    # (a live-migration CSV import) is adopted rather than duplicated.
    def adopted(model, row)
      model.for_organization(@organization).find_by(legacy_source_id: row["id"].to_s)
    end

    # Assigns attributes, leaving out a read-only column whose value is
    # unchanged on a migrated row. A source change to one (a legacy return
    # moved to another client) fails closed rather than diverging.
    def assign(table, row, record, attributes)
      if record.persisted?
        readonly = attributes.slice(*record.class.readonly_attributes.map(&:to_sym))
        changed = readonly.reject { |name, value| record.public_send(name) == record.class.type_for_attribute(name).cast(value) }
        if changed.any?
          raise RecordFailed, "#{table} legacy row #{Integer(row['id'])} failed: read-only #{changed.keys.sort.join(', ')} changed"
        end
        attributes = attributes.except(*readonly.keys)
      end
      record.assign_attributes(attributes)
    end

    def new_record(model)
      model.new(organization_id: @organization.id)
    end

    def legacy_keys(row)
      { legacy_source_id: row["id"].to_s, created_at: row["created_at"], updated_at: row["updated_at"] }.compact
    end

    # A legacy row's enum value as Payroll's (EnumAudit::RULES); one it can't
    # map fails the row without echoing it.
    def enum(table, column, row)
      value = EnumAudit.map(table, column, row[column])
      fail_row!(table, row, "unmapped #{column}") if value.equal?(EnumAudit::UNMAPPED)
      value
    end

    def text(value)
      value.to_s.strip.presence
    end

    # Squished like the models' name callbacks and cut to their length, so a
    # rerun compares equal to what was saved.
    def squished(value, limit)
      value.to_s.squish.first(limit).strip.presence
    end

    def limited(value, limit)
      text(value)&.first(limit)&.strip.presence
    end

    # A live snapshot hands over Times (keeping microseconds); a string is parsed.
    def time(value)
      value.is_a?(Time) ? value : Time.zone.parse(value.to_s)
    end

    def placeholder(value, fallback, adjustment)
      return value if value

      @adjustments[adjustment] += 1
      fallback
    end

    def iso_date(value)
      return nil if value.blank?

      value.is_a?(Date) ? value.iso8601 : Date.iso8601(value.to_s.first(10)).iso8601
    rescue Date::Error
      value.to_s
    end

    def color(value)
      value.to_s.match?(/\A#\h{6}\z/) ? value : nil
    end

    def position(value, limit = 10_000)
      Integer(value || 0).clamp(0, limit)
    end
  end
end
