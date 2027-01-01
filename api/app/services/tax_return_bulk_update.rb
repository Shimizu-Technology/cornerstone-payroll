# frozen_string_literal: true

# One bulk change to many Tax returns (assign a preparer or reviewer, move
# stage, set a due date or priority, or mark the 8879 signature requested).
# Each return changes in its own savepoint with the same rules as editing it
# one at a time: the row is locked, the stage it enters is locked FOR SHARE,
# the model validations and the database signature-before-filing rule apply,
# workflow events are appended and one mutation is audited per changed
# return. A refused return never undoes another one; its result says why.
#
# Run it inside the Tax staff scope. Each change is audited inside its own
# savepoint: if that write fails the change rolls back, and
# TaxAuditable::AuditWriteFailed stops the batch, so nothing changes without
# its audit entry. The closing summary entry is best effort: by then every
# change has its own entry, and the run's row (TaxReturnBulkRun) holds the
# outcome, so a failed summary write never turns committed changes into an
# error.
class TaxReturnBulkUpdate
  class InvalidRequest < StandardError
    attr_reader :code

    def initialize(code, message)
      @code = code
      super(message)
    end
  end

  # A return that ran this long heartbeats again before it commits.
  SLOW_ROW = 30.seconds
  ACTIONS = %w[assign_preparer assign_reviewer move_stage set_due_date set_priority request_signature].freeze
  # Up to this many run inside the request; more go to TaxReturnBulkUpdateJob.
  INLINE_LIMIT = 100
  # The most one bulk change may touch.
  MAX_ROWS = 2_000
  AUDIT_ACTION = "api/v1/tax_practice/tax_returns#bulk"
  # Plain reasons for a refused row, shown next to the return.
  MESSAGES = {
    "not_found" => "This return isn’t in your practice any more.",
    "signature_required_before_filing" => "Needs the taxpayer’s signature marked Signed or Waived first.",
    "tax_review_required" => TaxReturn::REVIEW_MESSAGES.fetch(TaxReturn::REVIEW_REQUIRED),
    "already_signed" => "Already signed or waived.",
    "invalid" => "This return couldn’t be changed."
  }.freeze

  Result = Struct.new(:id, :outcome, :code, :message, keyword_init: true) do
    def to_h
      super.compact
    end
  end

  # The value for an action, checked once before any row changes. Raises
  # InvalidRequest for a value no row could take.
  def self.normalize_value!(action, value, organization)
    case action
    when "assign_preparer", "assign_reviewer"
      return nil if value.blank?

      id = positive_id(value)
      raise InvalidRequest.new("bulk_value_invalid", "Choose a person on your Tax team") unless id
      unless TaxStaffAccessGrant.lookup_active(user_id: id, organization_id: organization.id)
        raise InvalidRequest.new("bulk_value_invalid", "That person isn’t on your Tax team")
      end

      id
    when "move_stage"
      id = positive_id(value)
      stage = id && TaxWorkflowStage.for_organization(organization).find_by(id: id)
      raise InvalidRequest.new("bulk_value_invalid", "Choose a stage") unless stage
      raise InvalidRequest.new("bulk_value_invalid", "That stage is turned off") unless stage.is_active

      id
    when "set_due_date"
      return nil if value.blank?

      date = begin
        Date.iso8601(value.to_s)
      rescue ArgumentError
        nil
      end
      raise InvalidRequest.new("bulk_value_invalid", "Enter a due date") unless date&.year&.between?(1990, 2100)

      date.iso8601
    when "set_priority"
      raise InvalidRequest.new("bulk_value_invalid", "Choose a priority") unless TaxReturn::PRIORITIES.include?(value.to_s)

      value.to_s
    when "request_signature"
      nil
    else
      raise InvalidRequest.new("bulk_action_invalid", "Unknown bulk action")
    end
  end

  def self.positive_id(value)
    id = value.to_s
    id.to_i if id.match?(TenantScope::POSITIVE_ID) && id.to_i <= 2**63 - 1
  end

  # Whether the person who asked may still change returns: an active Tax
  # staff grant and the Tax workspace on. A queued job checks again.
  def self.staff_allowed?(user, organization)
    return false unless user && organization&.active?
    return false if TaxStaffAccess::GrantService::INELIGIBLE_USER_ROLES.include?(user.role)
    return false unless TaxStaffAccessGrant.lookup_active(user_id: user.id, organization_id: organization.id)

    sql = ActiveRecord::Base.sanitize_sql_array([
      "SELECT ? = ANY (active_switch_keys) FROM organization_module_runtime_state(?)",
      OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY, organization.id
    ])
    ActiveRecord::Base.uncached { ActiveRecord::Base.connection.select_value(sql) } == true
  end

  attr_reader :organization, :actor, :action, :value

  # audit_context: ip_address, user_agent and request_id of the request
  # that asked for the change. row_guard, when given, is called first inside
  # each return's transaction (TaxReturnBulkRun#heartbeat!): its fenced
  # UPDATE locks the run's row until that return commits, so however long
  # the return takes, no stale check can close the run part way through
  # it. If it raises, that return changes nothing and the run stops there.
  # A return that took longer than SLOW_ROW beats again just before it
  # commits, so the gap before the next return's heartbeat stays short.
  def initialize(organization:, actor:, action:, value:, audit_context: {}, selection: "ids", run_id: nil, row_guard: nil)
    @organization = organization
    @actor = actor
    @action = action
    @value = value
    @audit_context = audit_context.to_h.symbolize_keys.slice(:ip_address, :user_agent, :request_id)
    @selection = selection
    @run_id = run_id
    @row_guard = row_guard
    @moved = []
  end

  # Applies the change to each ID in order and returns the results. Yields
  # (processed, results) every `every` rows and at the end, for progress.
  # Pass `results` to collect into the caller's own array: each row's result
  # is appended as soon as that row commits, so a run that stops part way
  # still shows which returns changed.
  #
  # Client status emails for moved returns (TaxReturns::StageNotice) are
  # recorded in batches after those returns commit: at each progress
  # checkpoint and once more at the end, even when the run stops part way,
  # so every return that did move gets the email a single move would send.
  # A run fenced out (TaxReturnBulkRun::Fenced) writes nothing more, emails
  # included: the moves already committed before the fence keep their
  # changes, and the emails not yet recorded for them are logged as dropped.
  def run(ids, every: 25, results: [])
    ids.each_with_index do |id, index|
      result = apply_one(id)
      # A refused return rolled back with its heartbeat: check in now, so a
      # long run of refusals still reads as alive and still stops if fenced.
      @row_guard&.call unless @row_committed
      results << result
      next unless ((index + 1) % every).zero?

      send_stage_notices
      yield(index + 1, results) if block_given?
    end
    send_stage_notices
    yield(ids.size, results) if block_given?
    record_summary(results)
    results
  rescue TaxReturnBulkRun::Fenced
    @fenced = true
    unless @moved.empty?
      Rails.logger.warn("[tax_return_bulk_update] run #{@run_id} was closed while running; " \
        "client emails not recorded for #{@moved.size} moved returns: #{@moved.map { |tax_return, _| tax_return.id }.join(',')}")
    end
    raise
  ensure
    send_stage_notices unless @fenced
  end

  def self.tally(results)
    {
      changed: results.count { |result| result.outcome == "changed" },
      unchanged: results.count { |result| result.outcome == "unchanged" },
      failed: results.count { |result| result.outcome == "failed" }
    }
  end

  private

  def apply_one(id)
    tax_return = nil
    previous_stage_id = nil
    @row_committed = false
    outcome = TaxReturn.transaction(requires_new: true) do
      row_started_at = Time.current
      @row_guard&.call
      # One locked read: a return deleted meanwhile is simply not found.
      tax_return = TaxReturn.for_organization(organization).lock.find_by(id: id)
      row_outcome = if tax_return
        previous_stage_id = tax_return.tax_workflow_stage_id
        change_one(tax_return)
      else
        :not_found
      end
      @row_guard&.call if @row_guard && Time.current - row_started_at > SLOW_ROW
      row_outcome
    end
    @row_committed = true
    # After the row commits, so nothing the hook does can undo the move.
    after_stage_moved(tax_return, previous_stage_id) if outcome == :changed && action == "move_stage"
    case outcome
    when :not_found then failed(id, "not_found")
    when :stage_missing then failed(id, "invalid")
    when :already_signed then Result.new(id: id, outcome: "unchanged", code: "already_signed", message: MESSAGES["already_signed"])
    when :unchanged then Result.new(id: id, outcome: "unchanged")
    else Result.new(id: id, outcome: "changed")
    end
  rescue ActiveRecord::RecordInvalid
    return failed(id, "signature_required_before_filing") if tax_return&.signature_refused?
    return failed(id, "tax_review_required") if tax_return&.review_refusal == TaxReturn::REVIEW_REQUIRED

    failed(id, "invalid", tax_return)
  rescue ActiveRecord::RecordNotUnique
    failed(id, "invalid")
  rescue ActiveRecord::StatementInvalid => error
    if error.message.include?(TaxReturnReviewGuards::REVIEW_ERROR) || error.message.include?(TaxReturnReviewGuards::FILING_CHECK)
      return failed(id, "tax_review_required")
    end
    raise unless signature_violation?(error)

    failed(id, "signature_required_before_filing")
  end

  # Inside the row's savepoint: :unchanged, :already_signed or :changed.
  def change_one(tax_return)
    case action
    when "assign_preparer" then tax_return.assigned_to_id = value
    when "assign_reviewer" then tax_return.reviewed_by_id = value
    when "set_due_date" then tax_return.due_on = value
    when "set_priority" then tax_return.priority = value
    when "request_signature"
      return :already_signed if tax_return.signature_complete?

      tax_return.signature_status = "requested"
    when "move_stage"
      return :unchanged if tax_return.tax_workflow_stage_id == value
    end
    return :stage_missing if lock_stage!(tax_return) == :stage_missing
    return :unchanged unless tax_return.changed?

    tax_return.save!
    TaxReturnWorkflowEvent.record_return_changes!(tax_return, actor: actor)
    append_audit!(resource_type: "TaxReturn", resource_id: tax_return.id, tax_client_id: tax_return.tax_client_id,
      metadata: { changed_fields: (tax_return.saved_changes.keys - %w[id updated_at created_at]).sort, bulk: true,
        bulk_action: action, bulk_run_id: @run_id,
        stage_id: (tax_return.tax_workflow_stage_id if action == "move_stage") }.compact)
    :changed
  end

  # Called once for each return this run moved to a new stage, after that
  # return's change has committed, with the stage it left: queues it for the
  # next batch of client status emails.
  def after_stage_moved(tax_return, previous_stage_id)
    @moved << [ tax_return, previous_stage_id ]
  end

  # Records the client status emails for the returns moved since the last
  # batch, with TaxReturns::StageNotice.enqueue_for_many (one locked read per
  # chunk; a return no longer in the stage records nothing). It runs in its
  # own savepoint: a failure is reported and never stops the batch or undoes
  # a move.
  def send_stage_notices
    return if @moved.empty?

    moves = @moved
    @moved = []
    TaxReturn.transaction(requires_new: true) do
      TaxReturns::StageNotice.enqueue_for_many(moves, to: value, actor: actor)
    end
  rescue StandardError => error
    Rails.error.report(error, handled: true, severity: :error,
      context: { event: "tax_return_bulk_stage_notices_failed", bulk_run_id: @run_id, returns: moves&.size })
  end

  # The stage the return will be in, locked FOR SHARE so an admin can't
  # change its flags while the return is checked against them.
  def lock_stage!(tax_return)
    stage_id = action == "move_stage" ? value : tax_return.tax_workflow_stage_id
    return if stage_id.blank?

    locked = TaxWorkflowStage.for_organization(organization).lock("FOR SHARE").find_by(id: stage_id)
    # The stage a move targets was removed after the request was checked:
    # that return fails, it doesn't read as already there.
    return :stage_missing if locked.nil? && action == "move_stage"

    tax_return.stage = locked if locked
  end

  def failed(id, code, tax_return = nil)
    message = MESSAGES.fetch(code)
    if code == "invalid" && tax_return&.errors&.any?
      message = "#{tax_return.errors.full_messages.first(2).join('. ')}."
    end
    Result.new(id: id, outcome: "failed", code: code, message: message)
  end

  def signature_violation?(error)
    message = error.message.to_s
    message.include?("tax_return_signature_required") || message.include?("tax_returns_signature_before_filing")
  end

  # One entry for the whole request: what was asked and how it went, with
  # return IDs and refusal codes only.
  def record_summary(results)
    counts = self.class.tally(results)
    # A list of { code, count }, not a hash keyed by code: the audit log
    # redacts any key that names a signature, which would hide the counts.
    # Only refusals count: an unchanged return's code (already_signed) isn't a failure.
    codes = results.select { |result| result.outcome == "failed" }.filter_map(&:code).tally.map { |code, count| { code: code, count: count } }
    append_audit!(resource_type: "TaxReturn",
      metadata: { bulk: true, bulk_summary: true, bulk_action: action, selection: @selection, requested: results.size,
        **counts, failure_codes: codes.presence, bulk_run_id: @run_id }.compact)
  rescue TaxAuditable::AuditWriteFailed
    nil # Reported by append_audit!; each change already has its own entry.
  end

  def append_audit!(outcome: "success", **attributes)
    TaxAuditLog.append!(organization_id: organization.id, actor_type: "staff", actor_user_id: actor.id,
      event_category: "mutation", action: AUDIT_ACTION, outcome: outcome, **@audit_context, **attributes)
  rescue StandardError => error
    Rails.error.report(error, handled: true, severity: :error,
      context: { event: "tax_audit_write_failed", action: AUDIT_ACTION, request_id: @audit_context[:request_id] })
    raise TaxAuditable::AuditWriteFailed, "Tax audit write failed"
  end
end
