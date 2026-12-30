# frozen_string_literal: true

module EmployeeContactHygiene
  class ClearSharedEmailService
    class Error < StandardError; end
    class Forbidden < Error; end
    # close_links_only was asked for, but some matching records can be cleared now.
    class Conflict < Error; end

    Result = Struct.new(
      :company_id,
      :company_name,
      :email,
      :cleared_count,
      :active_cleared_count,
      :inactive_cleared_count,
      :employee_ids,
      :retained_employee_ids,
      :retained_access_closed_employee_ids,
      keyword_init: true
    )

    # close_links_only: the panel's "Close shared-inbox links", promised to
    # change no email; refused if any matching record could be cleared now.
    def initialize(company:, email:, actor:, ip_address: nil, user_agent: nil, request_id: nil, close_links_only: false)
      @close_links_only = close_links_only
      @company = company
      @raw_email = email
      @actor = actor
      @ip_address = ip_address
      @user_agent = user_agent
      @request_id = request_id
    end

    def call!
      authorize!
      normalized_email = EmployeeContactValidator.normalize_email(@raw_email)
      raise Error, "Email address is required" if normalized_email.blank?

      result = nil
      now = Time.current

      Employee.transaction do
        @company.lock!
        authorize!

        matching = @company.employees
          .where(EmployeeContactValidator.normalized_email_node.eq(normalized_email))
          .order(:id)
          .lock
          .to_a

        # Retries after a successful clear return a 200 no-op with zero audit rows,
        # even if the placeholder mark was later removed.
        if matching.empty?
          result = Result.new(
            company_id: @company.id,
            company_name: @company.name,
            email: normalized_email,
            cleared_count: 0,
            active_cleared_count: 0,
            inactive_cleared_count: 0,
            employee_ids: [],
            retained_employee_ids: [],
            retained_access_closed_employee_ids: []
          )
          next
        end

        # A worker on certified payroll that is still kept (29 CFR 5.5(a)(3))
        # keeps their email: the database refuses to clear it, so leave them
        # out and say so rather than fail the whole clear.
        retained, matching = matching.partition { |employee| CertifiedPayroll::RetainedEmployee.hold(employee) }
        retained_ids = retained.map(&:id)
        cleared_ids = matching.map(&:id)
        active_count = matching.count(&:active?)
        inactive_count = cleared_ids.size - active_count
        placeholder = EmployeeContactValidator.placeholder_email?(normalized_email, organization_id: @company.organization_id)
        # Checked before any write: a hold released since the report loaded
        # must not turn "close links" into a clear.
        if @close_links_only && matching.any?
          raise Conflict, "Some records with this email can now be cleared, so no links were closed. Refresh the report and review the clear."
        end

        # Only kept workers still have the address and it is no longer marked
        # (a retry after a clear, then an unmark): nothing can change, so
        # report them rather than refuse.
        if matching.empty? && !placeholder
          result = Result.new(
            company_id: @company.id,
            company_name: @company.name,
            email: normalized_email,
            cleared_count: 0,
            active_cleared_count: 0,
            inactive_cleared_count: 0,
            employee_ids: [],
            retained_employee_ids: retained_ids,
            retained_access_closed_employee_ids: []
          )
          next
        end

        # Only explicitly marked or configured placeholder addresses can be bulk-cleared.
        # Unmarked duplicates and structural patterns require explicit marking first.
        unless placeholder
          raise Error, "Only marked or configured placeholder email addresses can be cleared in bulk. Mark this address as a placeholder first."
        end

        # A kept worker keeps the shared address, but what was emailed to that
        # shared inbox (a W-4 or W-9 link and its sessions, an app invite)
        # closes, as it does when the address is cleared.
        closed_ids = retained.select do |employee|
          EmployeeLinks::EmailChange.close_shared_inbox_access!(employee: employee, actor: @actor)
        end.map(&:id)

        # A retry that changes nothing and was already recorded writes no second entry.
        if matching.empty? && closed_ids.empty? && retained_receipt?(normalized_email, retained_ids)
          result = Result.new(
            company_id: @company.id,
            company_name: @company.name,
            email: normalized_email,
            cleared_count: 0,
            active_cleared_count: 0,
            inactive_cleared_count: 0,
            employee_ids: [],
            retained_employee_ids: retained_ids,
            retained_access_closed_employee_ids: []
          )
          next
        end

        if cleared_ids.any?
          @company.employees.where(id: cleared_ids).update_all(
            email: nil,
            email_verified_at: nil,
            contact_source: "staff",
            updated_at: now
          )
        end

        AuditLog.record!(
          user: @actor,
          organization_id: @company.organization_id,
          company_id: @company.id,
          action: "employee_contact_hygiene#clear_shared_emails",
          record_type: "companies",
          record_id: @company.id,
          subject_name: @company.name,
          metadata: {
            email: normalized_email,
            cleared_count: cleared_ids.size,
            active_cleared_count: active_count,
            inactive_cleared_count: inactive_count,
            employee_ids: cleared_ids,
            retained_employee_ids: retained_ids,
            retained_access_closed_employee_ids: closed_ids
          },
          ip_address: @ip_address,
          user_agent: @user_agent,
          request_id: @request_id
        )

        record_employee_audit_entries!(matching, now: now)
        # update_all skips Employee callbacks, so apply the employee app
        # consequences here, per locked row, from its ORIGINAL address: close
        # an open invite, audit, and save the notice to the old address.
        matching.each do |employee|
          EmployeeLinks::EmailChange.call(employee: employee, from: employee.email, to: nil, actor: @actor)
        end

        result = Result.new(
          company_id: @company.id,
          company_name: @company.name,
          email: normalized_email,
          cleared_count: cleared_ids.size,
          active_cleared_count: active_count,
          inactive_cleared_count: inactive_count,
          employee_ids: cleared_ids,
          retained_employee_ids: retained_ids,
          retained_access_closed_employee_ids: closed_ids
        )
      end

      result
    end

    private

    # The latest entry for this address, by this staff user, already names exactly these kept workers.
    def retained_receipt?(email, retained_ids)
      latest = AuditLog.where(company_id: @company.id, action: "employee_contact_hygiene#clear_shared_emails")
        .where("metadata ->> 'email' = ?", email).order(id: :desc).first
      latest.present? && latest.user_id == @actor.id && Array(latest.metadata["retained_employee_ids"]).sort == retained_ids.sort
    end

    def authorize!
      allowed = @actor.present? &&
        @company.present? &&
        @actor.can_access_company?(@company.id) &&
        StaffRolePolicy.allowed?(@actor, :manage_client_configuration, company: @company)
      raise Forbidden, StaffRolePolicy.error_message(:manage_client_configuration) unless allowed
    end

    def record_employee_audit_entries!(employees, now:)
      audit_actor = AuditActor.for_user(@actor)
      rows = employees.map do |emp|
        {
          user_id: @actor.id,
          organization_id: @company.organization_id,
          company_id: @company.id,
          action: "employees#clear_shared_email",
          record_type: "employees",
          record_id: emp.id,
          subject_name: emp.display_name,
          metadata: {
            bulk_clear: true,
            changed_fields: %w[contact_source email email_verified_at],
            before_values: {
              "email" => emp.email,
              "email_verified_at" => emp.email_verified_at&.iso8601,
              "contact_source" => emp.contact_source
            },
            after_values: {
              "email" => nil,
              "email_verified_at" => nil,
              "contact_source" => "staff"
            }
          },
          ip_address: @ip_address,
          user_agent: @user_agent,
          request_id: @request_id,
          event_category: "activity",
          actor_type: audit_actor&.type,
          actor_id: audit_actor&.id,
          actor_name: audit_actor&.name,
          actor_email: audit_actor&.email,
          actor_role: audit_actor&.role,
          created_at: now
        }
      end

      if (sign_in_as = Current.clerk_sign_in_as)
        rows.each do |row|
          next unless ClerkSignInAs::PERSON_ACTOR_TYPES.include?(row[:actor_type])

          row.merge!(sign_in_as.audit_attributes(organization_id: row[:organization_id], metadata: row[:metadata]))
        end
      end
      AuditLog.insert_all!(rows) if rows.any?
    end
  end
end
