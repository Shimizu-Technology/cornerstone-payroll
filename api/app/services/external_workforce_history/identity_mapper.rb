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

    # Creates a mapping for each worker not yet mapped. A worker already mapped
    # keeps every operator decision; only the facts AIRE reports (name, email,
    # current or former) are refreshed from the newest snapshot, so a worker
    # who later separates can still be archived. The employees and AIRE
    # time-tracking links are read once, not once per worker.
    def propose_for_snapshot!(company:, snapshot:, actor: nil)
      existing = ExternalWorkforceIdentityMapping.where(company_id: company.id, source_system: snapshot.source_system)
        .index_by(&:source_worker_id)
      newer_worker_ids = worker_ids_in_later_snapshots(company, snapshot)
      context = proposal_context(company)
      created = 0
      ExternalWorkforceSnapshotRecord.where(snapshot_id: snapshot.id, company_id: company.id, record_type: "worker")
        .order(:id).find_each do |record|
          if (mapping = existing[record.source_id])
            refresh_worker_facts!(company, mapping, record.payload, actor) unless newer_worker_ids.include?(record.source_id)
            next
          end

          payload = record.payload
          candidates, basis = candidates_for(context, record.source_id, payload)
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
        save_matched!(mapping, employee)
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

    # Read only: whether the employee already has a Payroll employee-app login
    # that can sign in today: an active link, held by an active user, that is
    # not locked out of activation. Nothing here creates or changes one.
    def self.payroll_login_linked?(company, employee_id)
      employee_id.present? && payroll_login_employee_ids(company, [ employee_id ]).include?(employee_id)
    end

    def self.payroll_login_employee_ids(company, employee_ids)
      ids = Array(employee_ids).compact.uniq
      return Set.new if ids.empty?

      EmployeeAccountLink.portal_eligible.where(company_id: company.id, employee_id: ids, status: "active")
        .joins(:user).where(users: { active: true }).distinct.pluck(:employee_id).to_set
    end

    private

    # Everything candidates_for needs, read once per snapshot.
    ProposalContext = Data.define(:employee_ids, :by_email, :by_name, :tracked_by_user_id, :tracked_by_uuid)

    def proposal_context(company)
      employees = Employee.where(company_id: company.id).select(:id, :email, :first_name, :last_name, :status).to_a
      by_email = employees.each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |employee, index|
        (key = normalize_email(employee.email)) && index[key] << employee.id
      end
      by_name = employees.each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |employee, index|
        first = normalize_name(employee.first_name)
        last = normalize_name(employee.last_name)
        index[[ first, last ]] << employee.id if first && last
      end
      source_ids = TimeTrackingSource.where(company_id: company.id, source_type: AIRE_SOURCE_TYPE).pluck(:id)
      tracked = if source_ids.empty? then []
      else
        TimeTrackingEmployeeMapping.where(company_id: company.id, time_tracking_source_id: source_ids)
          .pluck(:source_user_id, :source_user_uuid, :employee_id)
          .map { |user_id, uuid, employee_id| [ user_id.to_s, TimeTrackingEmployeeMapping.normalize_uuid(uuid), employee_id ] }
      end
      ProposalContext.new(
        employee_ids: employees.to_set(&:id), by_email: by_email, by_name: by_name,
        tracked_by_user_id: tracked.group_by(&:first), tracked_by_uuid: tracked.group_by { |row| row[1] }
      )
    end

    def candidates_for(context, source_worker_id, payload)
      uuid = TimeTrackingEmployeeMapping.normalize_uuid(payload["payroll_integration_uuid"])
      by_user_id = context.tracked_by_user_id.fetch(source_worker_id.to_s, [])
      tracked = (by_user_id + (uuid ? context.tracked_by_uuid.fetch(uuid, []) : [])).uniq
      mapped = tracked.map(&:last).select { |employee_id| context.employee_ids.include?(employee_id) }.uniq.sort
      if mapped.any?
        # The same AIRE user ID saved with a different permanent identity is
        # a conflict for an operator to settle, never an automatic match.
        conflicting = uuid && by_user_id.any? { |_id, saved_uuid, _employee| saved_uuid && saved_uuid != uuid }
        return [ mapped, conflicting ? nil : "existing_time_tracking_mapping" ]
      end

      email = normalize_email(payload["email"])
      first = normalize_name(payload["first_name"])
      last = normalize_name(payload["last_name"])
      by_email = email ? context.by_email.fetch(email, []) : []
      by_name = first && last ? context.by_name.fetch([ first, last ], []) : []
      candidates = (by_email | by_name).sort
      basis = by_email.one? && by_name.one? && by_email == by_name ? "email_and_name" : nil
      [ candidates, basis ]
    end

    # Source IDs of workers that a newer finished snapshot also contains. An
    # older snapshot completing late must not roll those workers' facts back,
    # but a newer snapshot that omits a worker says nothing about that worker,
    # so the older snapshot's facts still apply to them.
    def worker_ids_in_later_snapshots(company, snapshot)
      later = ExternalWorkforceSnapshot.where(company_id: company.id, source_system: snapshot.source_system,
        status: %w[completed verified]).where("id > ?", snapshot.id).pluck(:id)
      return Set.new if later.empty?

      ExternalWorkforceSnapshotRecord.where(company_id: company.id, snapshot_id: later, record_type: "worker")
        .distinct.pluck(:source_id).to_set
    end

    # Name, email and current/former come from AIRE, not from an operator.
    # A change that would contradict an operator's decision never applies:
    # a worker decided "archive only" stays former, and a sign-in check that
    # no longer fits the new status goes back to unverified.
    def refresh_worker_facts!(company, mapping, payload, actor)
      status = self.class.worker_status(payload)
      before = mapping.slice(:worker_status, :source_display_name, :source_email, :login_link_status)
      mapping.assign_attributes(source_display_name: display_name(payload), source_email: normalize_email(payload["email"]))
      if status != mapping.worker_status && !(status == "current" && mapping.disposition == "former_worker_archive_only")
        mapping.worker_status = status
        clear_login_link!(mapping) if (status == "former" && mapping.login_link_status == "verified") ||
          (status == "current" && mapping.login_link_status == "not_applicable_former")
      end
      return unless mapping.changed?

      mapping.save!
      return unless actor

      audit!(actor, company, mapping, "external_workforce_history#worker_facts_refreshed",
        before: before, after: mapping.slice(:worker_status, :source_display_name, :source_email, :login_link_status))
    end

    def save_matched!(mapping, employee)
      mapping.save!
    rescue ActiveRecord::RecordNotUnique => error
      # Two operators matching the same employee at once: the database's
      # one-worker-per-employee index decides, and the loser gets the same
      # answer as the up-front check.
      raise unless error.message.include?("idx_ext_workforce_mappings_employee")

      raise Error.new("employee_already_mapped",
        "#{employee&.full_name || 'This employee'} is already matched to another external worker. Defer this worker for resolution instead.",
        status: :conflict)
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

      clear_login_link!(mapping)
    end

    def clear_login_link!(mapping)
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
