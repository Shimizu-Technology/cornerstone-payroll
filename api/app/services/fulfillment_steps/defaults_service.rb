# frozen_string_literal: true

module FulfillmentSteps
  # Reads and replaces one company's fulfillment step defaults. A step sent
  # with settings gets (or keeps) a company row; a step sent with
  # "inherit": true drops its row and goes back to the organization or
  # platform default. Steps left out of the request are unchanged. Changes
  # apply to pay runs generated afterwards, never to existing run steps.
  class DefaultsService
    class Invalid < StandardError; end
    class Forbidden < StandardError; end
    class Off < StandardError; end

    ORGANIZATION_ADMIN_ROLES = %w[super_admin admin org_admin].freeze
    STEP_ATTRIBUTES = %w[step_key inherit enabled due_offset_days_from_payday proof_required default_assignee_id].freeze
    OFF_MESSAGE = "Turn on Run deadlines & cycle reminders for this client before changing fulfillment step defaults."
    STEP_LABELS = {
      "prep_tax_checks" => "Prepare FIT/GRT checks",
      "drop_tax_checks" => "Drop FIT/GRT checks",
      "prep_payroll_checks" => "Prepare payroll checks",
      "deliver_payroll_checks" => "Deliver payroll checks"
    }.freeze

    class << self
      def allowed?(actor, company)
        actor.present? && company.present? &&
          StaffRolePolicy.allowed?(actor, :manage_client_configuration, company: company) &&
          actor.payroll_access_allowed? && actor.can_access_company?(company.id)
      end

      def status_for(company)
        assignees = eligible_assignees(company)
        names = assignee_names(assignees)
        resolved = CloseoutChecklists::FulfillmentStepDefaultsResolver.call(company)
        stale = stale_names(company, resolved.filter_map { |step| step["default_assignee_id"] } - names.keys)
        steps = resolved.map do |step|
          assignee_id = step["default_assignee_id"]
          step.merge(
            "label" => STEP_LABELS.fetch(step["step_key"]),
            "default_assignee" => assignee_id && { "id" => assignee_id, "name" => names[assignee_id] || stale[assignee_id],
                                                   "eligible" => names.key?(assignee_id) }
          )
        end
        {
          company_id: company.id,
          firm_ops_enabled: ModuleSwitch.on?(company, ModuleSwitch::FIRM_OPS_KEY),
          steps: steps,
          eligible_assignees: assignees.map { |user| { id: user.id, name: names.fetch(user.id) } },
          catalog: {
            step_keys: CloseoutChecklists::Catalog::CORE_STEP_KEYS,
            due_offset_range: [ CloseoutChecklists::Catalog::DUE_OFFSET_RANGE.min, CloseoutChecklists::Catalog::DUE_OFFSET_RANGE.max ]
          }
        }
      end

      def update!(company, actor:, steps:)
        Current.prevent_view_as_side_effects!
        raise Forbidden, StaffRolePolicy.error_message(:manage_client_configuration) unless allowed?(actor, company)

        entries = normalize_steps(steps)

        ModuleSwitch.with_open_locks(company, [ ModuleSwitch::FIRM_OPS_KEY ], organization_lock: "FOR SHARE") do |locked|
          locked_company = locked.fetch(:company)
          unless ActorAccess.allowed?(actor, locked_company, :manage_client_configuration)
            raise Forbidden, StaffRolePolicy.error_message(:manage_client_configuration)
          end
          raise Off, OFF_MESSAGE unless locked.fetch(:activations).key?(ModuleSwitch::FIRM_OPS_KEY)

          existing = CompanyFulfillmentStepDefault.where(company_id: locked_company.id).order(:step_key, :id).lock.to_a.index_by(&:step_key)
          before = snapshot(existing.values)
          entries.each do |entry|
            step_key = entry.fetch("step_key")
            row = existing[step_key]
            if entry["inherit"] == true
              row&.delete
              existing.delete(step_key)
              next
            end

            row ||= CompanyFulfillmentStepDefault.new(company: locked_company, step_key: step_key)
            row.assign_attributes(attributes_for(entry, row, locked_company))
            row.updated_by = actor if row.new_record? || row.changed?
            row.save!
            existing[step_key] = row
          end

          after = snapshot(existing.values)
          if before != after
            AuditLog.record!(
              user: actor,
              organization_id: locked_company.organization_id,
              company_id: locked_company.id,
              action: "company_fulfillment_step_defaults#updated",
              record_type: "Company",
              record_id: locked_company.id,
              subject_name: locked_company.name,
              event_category: "configuration",
              metadata: { "before_values" => before, "after_values" => after }
            )
          end
          existing.values
        end
      end

      # Active staff who may be a step's default assignee for this company.
      # The query keeps only users who could reach the company (organization
      # admins, a current assignment, or the company as home); each is then
      # confirmed by the same check the model and generator use.
      def eligible_assignees(company)
        assigned = CompanyAssignment.active_access.where(company_id: company.id).select(:user_id)
        candidates = User.active.where(organization_id: company.organization_id, role: PortalNotifications::Recipients::STAFF_ROLES)
        candidates.where(role: ORGANIZATION_ADMIN_ROLES).or(candidates.where(id: assigned)).or(candidates.where(company_id: company.id))
          .order(:name, :id).to_a
          .select { |user| CompanyStaffAccess.active_staff_for_company?(user_id: user.id, company: company) }
      end

      private

      def assignee_names(users)
        users.to_h { |user| [ user.id, user.name.presence || user.email ] }
      end

      # A saved assignee who is no longer eligible, named only when the user
      # still belongs to this company's organization.
      def stale_names(company, user_ids)
        return {} if user_ids.empty?

        User.where(id: user_ids.uniq, organization_id: company.organization_id).pluck(:id, :name, :email)
          .to_h { |id, name, email| [ id, name.presence || email ] }
      end

      def normalize_steps(steps)
        steps = steps.to_unsafe_h if steps.is_a?(ActionController::Parameters)
        raise Invalid, "Send the fulfillment step defaults as a list" unless steps.is_a?(Array)

        entries = steps.map do |step|
          step = step.to_unsafe_h if step.is_a?(ActionController::Parameters)
          raise Invalid, "Each fulfillment step default must be a JSON object" unless step.is_a?(Hash)

          step = step.to_h.transform_keys(&:to_s)
          unknown = step.keys - STEP_ATTRIBUTES
          raise Invalid, "Unknown fulfillment step settings: #{unknown.join(', ')}" if unknown.any?
          unless CloseoutChecklists::Catalog::CORE_STEP_KEYS.include?(step["step_key"])
            raise Invalid, "Choose one of the fulfillment steps: #{CloseoutChecklists::Catalog::CORE_STEP_KEYS.join(', ')}"
          end
          if step.key?("inherit") && !CloseoutChecklists::Catalog.boolean?(step["inherit"])
            raise Invalid, "inherit must be true or false"
          end
          if step["inherit"] == true && (step.keys - %w[step_key inherit]).any?
            raise Invalid, "#{step['step_key']} can either inherit the firm default or set its own values, not both"
          end

          step
        end
        duplicates = entries.map { |entry| entry["step_key"] }.tally.select { |_key, count| count > 1 }.keys
        raise Invalid, "Fulfillment steps repeat: #{duplicates.join(', ')}" if duplicates.any?

        entries
      end

      # Settings left out start from the step's current effective default.
      def attributes_for(entry, row, company)
        base = if row.persisted?
          row.attributes.slice(*CloseoutChecklists::Catalog::CORE_STEP_ATTRIBUTES, "default_assignee_id")
        else
          CloseoutChecklists::FulfillmentStepDefaultsResolver.new(company, company_defaults: {}).resolve(entry["step_key"])
        end
        step_key = entry["step_key"]
        {
          enabled: entry.key?("enabled") ? boolean!(entry["enabled"], "#{step_key}.enabled") : base.fetch("enabled"),
          proof_required: entry.key?("proof_required") ? boolean!(entry["proof_required"], "#{step_key}.proof_required") : base.fetch("proof_required"),
          due_offset_days_from_payday: entry.key?("due_offset_days_from_payday") ? due_offset!(entry["due_offset_days_from_payday"], step_key) : base.fetch("due_offset_days_from_payday"),
          default_assignee_id: entry.key?("default_assignee_id") ? assignee_id!(entry["default_assignee_id"], step_key) : base["default_assignee_id"]
        }
      end

      def boolean!(value, name)
        return value if CloseoutChecklists::Catalog.boolean?(value)

        raise Invalid, "#{name} must be true or false"
      end

      def due_offset!(value, step_key)
        return value if CloseoutChecklists::Catalog.due_offset?(value)

        range = CloseoutChecklists::Catalog::DUE_OFFSET_RANGE
        raise Invalid, "#{step_key}.due_offset_days_from_payday must be a whole number from #{range.min} to #{range.max}"
      end

      def assignee_id!(value, step_key)
        return nil if value.nil? || value == ""
        return value if value.is_a?(Integer) && value.positive?

        raise Invalid, "#{step_key}.default_assignee_id must be a staff user id"
      end

      def snapshot(rows)
        rows.sort_by(&:step_key).map do |row|
          row.attributes.slice("step_key", "enabled", "due_offset_days_from_payday", "proof_required", "default_assignee_id")
        end
      end
    end
  end
end
