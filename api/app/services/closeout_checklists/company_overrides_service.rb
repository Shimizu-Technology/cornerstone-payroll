# frozen_string_literal: true

module CloseoutChecklists
  # Reads and replaces one company's checklist overrides. A PATCH sends the
  # company's whole override list: firm item keys change an inherited
  # template, company_ keys are the company's own items, and keys left out
  # go back to the firm template (or, for company items, are removed).
  #
  # revision fingerprints the company's override rows. A save that sends the
  # expected_revision it loaded is refused (StaleRevision, nothing written)
  # when someone else changed the rows since; a save without one (an older
  # caller) replaces them as before.
  class CompanyOverridesService
    class Invalid < StandardError; end
    class Forbidden < StandardError; end
    class StaleRevision < StandardError
      attr_reader :current_revision

      def initialize(current_revision)
        @current_revision = current_revision
        super("This client's closeout checklist was changed by someone else. Refresh to review the latest settings before saving.")
      end
    end

    ITEM_ATTRIBUTES = %w[
      item_key enabled label category auto_check_signal proof_required due_offset_days_from_payday default_assignee_id position
    ].freeze
    MAX_ITEMS = 100
    REVISION_ATTRIBUTES = %w[
      id item_key source label category enabled auto_check_signal proof_required due_offset_days_from_payday default_assignee_id position
    ].freeze
    REVISION_FORMAT = /\A[0-9a-f]{64}\z/
    UNCHECKED = Object.new.freeze

    class << self
      def allowed?(actor, company)
        actor.present? && company.present? &&
          StaffRolePolicy.allowed?(actor, :manage_client_configuration, company: company) &&
          actor.payroll_access_allowed? && actor.can_access_company?(company.id)
      end

      def status_for(company)
        # One read feeds both the items and their revision, so they always match.
        overrides = CompanyChecklistItemOverride.where(company_id: company.id).order(:position, :id).to_a
        checklist = EffectiveChecklist.new(company, overrides: overrides)
        items = checklist.items
        names = assignee_names(items.filter_map { |item| item["default_assignee_id"] })
        {
          company_id: company.id,
          company_name: company.name,
          organization_id: company.organization_id,
          revision: revision_for(overrides),
          generation: { active: RunGenerator.active_for?(company) },
          items: items.map do |item|
            assignee_id = item["default_assignee_id"]
            item.merge("default_assignee" => assignee_id && { "id" => assignee_id, "name" => names[assignee_id] })
          end,
          firm_templates: checklist.templates,
          core_steps: FulfillmentStepDefaultsResolver.call(company),
          catalog: {
            auto_check_signals: Catalog::AUTO_CHECK_SIGNALS,
            categories: Catalog::CATEGORIES,
            due_offset_range: [ Catalog::DUE_OFFSET_RANGE.min, Catalog::DUE_OFFSET_RANGE.max ],
            company_item_key_prefix: Catalog::COMPANY_ITEM_KEY_PREFIX
          }
        }
      end

      # expected_revision: the revision the caller loaded, or UNCHECKED when it
      # sent none.
      def update!(company, actor:, items:, expected_revision: UNCHECKED)
        Current.prevent_view_as_side_effects!
        raise Forbidden, StaffRolePolicy.error_message(:manage_client_configuration) unless allowed?(actor, company)

        entries = normalize_items(items)
        unless expected_revision.equal?(UNCHECKED) || (expected_revision.is_a?(String) && expected_revision.match?(REVISION_FORMAT))
          raise Invalid, "expected_revision must be the checklist revision this page loaded"
        end

        # Organization FOR SHARE -> Company FOR UPDATE: serializes with firm
        # default changes (Organization FOR NO KEY UPDATE) and company moves.
        ModuleSwitch.with_open_locks(company, [], organization_lock: "FOR SHARE") do |locked|
          locked_company = locked.fetch(:company)
          raise Forbidden, StaffRolePolicy.error_message(:manage_client_configuration) unless allowed?(actor, locked_company)

          firm_templates = EffectiveChecklist.new(locked_company, overrides: []).templates.index_by { |template| template.fetch("item_key") }
          locked_rows = CompanyChecklistItemOverride.where(company_id: locked_company.id).order(:id).lock.to_a
          unless expected_revision.equal?(UNCHECKED)
            current_revision = revision_for(locked_rows)
            raise StaleRevision, current_revision unless ActiveSupport::SecurityUtils.secure_compare(current_revision, expected_revision)
          end
          existing = locked_rows.index_by(&:item_key)
          before = existing.values.sort_by(&:item_key).map { |row| snapshot(row) }

          removed = existing.keys - entries.map { |entry| entry["item_key"] }
          CompanyChecklistItemOverride.where(company_id: locked_company.id, item_key: removed).delete_all if removed.any?

          rows = entries.each_with_index.map do |entry, index|
            row = existing[entry["item_key"]] || CompanyChecklistItemOverride.new(company: locked_company, item_key: entry["item_key"])
            row.assign_attributes(attributes_for(entry, index, firm_templates, locked_company))
            row.updated_by = actor if row.new_record? || row.changed?
            row.save!
            row
          end

          after = rows.sort_by(&:item_key).map { |row| snapshot(row) }
          if before != after
            AuditLog.record!(
              user: actor,
              organization_id: locked_company.organization_id,
              company_id: locked_company.id,
              action: "company_checklist_items#updated",
              record_type: "Company",
              record_id: locked_company.id,
              subject_name: locked_company.name,
              event_category: "configuration",
              metadata: { "before_values" => before, "after_values" => after }
            )
          end
          rows
        end
      end

      # A SHA-256 over every override row's settings and updated_at, in a fixed
      # order, so any saved change (or a row added or removed) changes it.
      def revision_for(overrides)
        rows = overrides.sort_by(&:id).map do |row|
          row.attributes.slice(*REVISION_ATTRIBUTES).merge("updated_at" => row.updated_at&.utc&.iso8601(6))
        end
        Digest::SHA256.hexdigest(JSON.generate(rows))
      end

      private

      def assignee_names(ids)
        return {} if ids.empty?

        User.where(id: ids.uniq).pluck(:id, :name, :email).to_h { |id, name, email| [ id, name.presence || email ] }
      end

      def normalize_items(items)
        items = items.to_unsafe_h if items.is_a?(ActionController::Parameters)
        raise Invalid, "Send the company's checklist items as a list" unless items.is_a?(Array)
        raise Invalid, "A company can have at most #{MAX_ITEMS} checklist items" if items.size > MAX_ITEMS

        entries = items.map do |item|
          item = item.to_unsafe_h if item.is_a?(ActionController::Parameters)
          raise Invalid, "Each checklist item must be a JSON object" unless item.is_a?(Hash)

          item = item.to_h.transform_keys(&:to_s)
          unknown = item.keys - ITEM_ATTRIBUTES
          raise Invalid, "Unknown checklist item settings: #{unknown.join(', ')}" if unknown.any?
          raise Invalid, "Each checklist item needs an item key" unless item["item_key"].is_a?(String)

          item
        end
        duplicates = entries.map { |entry| entry["item_key"] }.tally.select { |_key, count| count > 1 }.keys
        raise Invalid, "Checklist item keys repeat: #{duplicates.join(', ')}" if duplicates.any?

        entries
      end

      def attributes_for(entry, index, firm_templates, company)
        item_key = entry["item_key"]
        firm_template = firm_templates[item_key]
        source = if Catalog.company_item_key?(item_key)
          "company_custom"
        elsif firm_template
          "firm_override"
        else
          raise Invalid, "#{item_key} is not one of the firm's checklist items. Company items need a key starting with " \
                         "#{Catalog::COMPANY_ITEM_KEY_PREFIX}."
        end

        default_enabled = firm_template ? firm_template.fetch("default_enabled") : true
        {
          organization_id: company.organization_id,
          source: source,
          enabled: entry.key?("enabled") ? boolean!(entry["enabled"], "enabled") : default_enabled,
          label: optional_string(entry["label"]),
          category: optional_string(entry["category"]),
          auto_check_signal: optional_string(entry["auto_check_signal"]),
          proof_required: entry["proof_required"].nil? ? nil : boolean!(entry["proof_required"], "proof_required"),
          due_offset_days_from_payday: optional_integer!(entry["due_offset_days_from_payday"], "due_offset_days_from_payday"),
          default_assignee_id: optional_integer!(entry["default_assignee_id"], "default_assignee_id"),
          position: entry.key?("position") ? optional_integer!(entry["position"], "position") || index : index
        }
      end

      def boolean!(value, name)
        return value if Catalog.boolean?(value)

        raise Invalid, "#{name} must be true or false"
      end

      def optional_string(value)
        return nil if value.nil?
        raise Invalid, "Checklist item text settings must be strings" unless value.is_a?(String)

        value.strip.presence
      end

      def optional_integer!(value, name)
        return nil if value.nil? || value == ""
        return value if value.is_a?(Integer)

        raise Invalid, "#{name} must be a whole number"
      end

      def snapshot(row)
        row.attributes.slice(
          "item_key", "source", "label", "category", "enabled", "auto_check_signal", "proof_required",
          "due_offset_days_from_payday", "default_assignee_id", "position"
        )
      end
    end
  end
end
