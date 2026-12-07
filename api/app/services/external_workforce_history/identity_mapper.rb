# frozen_string_literal: true

module ExternalWorkforceHistory
  # Maps external workers (current and former) to Payroll employees.
  #
  # The system only proposes a match when exactly one employee is supported by
  # an existing AIRE time-tracking mapping, or by both email and name. Anything
  # else is ambiguous or unmatched for an operator to decide with a reason.
  # Existing mappings are never touched by an import, so operator decisions
  # survive every retry. Login-link verification is recorded separately and
  # never creates, binds or changes a sign-in.
  class IdentityMapper
    AIRE_SOURCE_TYPE = "aire_services"
    REASON_RANGE = (3..2000)

    def propose_for_snapshot!(company:, snapshot:)
      mapped = ExternalWorkforceIdentityMapping.where(company_id: company.id, source_system: snapshot.source_system)
        .pluck(:source_worker_id).to_set
      created = 0
      ExternalWorkforceSnapshotRecord.where(snapshot_id: snapshot.id, company_id: company.id, record_type: "worker")
        .order(:id).find_each do |record|
          next if mapped.include?(record.source_id)

          payload = record.payload
          candidates, basis = candidates_for(company, record.source_id, payload)
          disposition = if basis && candidates.one? then "proposed"
          elsif candidates.any? then "ambiguous"
          else "unmatched"
          end
          ExternalWorkforceIdentityMapping.create!(
            company: company, source_system: snapshot.source_system, source_worker_id: record.source_id,
            snapshot: snapshot, worker_record: record, worker_status: self.class.worker_status(payload),
            source_display_name: display_name(payload), source_email: normalize_email(payload["email"]),
            disposition: disposition, disposition_source: "system",
            proposed_employee_id: disposition == "proposed" ? candidates.first : nil,
            proposal_basis: disposition == "proposed" ? basis : nil,
            candidate_employee_ids: candidates
          )
          created += 1
        end
      created
    end

    # AIRE marks a separated worker with terminated_at/termination_effective_on
    # and a deactivated one with is_active false; both are former workers.
    def self.worker_status(payload)
      former = payload["terminated_at"].present? || payload["termination_effective_on"].present? || payload["is_active"] == false
      former ? "former" : "current"
    end

    def record_disposition!(company:, mapping_id:, disposition:, reason:, employee_id: nil, lock_version: nil, authorize:)
      disposition = disposition.to_s
      unless disposition.in?(ExternalWorkforceIdentityMapping::OPERATOR_DISPOSITIONS)
        raise Error.new("disposition_invalid", "Choose matched, unmatched, former worker archive only, or deferred for resolution.")
      end
      reason = clean_text!(reason, "reason_required", "Give a reason of at least 3 characters for this decision.")

      Gate.with_locked_company(company, authorize: authorize) do |locked_company, actor|
        mapping = locked_mapping!(locked_company, mapping_id, lock_version)
        employee = nil
        if disposition == "matched"
          employee = Employee.where(company_id: locked_company.id).lock("FOR SHARE").find_by(id: employee_id.to_s[/\A[1-9]\d*\z/])
          raise Error.new("employee_invalid", "Choose an employee in this company.") unless employee

          taken = ExternalWorkforceIdentityMapping.where(company_id: locked_company.id, source_system: mapping.source_system,
            employee_id: employee.id, disposition: "matched").where.not(id: mapping.id).exists?
          if taken
            raise Error.new("employee_already_mapped",
              "#{employee.full_name} is already matched to another external worker. Defer this worker for resolution instead.",
              status: :conflict)
          end
        elsif employee_id.present?
          raise Error.new("employee_not_allowed", "Only a matched decision names an employee.")
        end
        if disposition == "former_worker_archive_only" && mapping.worker_status != "former"
          raise Error.new("worker_not_former", "Archive only applies to a former worker.")
        end

        before = snapshot_of(mapping)
        mapping.assign_attributes(
          disposition: disposition, disposition_source: "operator", employee_id: employee&.id,
          decided_by_user_id: actor.id, decided_at: Time.current, decision_reason: reason
        )
        reset_login_link!(mapping) if mapping.employee_id_changed? || disposition != "matched"
        mapping.save!
        audit!(actor, locked_company, mapping, "external_workforce_history#identity_disposition_recorded",
          before: before, after: snapshot_of(mapping), reason: reason)
        mapping
      end
    end

    def record_login_link!(company:, mapping_id:, status:, note: nil, lock_version: nil, authorize:)
      status = status.to_s
      allowed = ExternalWorkforceIdentityMapping::LOGIN_LINK_STATUSES - %w[unverified]
      unless status.in?(allowed)
        raise Error.new("login_link_status_invalid", "Choose verified, not applicable (former worker), or mismatch flagged.")
      end
      note = note.to_s.strip.presence
      raise Error.new("note_too_long", "Keep the note under 2000 characters.") if note && note.length > REASON_RANGE.max
      if status == "mismatch_flagged"
        note = clean_text!(note, "note_required", "Describe the mismatch in at least 3 characters.")
      end

      Gate.with_locked_company(company, authorize: authorize) do |locked_company, actor|
        mapping = locked_mapping!(locked_company, mapping_id, lock_version)
        case status
        when "verified"
          unless mapping.disposition == "matched" && mapping.worker_status == "current"
            raise Error.new("login_link_needs_match", "Match a current worker to an employee before verifying their sign-in.",
              status: :conflict)
          end
          unless self.class.payroll_login_linked?(locked_company, mapping.employee_id)
            raise Error.new("payroll_login_missing",
              "This employee has no Payroll employee-app sign-in to verify. Invite them through the employee app first.",
              status: :conflict)
          end
        when "not_applicable_former"
          raise Error.new("worker_not_former", "Only a former worker's sign-in can be marked not applicable.") unless
            mapping.worker_status == "former"
        end

        before = snapshot_of(mapping)
        mapping.update!(login_link_status: status, login_link_verified_by_user_id: actor.id,
          login_link_verified_at: Time.current, login_link_note: note)
        audit!(actor, locked_company, mapping, "external_workforce_history#login_link_recorded",
          before: before, after: snapshot_of(mapping), note: note)
        mapping
      end
    end

    # Read only: whether the employee already has a Payroll employee-app login.
    # Nothing here creates or changes one.
    def self.payroll_login_linked?(company, employee_id)
      return false unless employee_id

      EmployeeAccountLink.where(company_id: company.id, employee_id: employee_id, status: "active").exists?
    end

    private

    def candidates_for(company, source_worker_id, payload)
      employees = Employee.where(company_id: company.id)
      source_ids = TimeTrackingSource.where(company_id: company.id, source_type: AIRE_SOURCE_TYPE).pluck(:id)
      if source_ids.any?
        uuid = TimeTrackingEmployeeMapping.normalize_uuid(payload["payroll_integration_uuid"])
        scope = TimeTrackingEmployeeMapping.where(company_id: company.id, time_tracking_source_id: source_ids)
        by_identity = scope.where(source_user_id: source_worker_id)
        by_identity = by_identity.or(scope.where(source_user_uuid: uuid)) if uuid
        mapped = employees.where(id: by_identity.select(:employee_id)).order(:id).pluck(:id)
        return [ mapped, "existing_time_tracking_mapping" ] if mapped.any?
      end

      email = normalize_email(payload["email"])
      first = normalize_name(payload["first_name"])
      last = normalize_name(payload["last_name"])
      by_email = email ? employees.where("lower(btrim(email)) = ?", email).pluck(:id) : []
      by_name = first && last ? employees.where("lower(btrim(first_name)) = ? AND lower(btrim(last_name)) = ?", first, last).pluck(:id) : []
      candidates = (by_email | by_name).sort
      basis = by_email.one? && by_name.one? && by_email == by_name ? "email_and_name" : nil
      [ candidates, basis ]
    end

    def locked_mapping!(company, mapping_id, lock_version)
      mapping = ExternalWorkforceIdentityMapping.lock.find_by(id: mapping_id.to_s[/\A[1-9]\d*\z/], company_id: company.id)
      raise Error.new("mapping_not_found", "Worker mapping not found.", status: :not_found) unless mapping
      if !lock_version.nil? && lock_version.to_s != mapping.lock_version.to_s
        raise Error.new("mapping_changed", "Someone else changed this worker mapping. Reload and try again.", status: :conflict)
      end

      mapping
    end

    def reset_login_link!(mapping)
      return if mapping.login_link_status.in?(%w[unverified not_applicable_former mismatch_flagged])

      mapping.assign_attributes(login_link_status: "unverified", login_link_verified_by_user_id: nil,
        login_link_verified_at: nil, login_link_note: nil)
    end

    def clean_text!(value, code, message)
      text = value.to_s.strip
      raise Error.new(code, message) unless REASON_RANGE.cover?(text.length)

      text
    end

    def snapshot_of(mapping)
      mapping.slice(:disposition, :disposition_source, :employee_id, :login_link_status)
    end

    def display_name(payload)
      [ payload["first_name"], payload["last_name"] ].map { |part| part.to_s.strip }.compact_blank.join(" ").presence&.truncate(200)
    end

    def normalize_email(value)
      value.to_s.strip.downcase.presence
    end

    def normalize_name(value)
      value.to_s.squish.downcase.presence
    end

    def audit!(actor, company, mapping, action, **metadata)
      AuditLog.record!(
        user: actor, organization_id: company.organization_id, company_id: company.id, action: action,
        record_type: "ExternalWorkforceIdentityMapping", record_id: mapping.id, event_category: "configuration",
        metadata: { source_system: mapping.source_system, source_worker_id: mapping.source_worker_id,
                    worker_status: mapping.worker_status }.merge(metadata)
      )
    end
  end
end
