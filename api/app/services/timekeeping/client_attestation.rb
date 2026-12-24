# frozen_string_literal: true

module Timekeeping
  # The firm attestation entry point requires staff configuration privileges.
  # Use the same clock validators and policy evaluator under client review
  # locks. Return only a receipt, even on replay. Detail is read separately.
  class ClientAttestation < PhoneClock
    private

    def perform_employer_attestation!(shift_id:, exception_type:, action_key:, reason:, evidence_summary:,
      work_date:, related_shift_id:, expected_revision_token:, action_name:, controller_path:)
      key = normalize_action_key!(action_key)
      id = normalize_required_id!(shift_id, code: "invalid_shift_id", message: "Supply a valid shift ID.")
      token = normalize_optional_revision_token!(expected_revision_token)
      type = normalize_exception_type!(exception_type)
      date = parse_optional_date!(work_date, code: "invalid_work_date", message: "Supply a valid YYYY-MM-DD Pacific/Guam work date.")
      pair_id = normalize_optional_shift_id!(related_shift_id)
      spec = {
        exception_type: type,
        work_date: type == "meal_waiver" ? date : nil,
        related_shift_id: type == "split_shift_emergency" ? pair_id : nil,
        reason: normalize_required_text!(reason, code: "invalid_reason", message: "Provide a reason for this attestation.", max: MAX_REASON_LENGTH),
        evidence_summary: normalize_required_text!(evidence_summary, code: "invalid_evidence_summary", message: "Provide supporting documentation for this attestation.", max: MAX_REASON_LENGTH),
        worker_consented: false, worker_reported_employer_consent: false,
        extraordinary_emergency: type == "split_shift_emergency"
      }

      ShiftReview.new(audience: :client).with_shift_review_locks(
        company: company, actor: actor, shift_id: id, request_method: "POST", action_name: action_name
      ) do |company:, actor:, subject:, shift:, activation:, now:, **|
        # Self-approval (Timekeeping::SelfApproval) lets a named approver review
        # their own shift, never attest their own exception: refused here even
        # when the review locks allow it, as PhoneClock#attest_exception! does.
        if SelfApproval.own_shift?(company_id: company.id, employee_id: subject.employee_id, actor_user_id: actor.id)
          raise ForbiddenError.new("self_attestation_forbidden", "A worker cannot attest their own timekeeping exception.")
        end

        fingerprint = build_extended_fingerprint(channel: "employer_review", action_type: "attest_exception",
          company_id: company.id, clock_subject_id: subject.id,
          params: spec.merge(actor_user_id: actor.id, shift_id: id, expected_revision_token: token, work_date: spec[:work_date]&.iso8601))
        existing = TimekeepingClockAction.find_by(company: company, clock_subject: subject, action_key: key)
        if existing
          unless existing.action_type == "attest_exception" && existing.actor_user_id == actor.id &&
              ActiveSupport::SecurityUtils.secure_compare(existing.request_fingerprint, fingerprint)
            raise ConflictError.new("clock_action_key_reused", "This action key was already used for a different clock action.")
          end
          next Result.new(status_code: 201, payload: existing.outcome_payload.slice("action", "saved", "status", "timezone"), replayed: true)
        end

        evaluated = evaluate_attestation!(company, subject, shift, now, spec, token)
        related = lock_pair!(company, subject, evaluated[:related_shift].id) if evaluated[:related_shift]
        identity = { company_id: company.id, shift: shift, exception_type: type, work_date: evaluated[:work_date], related_shift_id: related&.id }
        if same_actor_submitted_worker_evidence?(**identity, subject: subject, actor_user_id: actor.id)
          raise ForbiddenError.new("self_attestation_forbidden", "The person who submitted worker evidence cannot also attest for the employer.")
        end
        if duplicate_exception_exists?(**identity, selected_pair: evaluated[:selected_pair], authority_kind: "employer_attestation")
          raise ConflictError.new("exception_already_recorded", "Employer attestation has already been recorded for this exception.")
        end

        common = { company: company, clock_subject: subject, employee_id: subject.employee_id, actor_user: actor,
          shift: shift, capture_channel: "employer_review" }
        row = TimekeepingShiftException.create!(
          **common, **spec.except(:worker_reported_employer_consent, :work_date, :related_shift_id),
          related_shift: related, module_switch: activation, authority_kind: "employer_attestation",
          recorded_at: now, work_date: evaluated[:work_date], workweek_started_on: evaluated[:workweek_started_on],
          timezone: shift.timezone, employer_consented: type == "meal_waiver", client_action_key: derived_child_action_key(key, "emp_attest"),
          metadata: evaluated[:metadata].except("worker_reported_employer_consent").merge(
            "attested_by_role" => actor.role, "attested_by_user_id" => actor.id.to_s, "attestation_request_fingerprint" => fingerprint
          )
        )
        payload = { "action" => "attest_exception", "saved" => true, "status" => shift.status, "timezone" => shift.timezone }
        TimekeepingClockAction.create!(**common, action_type: "attest_exception", action_key: key, request_fingerprint: fingerprint,
          outcome_kind: "succeeded", response_status: 201, outcome_payload: payload)
        AuditLog.record!(user: actor, organization_id: company.organization_id, company_id: company.id,
          action: "timekeeping_phone_clock#attest_exception", record_type: "TimekeepingShift", record_id: shift.id,
          event_category: "payroll_admin", metadata: {
            shift_id: shift.id, clock_subject_id: subject.id, employee_id: subject.employee_id, exception_id: row.id,
            exception_type: type, authority_kind: row.authority_kind, related_shift_id: related&.id, work_date: row.work_date.iso8601,
            timezone: shift.timezone, actor_user_id: actor.id, actor_role: actor.role, action_key: key, request_fingerprint: fingerprint
          })
        Result.new(status_code: 201, payload: payload, replayed: false)
      end
    end

    def lock_pair!(company, subject, id)
      pair = subject.shifts.not_undone.where(company_id: company.id).lock("FOR UPDATE").find_by(id: id)
      raise ForbiddenError unless pair

      refuse_locked_exception_dates!(company.id, pair)
      pair
    end

    def evaluate_attestation!(company, subject, shift, now, spec, token)
      refuse_locked_exception_dates!(company.id, shift, work_date: spec[:work_date])
      lock_pair!(company, subject, spec[:related_shift_id]) if spec[:related_shift_id]
      raise ValidationError.new("invalid_expected_revision", "Supply the current shift revision.") unless token

      breaks = shift.breaks.not_undone.where(company_id: company.id).chronological.to_a
      snapshot = ShiftReview.new(audience: :client).material_snapshot_for_shift(company: company, shift: shift, now: now, breaks: breaks)
      unless snapshot[:revision_token] == token
        raise ConflictError.new("stale_review_revision", "This shift was updated. Refresh to inspect the latest evidence before attesting.")
      end
      effective = snapshot[:effective_proxy]
      related = load_effective_related_shifts(company, subject, shift, effective, now).map do |other|
        other.id == shift.id ? effective : ShiftReview.effective_shift_proxy_for(other)
      end
      evaluated = evaluate_worker_exception(exc_spec: spec, shift: effective, shift_breaks: breaks, related_shifts: related,
        company_id: company.id, now: now, require_completed_pair: spec[:extraordinary_emergency], reject_ambiguous_pair: spec[:extraordinary_emergency])
      error = evaluated[:error]
      raise ConflictError.new(error[:code], error[:message]) if error

      evaluated
    end
  end
end
