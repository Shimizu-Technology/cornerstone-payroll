# frozen_string_literal: true

module CompanyPolicies
  class Manager
    KEY = "hr.policies"

    class Invalid < StandardError; end
    class Conflict < StandardError; end
    class Forbidden < StandardError; end

    class << self
      def create_with_initial_version!(company:, actor:, policy_attrs:, version_attrs:, &revalidate)
        Current.prevent_view_as_side_effects!
        CompanyPolicy.transaction do
          Company.lock.find(company.id)
          revalidate&.call
          with_open_or_pre_activation!(company) do |switch|
            policy = CompanyPolicy.create!(
              company: company,
              title: policy_attrs[:title],
              owner_party: policy_attrs[:owner_party].presence || "client",
              audience_rule: policy_attrs[:audience_rule].presence || { "scope" => "all_active" },
              ack_due_days: policy_attrs.key?(:ack_due_days) && !policy_attrs[:ack_due_days].nil? ? policy_attrs[:ack_due_days] : 14,
              status: "active",
              created_by: actor
            )
            version = policy.versions.create!(
              company: company,
              module_switch: switch,
              version_number: 1,
              version_label: version_attrs[:version_label].presence || "v1",
              effective_on: parse_date!(version_attrs[:effective_on], "effective date"),
              summary: version_attrs[:summary],
              master_copy_location: version_attrs[:master_copy_location],
              published_at: Time.current,
              published_by: actor,
              requires_reacknowledgment: true
            )
            TaskSeeder.seed_for_version!(version, switch: switch) if switch
            audit!(company: company, actor: actor, action: "company_policy#create", record: policy,
              metadata: {
                policy_id: policy.id,
                version_id: version.id,
                version_label: version.version_label,
                module_switch_id: switch&.id,
                pre_activation: switch.nil?
              }.compact)
            [ policy, version ]
          end
        end
      rescue ActiveRecord::RecordInvalid => error
        raise Invalid, error.record.errors.full_messages.to_sentence
      rescue ActiveRecord::RecordNotUnique
        raise Conflict, "A policy with this title already exists for this company."
      end

      def update_policy!(policy:, actor:, attrs:, &revalidate)
        Current.prevent_view_as_side_effects!
        CompanyPolicy.transaction do
          company = Company.lock.find(policy.company_id)
          revalidate&.call
          with_open_or_pre_activation!(company) do |switch|
            policy.lock!
            previous_audience = policy.audience_rule
            updates = {}
            updates[:title] = attrs[:title] if attrs.key?(:title)
            updates[:owner_party] = attrs[:owner_party] if attrs.key?(:owner_party)
            updates[:audience_rule] = attrs[:audience_rule] if attrs.key?(:audience_rule)
            updates[:ack_due_days] = attrs[:ack_due_days] if attrs.key?(:ack_due_days)

            if attrs[:status] == "archived" && policy.active?
              updates[:status] = "archived"
              updates[:archived_at] = Time.current
              updates[:archived_by] = actor
            elsif attrs[:status].present? && attrs[:status] != policy.status
              raise Invalid, "Archived policies cannot be reactivated; create a new policy instead"
            end

            policy.update!(updates) if updates.any?
            if switch && policy.active? && policy.audience_rule != previous_audience && (latest = policy.latest_version)
              TaskSeeder.seed_for_version!(latest, switch: switch)
            end
            audit!(company: company, actor: actor, action: "company_policy#update", record: policy,
              metadata: {
                policy_id: policy.id,
                status: policy.status,
                module_switch_id: switch&.id,
                pre_activation: switch.nil?
              }.compact)
            policy
          end
        end
      rescue ActiveRecord::RecordInvalid => error
        raise Invalid, error.record.errors.full_messages.to_sentence
      rescue ActiveRecord::RecordNotUnique
        raise Conflict, "A policy with this title already exists for this company."
      end

      def publish_version!(policy:, actor:, version_attrs:, &revalidate)
        Current.prevent_view_as_side_effects!
        CompanyPolicy.transaction do
          company = Company.lock.find(policy.company_id)
          revalidate&.call
          ModuleSwitch.with_open!(company, KEY) do |switch|
            policy.lock!
            raise Invalid, "Cannot publish a new version on an archived policy" unless policy.active?

            next_number = (policy.versions.maximum(:version_number) || 0) + 1
            requires_reack = version_attrs.key?(:requires_reacknowledgment) ? ActiveModel::Type::Boolean.new.cast(version_attrs[:requires_reacknowledgment]) : true
            prior_version_ids = policy.versions.pluck(:id)

            version = policy.versions.create!(
              company: company,
              module_switch: switch,
              version_number: next_number,
              version_label: version_attrs[:version_label],
              effective_on: parse_date!(version_attrs[:effective_on], "effective date"),
              summary: version_attrs[:summary],
              master_copy_location: version_attrs[:master_copy_location],
              published_at: Time.current,
              published_by: actor,
              requires_reacknowledgment: requires_reack
            )

            if prior_version_ids.any?
              cancel_superseded_open_tasks!(company: company, prior_version_ids: prior_version_ids,
                new_version: version, switch: switch, actor: actor)
            end
            TaskSeeder.seed_for_version!(version, switch: switch)
            audit!(company: company, actor: actor, action: "company_policy#publish_version", record: version,
              metadata: { policy_id: policy.id, version_id: version.id, version_number: version.version_number,
                          requires_reacknowledgment: requires_reack, module_switch_id: switch.id })
            version
          end
        end
      rescue ActiveRecord::RecordInvalid => error
        raise Invalid, error.record.errors.full_messages.to_sentence
      rescue ActiveRecord::RecordNotUnique
        raise Conflict, "That version label or number already exists on this policy."
      end

      def record_acknowledgment!(employee:, actor:, version_id:, acknowledged_on:, paper_location:, note: nil, client_audience: false, &revalidate)
        Current.prevent_view_as_side_effects!
        PolicyAcknowledgment.transaction do
          company = Company.lock.find(employee.company_id)
          revalidate&.call
          required_keys = client_audience ? [ KEY, "hr.checklists.client_view" ] : [ KEY ]
          ModuleSwitch.with_open_family!(company, parent_key: "hr.checklists", required_keys: required_keys) do |switches|
            switch = switches.fetch(KEY)
            version = CompanyPolicyVersion.where(company_id: company.id).includes(:company_policy).find(version_id)
            policy = version.company_policy
            raise Invalid, "This policy is archived and no longer accepts acknowledgments" unless policy.active?
            if client_audience && policy.owner_party != "client"
              raise Forbidden, "Only Cornerstone can record acknowledgments for this policy"
            end

            ack = PolicyAcknowledgment.create!(
              company: company,
              company_policy_version: version,
              employee: employee,
              module_switch: switch,
              method: "paper_recorded",
              acknowledged_on: parse_date!(acknowledged_on, "acknowledgment date"),
              recorded_by: actor,
              paper_location: paper_location,
              note: note
            )
            complete_open_task!(company: company, employee: employee, version: version, ack: ack, switch: switch, actor: actor)
            audit!(company: company, actor: actor, action: "policy_acknowledgment#create", record: ack,
              metadata: { policy_id: policy.id, version_id: version.id, employee_id: employee.id,
                          acknowledged_on: ack.acknowledged_on.iso8601, module_switch_id: switch.id })
            ack
          end
        end
      rescue ActiveRecord::RecordInvalid => error
        if error.record.errors.details[:employee_id].any? { |detail| detail[:error] == :taken }
          raise Conflict, "This employee already has a recorded acknowledgment for this policy version."
        end
        raise Invalid, error.record.errors.full_messages.to_sentence
      rescue ActiveRecord::RecordNotUnique
        raise Conflict, "This employee already has a recorded acknowledgment for this policy version."
      end

      private

      def with_open_or_pre_activation!(company)
        raise ModuleSwitch::Off, "Modules stay off in practice copies" if company.practice_copy?

        latest = CompanyModuleSwitch.where(company_id: company.id, key: KEY).order(id: :desc).first
        if latest&.open?
          ModuleSwitch.with_open!(company, KEY) { |switch| yield switch }
        elsif latest.nil?
          yield nil
        else
          raise ModuleSwitch::Off, "This module is off"
        end
      end

      def parse_date!(raw, label)
        return raw if raw.is_a?(Date)
        raise Invalid, "Enter a valid #{label}" unless raw.to_s.match?(/\A\d{4}-\d{2}-\d{2}\z/)

        Date.iso8601(raw.to_s)
      rescue Date::Error
        raise Invalid, "Enter a valid #{label}"
      end

      def cancel_superseded_open_tasks!(company:, prior_version_ids:, new_version:, switch:, actor:)
        EmployeeHrTask.where(
          company_id: company.id,
          task_key: "policy_ack",
          source_type: "policy_version",
          source_id: prior_version_ids,
          module_switch_id: switch.id,
          status: "open"
        ).find_each do |task|
          HrTaskWriter.complete!(
            task: task,
            actor: actor,
            status: "cancelled",
            note: "Superseded by #{new_version.version_label}",
            lock_version: task.lock_version
          )
        end
      end

      def complete_open_task!(company:, employee:, version:, ack:, switch:, actor:)
        task = EmployeeHrTask.find_by(
          company_id: company.id,
          employee_id: employee.id,
          task_key: "policy_ack",
          source_type: "policy_version",
          source_id: version.id,
          module_switch_id: switch.id,
          status: "open"
        )
        return unless task

        HrTaskWriter.complete!(
          task: task,
          actor: actor,
          status: "done",
          note: "Paper acknowledgment recorded for #{version.version_label} (#{ack.acknowledged_on.iso8601}; stored at #{ack.paper_location})",
          lock_version: task.lock_version
        )
      end

      def audit!(company:, actor:, action:, record:, metadata:)
        AuditLog.record!(
          user: actor,
          company_id: company.id,
          organization_id: company.organization_id,
          action: action,
          record_type: record.class.name,
          record_id: record.id,
          event_category: "employee",
          metadata: metadata
        )
      end
    end
  end
end
