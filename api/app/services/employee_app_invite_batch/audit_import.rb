# frozen_string_literal: true

class EmployeeAppInviteBatch
  # Keeps a group safe while two releases run side by side. The release before
  # employee_app_invite_groups kept progress only in audit rows, and during a
  # deploy its web or worker process can still start a group or work through
  # part of one (either release's, since both write the queued row). This
  # copies those audit rows into the tables, so nobody is sent a second
  # invite and the one-group-per-company rule holds across both.
  #
  # Every copy skips what's already there, so running it again changes
  # nothing. It can be deleted once no process runs the older release and a
  # day (SHOWN_FOR) has passed.
  module AuditImport
    module_function

    # Call under EmployeeAppInviteBatch.with_company_lock.
    def groups!(company)
      known = EmployeeAppInviteGroup.where(company_id: company.id, started_at: SHOWN_FOR.ago..).pluck(:queued_audit_log_id)
      missing(company, known).order(:id).each { |row| import_group(company, row) }
    end

    def groups_missing?(company)
      known = EmployeeAppInviteGroup.where(company_id: company.id, started_at: SHOWN_FOR.ago..).pluck(:queued_audit_log_id)
      missing(company, known).exists?
    end

    # A newer group an older process started, which marks nothing in the tables.
    def superseded?(group)
      AuditLog.where(company_id: group.company_id, action: QUEUED, created_at: group.started_at..)
        .where("id > ?", group.queued_audit_log_id).exists?
    end

    # Results and the finish an older process recorded for a group still open.
    # Reads only what isn't stored yet: the page polls this.
    def progress!(group)
      return if group.finished_at

      stored = EmployeeAppInviteGroupResult.where(employee_app_invite_group_id: group.id, company_id: group.company_id)
      rows = audit_rows(group, RESULT).where.not(record_id: nil).where.not(record_id: stored.select(:employee_id)).pluck(:record_id, :subject_name, :metadata, :created_at)
      if rows.any?
        EmployeeAppInviteGroupResult.insert_all(rows.map do |employee_id, name, metadata, created_at|
          { company_id: group.company_id, employee_app_invite_group_id: group.id, employee_id: employee_id,
            employee_name: name.presence || "Employee", outcome: metadata["outcome"].presence || "error",
            message: metadata["message"], staff_only: metadata["staff_only"] == true, created_at: created_at }
        end, unique_by: :idx_ea_invite_group_results_person)
      end
      finished_at = audit_rows(group, FINISHED).minimum(:created_at)
      group.update!(finished_at: finished_at) if finished_at
    end

    def missing(company, known)
      AuditLog.where(company_id: company.id, action: QUEUED, created_at: SHOWN_FOR.ago..).where.not(id: known)
    end

    def audit_rows(group, action)
      AuditLog.where(company_id: group.company_id, action: action, created_at: group.started_at..)
        .where("metadata ->> 'batch_id' = ?", group.queued_audit_log_id.to_s).order(:id)
    end

    # One unreadable row must not block the company's other groups. Both releases
    # write whole rows, so this never drops a real group.
    def readable?(metadata)
      metadata.is_a?(Hash) && OPERATIONS.include?(metadata["operation"]) &&
        metadata["request_key"].is_a?(String) && metadata["request_key"].present? &&
        metadata["employee_ids"].is_a?(Array) && metadata["employee_ids"].any? &&
        metadata["employee_ids"].all?(Integer) &&
        (metadata["actor_id"].nil? || metadata["actor_id"].is_a?(Integer))
    end

    def import_group(company, row)
      metadata = row.metadata
      unless readable?(metadata)
        Rails.logger.warn("[EmployeeAppInviteBatch] Skipped unreadable queued audit row #{row.id} for company #{company.id}")
        return
      end
      return if EmployeeAppInviteGroup.exists?(company_id: company.id, request_key: metadata.fetch("request_key"))

      groups = EmployeeAppInviteGroup.where(company_id: company.id)
      groups.open.where(queued_audit_log_id: ...row.id).update_all(superseded_at: row.created_at, updated_at: Time.current)
      newer = groups.where(queued_audit_log_id: (row.id + 1)..).order(:queued_audit_log_id).first
      group = groups.create!(
        queued_audit_log_id: row.id, operation: metadata.fetch("operation"), request_key: metadata.fetch("request_key"),
        employee_ids: metadata.fetch("employee_ids"), started_by_user_id: User.where(id: metadata["actor_id"]).pick(:id),
        started_by_name: row.actor_name, started_by_staff: row.actor_type == "staff_user",
        ip_address: row.ip_address, user_agent: row.user_agent, request_id: row.request_id,
        started_at: row.created_at, superseded_at: newer&.started_at
      )
      progress!(group)
    end
  end
end
