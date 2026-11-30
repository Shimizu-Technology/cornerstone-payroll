# frozen_string_literal: true

module EmployeeCredentials
  class Manager
    KEY = "hr.credentials"

    class Invalid < StandardError; end
    class Conflict < StandardError; end
    class Forbidden < StandardError; end

    IMMUTABLE_KEYS = %i[issued_on expires_on identifier_last4 company_credential_type_id replaces_credential_id].freeze

    class << self
      def create_type!(company:, actor:, attrs:, &revalidate)
        Current.prevent_view_as_side_effects!
        CompanyCredentialType.transaction do
          Company.lock.find(company.id)
          revalidate&.call
          ModuleSwitch.with_open!(company, KEY) do |switch|
            type = CompanyCredentialType.create!(
              company: company,
              name: attrs[:name],
              category: attrs[:category].presence || "health_certificate",
              owner_party: attrs[:owner_party].presence || "client",
              applies_to: attrs[:applies_to].presence || { "scope" => "assigned_only" },
              reminder_days: attrs[:reminder_days].presence || CompanyCredentialType::DEFAULT_REMINDER_DAYS,
              renewal_note: attrs[:renewal_note],
              status: "active",
              created_by: actor
            )
            audit!(company: company, actor: actor, action: "company_credential_type#create", record: type,
              metadata: { credential_type_id: type.id, category: type.category, module_switch_id: switch.id })
            type
          end
        end
      rescue ActiveRecord::RecordInvalid => error
        raise Invalid, error.record.errors.full_messages.to_sentence
      rescue ActiveRecord::RecordNotUnique
        raise Conflict, "A credential type with this name already exists for this company."
      end

      def update_type!(credential_type:, actor:, attrs:, &revalidate)
        Current.prevent_view_as_side_effects!
        CompanyCredentialType.transaction do
          company = Company.lock.find(credential_type.company_id)
          revalidate&.call
          ModuleSwitch.with_open!(company, KEY) do |switch|
            credential_type.lock!
            updates = {}
            updates[:name] = attrs[:name] if attrs.key?(:name)
            updates[:category] = attrs[:category] if attrs.key?(:category)
            updates[:owner_party] = attrs[:owner_party] if attrs.key?(:owner_party)
            updates[:applies_to] = attrs[:applies_to] if attrs.key?(:applies_to)
            updates[:reminder_days] = attrs[:reminder_days] if attrs.key?(:reminder_days)
            updates[:renewal_note] = attrs[:renewal_note] if attrs.key?(:renewal_note)

            if attrs[:status] == "archived" && credential_type.active?
              updates[:status] = "archived"
              updates[:archived_at] = Time.current
              updates[:archived_by] = actor
            elsif attrs[:status].present? && attrs[:status] != credential_type.status
              raise Invalid, "Archived credential types cannot be reactivated; create a new type instead"
            end

            credential_type.update!(updates) if updates.any?
            audit!(company: company, actor: actor, action: "company_credential_type#update", record: credential_type,
              metadata: { credential_type_id: credential_type.id, status: credential_type.status, module_switch_id: switch.id })
            credential_type
          end
        end
      rescue ActiveRecord::RecordInvalid => error
        raise Invalid, error.record.errors.full_messages.to_sentence
      rescue ActiveRecord::RecordNotUnique
        raise Conflict, "A credential type with this name already exists for this company."
      end

      def record!(employee:, actor:, attrs:, client_audience: false, &revalidate)
        Current.prevent_view_as_side_effects!
        EmployeeCredential.transaction do
          company = Company.lock.find(employee.company_id)
          revalidate&.call
          ModuleSwitch.with_open!(company, KEY) do |switch|
            if client_audience
              ModuleSwitch.with_open!(company, "hr.checklists.client_view") { }
            end
            credential_type = CompanyCredentialType.where(company_id: company.id).find(attrs[:company_credential_type_id])
            raise Invalid, "This credential type is archived" unless credential_type.active?
            if client_audience && credential_type.owner_party != "client"
              raise Forbidden, "Only Cornerstone can record this credential type"
            end

            document = resolve_client_document!(company: company, employee: employee,
              document_id: attrs[:client_document_id], client_audience: client_audience)

            existing_active = EmployeeCredential.where(
              company_id: company.id,
              employee_id: employee.id,
              company_credential_type_id: credential_type.id,
              state: "active"
            ).lock.first

            prior = nil
            if attrs[:replaces_credential_id].present?
              prior = EmployeeCredential.where(
                company_id: company.id,
                employee_id: employee.id,
                company_credential_type_id: credential_type.id
              ).lock.find(attrs[:replaces_credential_id])
              if %w[replaced inactive].include?(prior.state)
                raise Conflict, "That credential is already #{prior.state} and cannot be replaced again."
              end
              if existing_active && existing_active.id != prior.id
                raise Conflict, "An active credential already exists for this type. Renew the active credential."
              end

              prior.update!(state: "replaced", state_changed_by: actor, state_changed_at: Time.current)
            elsif existing_active
              raise Conflict, "An active credential already exists for this type. Renew it to keep history."
            end

            verify = ActiveModel::Type::Boolean.new.cast(attrs[:verify])
            now = Time.current
            credential = EmployeeCredential.create!(
              company: company,
              employee: employee,
              company_credential_type: credential_type,
              module_switch: switch,
              issued_on: parse_date!(attrs[:issued_on], "issued date"),
              expires_on: parse_optional_date!(attrs[:expires_on], "expiration date"),
              identifier_last4: attrs[:identifier_last4],
              paper_location: attrs[:paper_location],
              client_document: document,
              verified_by: verify ? actor : nil,
              verified_at: verify ? now : nil,
              recorded_by: actor,
              replaces_credential: prior,
              state: "active",
              note: attrs[:note]
            )

            if prior
              close_renewal_task!(company: company, employee: employee, credential: prior, switch: switch, actor: actor,
                status: "done", note: "Renewed with credential ##{credential.id}")
            end

            audit!(company: company, actor: actor, action: prior ? "employee_credential#renew" : "employee_credential#create",
              record: credential, metadata: {
                credential_id: credential.id, employee_id: employee.id,
                credential_type_id: credential_type.id, replaces_credential_id: prior&.id,
                module_switch_id: switch.id
              }.compact)
            credential
          end
        end
      rescue ActiveRecord::RecordInvalid => error
        raise Invalid, error.record.errors.full_messages.to_sentence
      rescue ActiveRecord::RecordNotUnique
        raise Conflict, "An active credential or renewal already exists for this employee and type."
      end

      def update!(credential:, actor:, attrs:, client_audience: false, &revalidate)
        Current.prevent_view_as_side_effects!
        EmployeeCredential.transaction do
          company = Company.lock.find(credential.company_id)
          revalidate&.call
          ModuleSwitch.with_open!(company, KEY) do |switch|
            if client_audience
              ModuleSwitch.with_open!(company, "hr.checklists.client_view") { }
            end
            credential.lock!
            if client_audience && credential.company_credential_type.owner_party != "client"
              raise Forbidden, "Only Cornerstone can update this credential"
            end

            if (attrs.keys.map(&:to_sym) & IMMUTABLE_KEYS).any?
              raise Invalid, "Printed dates, certificate number, and type are immutable; record a renewal instead"
            end

            updates = {}
            updates[:paper_location] = attrs[:paper_location] if attrs.key?(:paper_location)
            updates[:note] = attrs[:note] if attrs.key?(:note)
            if attrs.key?(:client_document_id)
              updates[:client_document] = resolve_client_document!(
                company: company,
                employee: credential.employee,
                document_id: attrs[:client_document_id],
                client_audience: client_audience
              )
            end
            if ActiveModel::Type::Boolean.new.cast(attrs[:verify]) && credential.verified_at.nil?
              updates[:verified_by] = actor
              updates[:verified_at] = Time.current
            end
            if attrs[:state].present? && attrs[:state] != credential.state
              new_state = attrs[:state].to_s
              raise Invalid, "Choose waived or inactive; renewals must be recorded as a new row" unless %w[waived inactive].include?(new_state)
              if client_audience && new_state == "waived"
                raise Forbidden, "Only Cornerstone staff can waive a credential"
              end
              if %w[replaced inactive].include?(credential.state)
                raise Conflict, "This credential is already #{credential.state} and cannot change state."
              end

              updates[:state] = new_state
              updates[:state_reason] = attrs[:state_reason]
              updates[:state_changed_by] = actor
              updates[:state_changed_at] = Time.current
            end

            credential.update!(updates) if updates.any?

            if %w[waived inactive].include?(updates[:state])
              task_status = updates[:state] == "waived" ? "waived" : "cancelled"
              close_renewal_task!(company: company, employee: credential.employee, credential: credential,
                switch: switch, actor: actor, status: task_status,
                note: "Credential marked #{updates[:state]}: #{credential.state_reason}")
            end

            audit!(company: company, actor: actor, action: "employee_credential#update", record: credential,
              metadata: { credential_id: credential.id, employee_id: credential.employee_id,
                          state: credential.state, module_switch_id: switch.id })
            credential
          end
        end
      rescue ActiveRecord::RecordInvalid => error
        raise Invalid, error.record.errors.full_messages.to_sentence
      end

      def deactivate_for_termination!(employee, actor: nil)
        return 0 if Current.view_as_grant || employee.nil?

        now = Time.current
        deactivated = []
        EmployeeCredential.where(company_id: employee.company_id, employee_id: employee.id, state: "active").lock.find_each do |credential|
          credential.update!(
            state: "inactive",
            state_reason: "Employee terminated",
            state_changed_by: actor,
            state_changed_at: now
          )
          deactivated << credential
        end
        return 0 if deactivated.empty?

        unless employee.company.practice_copy?
          ModuleSwitch.with_open_or_skip(employee.company, KEY) do |switch|
            deactivated.each do |credential|
              close_renewal_task!(
                company: employee.company,
                employee: employee,
                credential: credential,
                switch: switch,
                actor: actor,
                status: "cancelled",
                note: "Employee terminated; credential reminders stopped"
              )
            end
          end
        end
        deactivated.size
      end

      private

      def parse_date!(raw, label)
        return raw if raw.is_a?(Date)
        raise Invalid, "Enter a valid #{label}" unless raw.to_s.match?(/\A\d{4}-\d{2}-\d{2}\z/)

        Date.iso8601(raw.to_s)
      rescue Date::Error
        raise Invalid, "Enter a valid #{label}"
      end

      def parse_optional_date!(raw, label)
        return nil if raw.nil? || (raw.is_a?(String) && raw.strip.empty?)

        parse_date!(raw, label)
      end

      def resolve_client_document!(company:, employee:, document_id:, client_audience:)
        return nil if document_id.nil? || (document_id.is_a?(String) && document_id.strip.empty?)

        doc = ClientDocument.where(company_id: company.id).find_by(id: document_id)
        raise Invalid, "Linked document was not found for this company" unless doc
        raise Invalid, "Archived documents cannot be linked" if doc.archived?
        if doc.employee_id.present? && doc.employee_id != employee.id
          raise Invalid, "Linked document belongs to another employee"
        end
        if client_audience && !doc.visible_to_client?
          raise Invalid, "Linked document is not available in the client portal"
        end

        ClientDocumentScanner.ensure_allowed!(doc, purpose: :download)
        doc
      rescue ClientDocumentScanner::Blocked => error
        raise Invalid, error.message
      end

      def close_renewal_task!(company:, employee:, credential:, switch:, actor:, status:, note:)
        task = EmployeeHrTask.find_by(
          company_id: company.id,
          employee_id: employee.id,
          task_key: "credential_renewal",
          source_type: "credential",
          source_id: credential.id,
          module_switch_id: switch.id,
          status: "open"
        )
        return unless task

        HrTaskWriter.complete!(
          task: task,
          actor: actor,
          status: status,
          note: note,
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
