# frozen_string_literal: true

module ReleaseNotes
  # Idempotently imports structured release notes (for example from merged PRs at
  # deploy time) keyed by external_key per organization.
  #
  # Rules:
  # - Every imported item MUST supply a non-blank external_key (trimmed before lookup).
  # - Idempotent by (organization_id, external_key): an existing note with the
  #   same external_key is left unchanged and reported as skipped.
  # - Atomic per organization: all items run in a single transaction so any
  #   invalid item rolls back the entire organization batch.
  # - Concurrent imports hitting the unique index on (organization_id, external_key)
  #   recover via savepoint and skip the existing note, or raise ConflictError (409).
  # - Client-facing notes (`client_portal`) are ALWAYS created as drafts that
  #   require super-admin approval before publishing, even if publish_staff or
  #   per-item publish is set.
  # - Staff-facing notes (`firm_staff`) are created as drafts by default, or
  #   published immediately when publish_staff (or the item's publish flag) is true.
  class DraftImporter
    class InvalidInput < StandardError; end
    class ConflictError < StandardError; end

    Result = Data.define(:created, :skipped)

    def initialize(organization:, actor: nil, user: nil, publish_staff: false, default_released_on: PayrollBusinessClock.today)
      @organization = organization
      @actor = actor
      @user = user
      @publish_staff = ActiveModel::Type::Boolean.new.cast(publish_staff) == true
      @default_released_on = default_released_on
    end

    def import!(items)
      list = normalize_items(items)
      created = []
      skipped = []

      ReleaseNote.transaction do
        list.each_with_index do |raw, index|
          attrs = extract_attributes(raw, index: index)
          external_key = attrs[:external_key]

          if (existing = ReleaseNote.find_by(organization_id: @organization.id, external_key: external_key))
            skipped << existing
            next
          end

          note = begin
            ReleaseNote.transaction(requires_new: true) do
              create_note!(attrs, item_publish: item_publish_flag(raw))
            end
          rescue ActiveRecord::RecordNotUnique
            existing = ReleaseNote.find_by(organization_id: @organization.id, external_key: external_key)
            if existing
              skipped << existing
              next
            end

            raise ConflictError, "Concurrent import conflicted on external_key '#{external_key}'. Retry the import."
          rescue ActiveRecord::RecordInvalid => e
            raise unless external_key_taken_only?(e)

            existing = ReleaseNote.find_by(organization_id: @organization.id, external_key: external_key)
            if existing
              skipped << existing
              next
            end

            raise ConflictError, "Concurrent import conflicted on external_key '#{external_key}'. Retry the import."
          end

          created << note
        end
      end

      Result.new(created: created, skipped: skipped)
    end

    private

    def normalize_items(items)
      raw = if items.is_a?(Hash) && (items.key?("notes") || items.key?(:notes))
        items["notes"] || items[:notes]
      elsif items.is_a?(Hash)
        [ items ]
      elsif items.is_a?(Array)
        items
      else
        raise InvalidInput, "Expected a JSON object or array of release notes"
      end

      raise InvalidInput, "Expected a JSON array of release notes" unless raw.is_a?(Array)
      raise InvalidInput, "Provide at least one release note" if raw.empty?
      raise InvalidInput, "Cannot import more than 100 release notes at once" if raw.size > 100

      raw
    end

    def extract_attributes(raw, index:)
      unless raw.is_a?(Hash) || raw.is_a?(ActionController::Parameters)
        raise InvalidInput, "Item #{index + 1} must be an object"
      end

      data = raw.is_a?(ActionController::Parameters) ? raw.to_unsafe_h : raw
      data = data.with_indifferent_access
      gates = data[:gates].is_a?(Hash) ? data[:gates].with_indifferent_access : {}

      external_key = data[:external_key].to_s.strip.presence
      if external_key.blank?
        raise InvalidInput, "Item #{index + 1} is missing a required external_key"
      end

      audience = data[:audience].presence || "firm_staff"
      category = data[:category].presence || "new"
      released_on = parse_released_on(data[:released_on], index: index)

      {
        external_key: external_key,
        title: data[:title].to_s,
        what_changed: (data[:what_changed].presence || data[:what]).to_s,
        why: data[:why].to_s,
        where_label: data[:where_label].presence&.to_s,
        where_path: data[:where_path].presence&.to_s,
        who_it_affects: data[:who_it_affects].presence&.to_s,
        audience: audience.to_s,
        category: category.to_s,
        released_on: released_on,
        module_switch_key: (gates[:module_switch_key].presence || data[:module_switch_key].presence)&.to_s,
        platform_module_key: (gates[:platform_module_key].presence || data[:platform_module_key].presence)&.to_s,
        required_capability: (gates[:required_capability].presence || data[:required_capability].presence)&.to_s,
        major: ActiveModel::Type::Boolean.new.cast(data[:major]) == true
      }
    end

    def item_publish_flag(raw)
      data = raw.is_a?(ActionController::Parameters) ? raw.to_unsafe_h : raw
      data = data.with_indifferent_access
      ActiveModel::Type::Boolean.new.cast(data[:publish_staff]) == true ||
        ActiveModel::Type::Boolean.new.cast(data[:publish]) == true
    end

    def parse_released_on(raw_value, index:)
      return @default_released_on if raw_value.blank?
      return raw_value if raw_value.is_a?(Date)

      Date.iso8601(raw_value.to_s)
    rescue Date::Error
      raise InvalidInput, "Item #{index + 1} has an invalid released_on date (use YYYY-MM-DD)"
    end

    def external_key_taken_only?(error)
      record = error.record
      return false unless record.is_a?(ReleaseNote)

      record.errors.size == 1 && record.errors.of_kind?(:external_key, :taken)
    end

    def create_note!(attrs, item_publish:)
      should_publish = attrs[:audience] == "firm_staff" && (@publish_staff || item_publish)
      now = Time.current

      note = ReleaseNote.new(
        attrs.merge(
          organization: @organization,
          status: should_publish ? "published" : "draft",
          published_at: should_publish ? now : nil,
          created_by: @user,
          updated_by: @user,
          published_by: should_publish ? @user : nil
        )
      )
      note.save!

      AuditLog.record!(
        user: @user,
        actor: @user ? nil : (@actor || AuditActor.system_job("ReleaseNotes::DraftImporter")),
        organization_id: @organization.id,
        company_id: nil,
        action: should_publish ? "release_notes#import_published" : "release_notes#import_draft",
        record_type: "ReleaseNote",
        record_id: note.id,
        subject_name: note.title,
        event_category: "activity",
        metadata: {
          external_key: note.external_key,
          audience: note.audience,
          category: note.category,
          status: note.status
        }.compact
      )

      note
    end
  end
end
