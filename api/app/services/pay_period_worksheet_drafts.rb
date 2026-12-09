# frozen_string_literal: true

# B-06 conflict-safe draft hours worksheet. Every method runs while the caller
# holds the pay run's lock chain (PayPeriodWorksheetDrafts.with_lock or a
# ModuleSwitch.with_open_locks block that includes payroll.firm_ops), so all
# draft writers, calculations, imports and lifecycle transitions serialize on
# the run row.
#
# payroll.firm_ops on: drafts autosave, stale tabs get conflicts, pending
# drafts block refresh/approve/commit/delete, and imports or item edits keep
# unrelated draft edits. Off: only the worksheet_revision bump and clearing a
# stale draft run, so an old draft can never replay after the switch turns on.
class PayPeriodWorksheetDrafts
  FIELDS = %w[hours salary_override bonus tips tips_paid_out loan_deduction named_loan_payments payroll_field_inputs].freeze
  OBJECT_FIELDS = %w[hours tips named_loan_payments payroll_field_inputs].freeze
  HOURS_FIELDS = %w[hours].freeze
  # A client payroll file can carry pay, tips and loans beside hours.
  INTAKE_IMPORT_FIELDS = %w[hours salary_override bonus tips tips_paid_out loan_deduction].freeze
  # Removing a row also ends the "added to this run" draft entry.
  ADDED_TO_RUN = "added_to_run"
  NUMERIC_STRING = /\A-?(?:\d{1,12}(?:\.\d{1,6})?|\.\d{1,6})\z/
  ALL_FIELDS = :all
  MAX_PAYLOAD_BYTES = 256.kilobytes
  MAX_EMPLOYEES = 2_000
  EDITABLE_STATUSES = %w[draft calculated].freeze

  class Error < StandardError
    attr_reader :code, :details

    def initialize(message, code:, details: {})
      @code = code
      @details = details
      super(message)
    end

    def status = :conflict

    def as_json(*) = { error: message, code: code, **details }
  end

  class Conflict < Error; end
  class Pending < Error; end
  class Overlap < Error; end

  class Invalid < Error
    def initialize(message) = super(message, code: "invalid_worksheet_draft")

    def status = :unprocessable_entity
  end

  Expectation = Data.define(:lock_version_given, :lock_version, :revision_given, :revision, :confirm_overlap)

  # PayPeriod#with_financial_lock plus the payroll.firm_ops activation (FOR
  # SHARE), in the canonical ModuleSwitch order: Organization -> Company ->
  # switch -> this run. Draft writers serialize with turning the switch off.
  # Yields a drafts service that knows the switch state read under the lock.
  def self.with_lock(pay_period, actor: nil, lock: true, requires_new: false)
    ModuleSwitch.with_open_locks(pay_period.company, [ ModuleSwitch::FIRM_OPS_KEY ], organization_lock: "FOR SHARE",
      company_lock: lock, requires_new: requires_new) do |locked|
      pay_period.lock!(lock)
      yield new(pay_period: pay_period, firm_ops_on: locked.fetch(:activations).key?(ModuleSwitch::FIRM_OPS_KEY), actor: actor)
    end
  rescue ModuleSwitch::OrganizationChanged => e
    raise PayPeriod::OrganizationChanged, e.message
  end

  # Accepts expected_draft_lock_version (Calculate and imports) or
  # expected_lock_version (draft and run endpoints); a blank value means
  # "no draft yet".
  def self.expectation(params)
    lock_key = params.key?(:expected_draft_lock_version) ? :expected_draft_lock_version : :expected_lock_version
    Expectation.new(
      lock_version_given: params.key?(lock_key),
      lock_version: parse_version(params[lock_key]),
      revision_given: params.key?(:expected_worksheet_revision) && params[:expected_worksheet_revision].present?,
      revision: parse_version(params[:expected_worksheet_revision]),
      confirm_overlap: ActiveModel::Type::Boolean.new.cast(params[:confirm_worksheet_draft_overlap]) == true
    )
  end

  # Fields an imported payroll file row writes; rows carrying payroll
  # components also write payroll fields.
  def self.intake_fields(payroll_components)
    Array(payroll_components).any? ? INTAKE_IMPORT_FIELDS + %w[payroll_field_inputs] : INTAKE_IMPORT_FIELDS
  end

  def self.parse_version(value)
    return nil if value.nil? || value == ""
    return value if value.is_a?(Integer) && value >= 0
    return value.to_i if value.is_a?(String) && value.match?(/\A\d{1,9}\z/)

    raise Invalid, "The worksheet version is not valid. Reload the pay run and try again."
  end

  # Read-only display payload; never use this to authorize a write.
  def self.json(pay_period, firm_ops_on:)
    return { worksheet_revision: pay_period.worksheet_revision, worksheet_draft_enabled: false, worksheet_draft: nil } unless firm_ops_on

    draft = PayPeriodWorksheetDraft.includes(:updated_by).find_by(pay_period_id: pay_period.id)
    {
      worksheet_revision: pay_period.worksheet_revision,
      worksheet_draft_enabled: true,
      worksheet_draft: draft && {
        payload: draft.payload,
        lock_version: draft.lock_version,
        pending: draft.pending_edits?,
        updated_by_name: draft.updated_by&.name,
        updated_at: draft.updated_at&.iso8601,
        base_calculation_fingerprint: draft.base_calculation_fingerprint
      }
    }
  end

  attr_reader :pay_period

  def initialize(pay_period:, firm_ops_on:, actor: nil)
    @pay_period = pay_period
    @firm_ops_on = firm_ops_on == true
    @actor = actor
  end

  def firm_ops_on? = @firm_ops_on

  def draft
    return @draft if defined?(@draft)

    @draft = PayPeriodWorksheetDraft.includes(:updated_by).find_by(pay_period_id: pay_period.id)
  end

  def pending?
    draft.present? && draft.pending_edits?
  end

  # PATCH worksheet_draft (autosave and Save draft).
  def save!(payload, expectation)
    require_editable!
    require_revision!(expectation)
    verify!(expectation)

    normalized = normalize_payload(payload)
    record = draft || PayPeriodWorksheetDraft.new(pay_period: pay_period, company_id: pay_period.company_id, lock_version: 0)
    record.assign_attributes(payload: normalized, updated_by: @actor, base_calculation_fingerprint: calculation_fingerprint)
    record.lock_version = record.new_record? ? 1 : record.lock_version + 1
    record.save!
    @draft = record
  end

  # DELETE worksheet_draft (explicit Discard draft).
  def discard!(expectation)
    require_editable!
    require_revision!(expectation)
    verify!(expectation)
    clear_draft!
    pay_period.bump_worksheet_revision!
  end

  # Calculate (run_payroll). Stale tabs conflict; a caller that cannot see the
  # draft (no expected_draft_lock_version) is refused while edits are pending.
  # When a draft lock version is supplied, expected_worksheet_revision is also
  # required so a recreated draft (restarting at lock_version 1) cannot match a
  # stale Calculate request.
  def before_calculate!(expectation)
    return unless firm_ops_on?

    if pending? && !expectation.lock_version_given
      raise pending_error("Calculate from the hours worksheet so its saved draft edits are included, or discard the draft first.")
    end
    if expectation.lock_version_given
      require_revision!(expectation)
      verify!(expectation, lock: true, revision: true)
    else
      verify!(expectation, lock: false, revision: expectation.revision_given)
    end
  end

  # Clears the draft rows that calculated. Failed rows — and any employees
  # outside an explicit calculation roster — keep their edits so staff never
  # lose uncalculated work.
  def after_calculate!(failed_employee_ids:, processed_employee_ids: nil)
    if firm_ops_on? && draft
      failed = Array(failed_employee_ids).map(&:to_s).to_set
      if processed_employee_ids.nil?
        if failed.any?
          employees = draft.employees.select { |employee_id, _fields| failed.include?(employee_id.to_s) }
          additional = draft.additional_employee_ids.select { |employee_id| failed.include?(employee_id.to_s) }
          write_payload!(employees, additional)
        else
          clear_draft!
        end
      else
        cleared = Array(processed_employee_ids).map(&:to_s).to_set - failed
        employees = draft.employees.reject { |employee_id, _fields| cleared.include?(employee_id.to_s) }
        additional = draft.additional_employee_ids.reject { |employee_id| cleared.include?(employee_id.to_s) }
        write_payload!(employees, additional)
      end
    else
      clear_draft!
    end
    pay_period.bump_worksheet_revision!
  end

  # refresh_setup, approve! and commit!. Off, or on with nothing pending, the
  # transition clears any leftover draft row and bumps the revision.
  def guard_pending!(action)
    ensure_no_pending!(action)
    clear_draft!
    pay_period.bump_worksheet_revision!
  end

  # The refusal half of guard_pending!, for callers that check before other
  # validations that may still decline without changing anything.
  def ensure_no_pending!(action)
    return unless firm_ops_on? && pending?

    raise pending_error("#{action} is paused while the hours worksheet has saved draft edits. Calculate or discard the draft first.")
  end

  # Uncommitted run deletion (regular and correction runs). The cascade
  # removes the draft with the run.
  def before_delete!(expectation)
    return unless firm_ops_on?

    if pending?
      unless expectation.lock_version_given && expectation.revision_given
        raise pending_error("This run has saved worksheet draft edits. Calculate or discard the draft, or confirm deleting the run with its draft.")
      end
      verify!(expectation)
    elsif expectation.revision_given
      verify!(expectation, lock: expectation.lock_version_given)
    end
  end

  # Hours imports, single-item edits and unapprove. touched maps employee ids
  # to the draft fields the change writes (or ALL_FIELDS). Unrelated draft
  # edits stay; overlapping ones need a revision-checked confirmation.
  def preserve_through_change!(touched:, expectation: nil)
    unless firm_ops_on?
      clear_draft!
      return pay_period.bump_worksheet_revision!
    end

    overlapping = check_change!(touched: touched, expectation: expectation)
    if overlapping.any?
      employees = draft.employees.each_with_object({}) do |(employee_id, fields), kept|
        cleared = overlapping.find { |entry| entry[:employee_id].to_s == employee_id.to_s }&.fetch(:fields) || []
        remaining = fields.except(*cleared)
        kept[employee_id] = remaining if remaining.any?
      end
      removed = overlapping.select { |entry| entry[:fields].include?(ADDED_TO_RUN) }.map { |entry| entry[:employee_id] }
      write_payload!(employees, draft.additional_employee_ids.map(&:to_i) - removed)
    end
    pay_period.bump_worksheet_revision!
  end

  # The refusal half of preserve_through_change!: raises a conflict or overlap
  # prompt without writing, so a caller can check before applying an import.
  # Returns the overlapping fields a confirmed change will clear.
  def check_change!(touched:, expectation: nil)
    return [] unless firm_ops_on?

    if expectation&.lock_version_given || expectation&.revision_given
      verify!(expectation, lock: expectation.lock_version_given, revision: expectation.revision_given)
    end
    overlapping = overlap(touched)
    return overlapping if overlapping.empty?

    confirmed = expectation&.confirm_overlap && expectation.lock_version_given && expectation.revision_given
    raise overlap_error(overlapping) unless confirmed

    verify!(expectation)
    overlapping
  end

  # For automated writers with nobody to prompt (a verified late-hours batch):
  # confirms against the state read under the current lock.
  def confirmed_expectation
    Expectation.new(lock_version_given: true, lock_version: draft&.lock_version,
      revision_given: true, revision: pay_period.worksheet_revision, confirm_overlap: true)
  end

  # void and other changes that end the worksheet regardless of the switch.
  def authoritative_change!
    clear_draft!
    pay_period.bump_worksheet_revision!
  end

  private

  def require_editable!
    return if pay_period.can_edit? && EDITABLE_STATUSES.include?(pay_period.status)

    raise Conflict.new("This pay run can no longer be edited. Reload it to see its current state.",
      code: "worksheet_draft_conflict", details: state_details.merge(reason: "not_editable", server_payload: draft&.payload))
  end

  def require_revision!(expectation)
    return if expectation.revision_given && expectation.lock_version_given

    raise Invalid, "Reload the pay run so the worksheet version is known, then try again."
  end

  def verify!(expectation, lock: true, revision: true)
    lock_ok = !lock || expectation.lock_version == draft&.lock_version
    revision_ok = !revision || expectation.revision == pay_period.worksheet_revision
    return if lock_ok && revision_ok

    raise Conflict.new(conflict_message, code: "worksheet_draft_conflict",
      details: state_details.merge(server_payload: draft&.payload))
  end

  def conflict_message
    if draft&.updated_by
      "#{draft.updated_by.name} changed this worksheet. Reload their saved values before editing."
    else
      "This worksheet changed after you opened it. Reload the saved values before editing."
    end
  end

  def pending_error(message)
    Pending.new(message, code: "worksheet_draft_pending", details: state_details)
  end

  def overlap_error(overlapping)
    names = Employee.where(company_id: pay_period.company_id, id: overlapping.map { |entry| entry[:employee_id] })
      .to_h { |employee| [ employee.id, employee.full_name ] }
    rows = overlapping.map { |entry| entry.merge(employee_name: names[entry[:employee_id]]) }
    Overlap.new("This change replaces saved worksheet draft edits for #{rows.filter_map { |row| row[:employee_name] }.to_sentence.presence || 'some employees'}. Confirm to clear only those edits.",
      code: "worksheet_draft_overlap", details: state_details.merge(overlapping: rows))
  end

  def state_details
    {
      current_lock_version: draft&.lock_version,
      current_worksheet_revision: pay_period.worksheet_revision,
      updated_by_name: draft&.updated_by&.name,
      updated_at: draft&.updated_at&.iso8601
    }
  end

  def overlap(touched)
    return [] unless pending?

    added = draft.additional_employee_ids.map(&:to_i).to_set
    touched.to_h.filter_map do |employee_id, fields|
      saved = draft.employees[employee_id.to_s].to_h
      matching = fields == ALL_FIELDS ? saved.keys : saved.keys & Array(fields).map(&:to_s)
      matching += [ ADDED_TO_RUN ] if fields == ALL_FIELDS && added.include?(employee_id.to_i)
      { employee_id: employee_id.to_i, fields: matching.sort } if matching.any?
    end.sort_by { |entry| entry[:employee_id] }
  end

  def write_payload!(employees, additional_employee_ids)
    return clear_draft! if employees.empty? && additional_employee_ids.empty?

    draft.update!(payload: { "employees" => employees, "additional_employee_ids" => additional_employee_ids },
      lock_version: draft.lock_version + 1, updated_by: @actor || draft.updated_by)
  end

  def clear_draft!
    PayPeriodWorksheetDraft.where(pay_period_id: pay_period.id).delete_all
    @draft = nil
  end

  def calculation_fingerprint
    Digest::SHA256.hexdigest([ pay_period.id, pay_period.status, pay_period.calculated_at&.utc&.iso8601(6), pay_period.worksheet_revision ].to_json)
  end

  def normalize_payload(raw)
    raw = raw.to_unsafe_h if raw.respond_to?(:to_unsafe_h)
    raise Invalid, "The worksheet draft must be an object." unless raw.is_a?(Hash)

    raw = raw.deep_stringify_keys
    unknown = raw.keys - %w[employees additional_employee_ids]
    raise Invalid, "The worksheet draft has unknown sections: #{unknown.sort.join(', ')}." if unknown.any?

    employees = raw.fetch("employees", {})
    raise Invalid, "The worksheet draft employees must be an object." unless employees.is_a?(Hash)
    raise Invalid, "The worksheet draft has too many employees." if employees.size > MAX_EMPLOYEES

    additional = raw.fetch("additional_employee_ids", [])
    raise Invalid, "The worksheet draft added employees must be a list." unless additional.is_a?(Array)
    raise Invalid, "The worksheet draft has too many employees." if additional.size > MAX_EMPLOYEES

    additional = additional.map { |id| employee_id!(id) }.uniq.sort
    normalized = employees.each_with_object({}) do |(employee_id, fields), result|
      key = employee_id!(employee_id).to_s
      raise Invalid, "Each worksheet draft employee must be an object." unless fields.is_a?(Hash)

      unknown_fields = fields.keys - FIELDS
      raise Invalid, "The worksheet draft has unknown fields: #{unknown_fields.sort.join(', ')}." if unknown_fields.any?

      fields.each { |field, value| validate_field!(field, value) }
      result[key] = without_source_lines(fields.slice(*FIELDS)) if fields.any?
    end

    ids = (normalized.keys.map(&:to_i) + additional).uniq
    raise Invalid, "The worksheet draft has too many employees." if ids.size > MAX_EMPLOYEES

    known = Employee.where(company_id: pay_period.company_id, id: ids).pluck(:id)
    raise Invalid, "The worksheet draft names employees outside this company." unless (ids - known).empty?

    payload = { "employees" => normalized, "additional_employee_ids" => additional }
    raise Invalid, "The worksheet draft is too large to save." if payload.to_json.bytesize > MAX_PAYLOAD_BYTES

    payload
  end

  # Source lines on job hours are read-only evidence the saved run already
  # holds; the worksheet restores them from the run, so drafts never store them.
  def without_source_lines(fields)
    rates = fields.dig("hours", "wage_rates")
    return fields unless rates.is_a?(Array)

    fields.merge("hours" => fields["hours"].merge("wage_rates" => rates.map { |rate| rate.is_a?(Hash) ? rate.except("source_lines") : rate }))
  end

  def employee_id!(value)
    id = value.is_a?(Integer) ? value : (value.to_s.match?(/\A[1-9]\d{0,18}\z/) ? value.to_i : nil)
    raise Invalid, "The worksheet draft has an invalid employee." unless id&.positive?

    id
  end

  def validate_field!(field, value)
    valid = case field
    when "named_loan_payments" then valid_named_loan_payments?(value)
    when "payroll_field_inputs" then valid_payroll_field_inputs?(value)
    when "tips" then valid_tips_entry?(value)
    when "hours" then valid_hours_entry?(value)
    else numeric_or_nil?(value)
    end
    raise Invalid, "The worksheet draft value for #{field.humanize(capitalize: false)} is not valid." unless valid
  end

  def numeric_or_nil?(value)
    value.nil? || value.is_a?(Numeric) || (value.is_a?(String) && value.match?(NUMERIC_STRING))
  end

  def valid_named_loan_payments?(value)
    return false unless value.is_a?(Hash) && json_scalars?(value)

    value.all? do |loan_id, entry|
      loan_id.match?(/\A[1-9]\d{0,18}\z/) && entry.is_a?(Hash) &&
        %w[default override].include?(entry["mode"]) &&
        numeric_or_nil?(entry["amount"]) &&
        (entry.keys - %w[mode amount]).empty?
    end
  end

  def valid_payroll_field_inputs?(value)
    return false unless value.is_a?(Hash) && json_scalars?(value)

    value.all? do |field_id, entry|
      field_id.match?(/\A[1-9]\d{0,18}\z/) && entry.is_a?(Hash) &&
        %w[default override].include?(entry["mode"]) &&
        numeric_or_nil?(entry["amount"]) &&
        [ true, false, nil ].include?(entry["replace_request"]) &&
        (entry.keys - %w[mode amount replace_request]).empty?
    end
  end

  def valid_tips_entry?(value)
    return false unless value.is_a?(Hash) && json_scalars?(value)

    numeric_or_nil?(value["amount"]) &&
      (value["pool"].nil? || value["pool"].is_a?(String)) &&
      (value.keys - %w[amount pool]).empty?
  end

  def valid_hours_entry?(value)
    return false unless value.is_a?(Hash) && json_scalars?(value)

    rates = value["wage_rates"]
    numeric_or_nil?(value["regular"]) && numeric_or_nil?(value["overtime"]) &&
      (rates.nil? || (rates.is_a?(Array) && rates.all? { |rate| rate.is_a?(Hash) }))
  end

  # Deep enough for per-job hour rows that carry their source lines.
  def json_scalars?(value, depth = 0)
    return false if depth > 6

    case value
    when Hash then value.all? { |key, nested| key.is_a?(String) && key.length <= 100 && json_scalars?(nested, depth + 1) }
    when Array then value.size <= 200 && value.all? { |nested| json_scalars?(nested, depth + 1) }
    when String then value.length <= 500
    when Numeric, true, false, nil then true
    else false
    end
  end
end
