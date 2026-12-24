# frozen_string_literal: true

module Timekeeping
  # Whether an approver may review, send back or correct their own shifts.
  #
  # Off by default, and per approver: a company turns it on only for named
  # people (TimekeepingSelfApprovalGrant), so adding a new reviewer later never
  # quietly lets them approve their own time. With no grant, every check here
  # answers exactly as before: a person linked to the shift's employee can't
  # review it.
  #
  # Every decision or correction someone records on their own shift is marked
  # in its metadata ("self_review") and gets its own audit entry, so review
  # history and reports can say "Approved own time".
  module SelfApproval
    METADATA_KEY = "self_review"
    AUDIT_ACTION = "timekeeping_shift_review#self_review"

    LABELS = {
      "approved" => "Approved own time",
      "needs_correction" => "Sent back own time",
      "denied" => "Denied own time",
      "pending" => "Undid review of own time",
      "correction" => "Fixed own time"
    }.freeze

    module_function

    # True when the actor has an unrevoked self-approval grant for the company.
    # lock: pass "FOR SHARE" inside a review transaction, so a revoke waits for
    # an in-flight review and is seen by every later one.
    def permitted?(company:, actor:, lock: nil)
      return false unless company && actor

      scope = TimekeepingSelfApprovalGrant.active.where(company_id: company.id, user_id: actor.id)
      scope = scope.lock(lock) if lock
      scope.exists?
    end

    # Employee ids the actor may not review in this company: their own linked
    # employee records, or none once they hold a grant.
    def blocked_employee_ids(company:, actor:, lock: nil)
      return Set.new if permitted?(company: company, actor: actor, lock: lock)

      EmployeeAccountLink.where(company_id: company.id, user_id: actor.id).pluck(:employee_id).to_set
    end

    # The single-shift check in ShiftReview's locked review path.
    def blocks?(company:, actor:, employee_id:, lock: nil)
      return false unless own_shift?(company_id: company.id, employee_id: employee_id, actor_user_id: actor.id)

      !permitted?(company: company, actor: actor, lock: lock)
    end

    def own_shift?(company_id:, employee_id:, actor_user_id:)
      return false if company_id.blank? || employee_id.blank? || actor_user_id.blank?

      EmployeeAccountLink.where(company_id: company_id, employee_id: employee_id, user_id: actor_user_id).exists?
    end

    def self_review?(record)
      metadata = record.respond_to?(:metadata) ? record.metadata : nil
      metadata.is_a?(Hash) && metadata[METADATA_KEY] == true
    end

    # "Approved own time" and friends for a decision or correction, or nil.
    def label_for(record)
      return unless self_review?(record)

      key = record.is_a?(TimekeepingShiftCorrection) ? "correction" : record.review_status.to_s
      LABELS.fetch(key, "Reviewed own time")
    end

    # before_create on TimekeepingShiftReviewDecision and TimekeepingShiftCorrection.
    # Imported history (external_origin) and system auto-approval are never
    # marked: no person reviewed their own time there.
    # The mark is always this check's answer: a caller-supplied
    # "self_review" key is dropped from imported records and from anyone
    # else's shift.
    def mark!(record)
      # String keys first, so a symbol :self_review or :external_origin can't slip past.
      metadata = (record.metadata.is_a?(Hash) ? record.metadata.stringify_keys : {}).except(METADATA_KEY)
      own = !metadata.key?("external_origin") &&
        own_shift?(company_id: record.company_id, employee_id: record.employee_id, actor_user_id: record.actor_user_id)
      record.metadata = own ? metadata.merge(METADATA_KEY => true) : metadata
    end

    # after_create on the same records: a separate audit entry, so a search of
    # the audit trail for self-approvals finds every one.
    def audit!(record)
      return unless self_review?(record)

      AuditLog.record!(
        user: record.actor_user, organization_id: record.company&.organization_id, company_id: record.company_id,
        action: AUDIT_ACTION, record_type: record.class.name, record_id: record.id,
        event_category: "security",
        metadata: {
          "self_review" => true,
          "label" => label_for(record),
          "shift_id" => record.shift_id,
          "employee_id" => record.employee_id,
          "review_status" => (record.review_status if record.respond_to?(:review_status)),
          "decision_source" => (record.decision_source if record.respond_to?(:decision_source)),
          "revision_number" => (record.revision_number if record.respond_to?(:revision_number))
        }.compact
      )
    end
  end
end
