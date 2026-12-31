# frozen_string_literal: true

class EmployeeChangeRequest < ApplicationRecord
  include PortalInboxUpdates

  class Cancelled < StandardError; end
  # A leaving or return asked for a date that hasn't come yet. The status
  # service refuses future dates, so the request waits in staff's Inbox.
  class NotYet < StandardError
    attr_reader :finish_on

    def initialize(finish_on)
      @finish_on = finish_on
      super("You can finish this on #{finish_on.strftime('%b %-d')}.")
    end
  end
  # The worker's record changed after the client asked, so the request can
  # no longer be done as asked: staff refuse it with a note.
  class NoLongerApplies < StandardError; end
  # Someone else already recorded the leaving or the return, or the person
  # hasn't started (a W-9 intake or a new hire still waiting or turned down).
  class LifecycleChanged < NoLongerApplies; end
  # Staff approved a raise, leaving or return without having seen one of the
  # warnings that applies now (a payroll changed, or they typed another
  # Raise starts date). Carries the warnings as they are now.
  class WarningsChanged < StandardError
    attr_reader :warnings

    def initialize(warnings)
      @warnings = warnings
      super("Something changed since you opened this request. Read what to check below, then approve again.")
    end
  end

  class RaisePlanChanged < WarningsChanged
    attr_reader :plan

    def initialize(warnings, plan)
      @plan = plan
      super(warnings)
    end

    def message = "The job rates changed since you opened this request. Check the list and approve again."
  end

  KINDS = %w[create update w4 termination rehire].freeze
  # How a raise's person was paid when the client asked (original_values["pay_basis"]).
  PAY_BASIS_KEYS = %w[employment_type salary_type contractor_pay_type].freeze
  # Piece 2b: a client in approval-first mode says someone left (termination)
  # or asks to bring someone back (rehire). Both carry requested_effective_on.
  LIFECYCLE_KINDS = %w[termination rehire].freeze

  PENDING_PROFILE_REQUEST_MESSAGE = "A change is already being reviewed"
  ADDRESS_FIELDS = EmployeeContactValidator::ADDRESS_FIELDS.map(&:to_s).freeze
  IDENTIFIER_KEYS = %i[ssn ssn_encrypted contractor_ein].freeze
  TIN_IDENTITY_FIELDS = %w[employment_type contractor_type ssn_encrypted contractor_ein].freeze
  PERMITTED_EMPLOYEE_UPDATE_KEYS = %i[
    first_name
    middle_name
    name_suffix
    last_name
    email
    ssn_encrypted
    date_of_birth
    hire_date
    termination_date
    department_id
    employment_type
    salary_type
    pay_rate
    pay_frequency
    filing_status
    allowances
    additional_withholding
    w4_dependent_credit
    w4_step2_multiple_jobs
    w4_step4a_other_income
    w4_step4b_deductions
    w4_form_version
    w4_signed_on
    w4_source_reference
    w4_effective_on
    w4_election_received
    retirement_rate
    roth_retirement_rate
    employer_retirement_match_rate
    employer_roth_match_rate
    business_name
    contractor_ein
    contractor_type
    contractor_pay_type
    w9_on_file
    address_line1
    address_line2
    city
    state
    zip
    phone
    payment_delivery_method
    default_custom_earnings
    default_payroll_adjustments
    status
    portal_pending_approval
  ].freeze

  encrypts :sensitive_payload_encrypted

  belongs_to :company
  belongs_to :employee
  belongs_to :requested_by, class_name: "User", optional: true
  belongs_to :requested_by_link, class_name: "EmployeeAccountLink", optional: true
  belongs_to :reviewed_by, class_name: "User", optional: true
  belongs_to :employee_w4_signature, optional: true
  belongs_to :supersedes_w4_request, class_name: "EmployeeChangeRequest", optional: true
  has_many :signed_form_uploads, class_name: "EmployeeSignedFormUpload", dependent: :restrict_with_error

  # superseded: a direct staff or Client manager address edit replaced a
  # pending employee address request (supersede_pending_address!).
  enum :status, { pending: 0, approved: 1, rejected: 2, cancelled: 3, superseded: 4 }

  validates :proposed_changes, presence: true
  validate :proposed_address_excludes_taxpayer_ids, if: :will_save_change_to_proposed_changes?
  validates :requested_by, presence: true, on: :create
  validates :request_kind, inclusion: { in: KINDS }
  validates :requested_effective_on, presence: true, if: :lifecycle_request?
  validates :requested_effective_on, absence: true, unless: -> { lifecycle_request? || request_kind == "update" }
  validate :validate_lifecycle_payload, on: :create, if: :lifecycle_request?
  validates :own_record_signal, inclusion: { in: EmployeeProfileIdentity::OWN_RECORD_SIGNALS }, allow_nil: true

  before_validation :assign_own_record_signal, on: :create
  validate :validate_profile_address_origin, on: :create, if: -> { profile_address_origin? && !w4? }
  validate :validate_w4_evidence, on: :create, if: :w4?
  validate :preserve_w4_submission, on: :update, if: -> { w4? || request_kind_in_database == "w4" }

  scope :recent_first, -> { order(created_at: :desc, id: :desc) }
  scope :for_company, ->(company_id) { where(company_id: company_id) }

  scope :w4, -> { where(request_kind: "w4") }
  scope :without_w4, -> { where.not(request_kind: "w4") }

  scope :profile_addresses, -> {
    where("own_record OR requested_by_link_id IS NOT NULL").where(request_kind: "update", sensitive_payload_encrypted: nil)
      .where("jsonb_typeof(proposed_changes) = 'object' AND proposed_changes <> '{}'::jsonb")
      .where("proposed_changes - ARRAY[?]::text[] = '{}'::jsonb", ADDRESS_FIELDS)
      .where(%q{NOT jsonb_path_exists(proposed_changes, '$.* ? (@.type() != "string" && @.type() != "null")')})
  }

  # A direct contact edit that changes the mailing address replaces the
  # employee's own pending address request, which could otherwise never be
  # approved (its original values no longer match). Callers hold the company
  # and then the employee lock, as every contact writer does
  # (employee_links.rb); the request lock comes last. Review paths take the
  # company lock first too, so the two orders never wait on each other.
  def self.supersede_pending_address!(employee:, actor:, changed_fields:)
    return if (changed_fields.map(&:to_s) & ADDRESS_FIELDS).empty?

    request = for_company(employee.company_id).without_w4.lock.find_by(employee_id: employee.id, status: :pending)
    return unless request&.profile_address?

    request.update!(status: :superseded, reviewed_by: actor, reviewed_at: Time.current)
    AuditLog.record!(
      user: actor, company_id: employee.company_id, action: "employee_change_requests#superseded",
      record_type: "employee_change_requests", record_id: request.id, subject_name: employee.full_name,
      metadata: { employee_id: employee.id, replaced_fields: changed_fields.map(&:to_s) & ADDRESS_FIELDS,
                  requested_by_link_id: request.requested_by_link_id }
    )
    request
  end

  def w4? = request_kind == "w4"
  def termination? = request_kind == "termination"
  def rehire? = request_kind == "rehire"
  def lifecycle_request? = LIFECYCLE_KINDS.include?(request_kind)

  # A client's "Ask for a raise": an update carrying a new pay and its start date.
  def raise_request?
    request_kind == "update" && requested_effective_on.present? && compensation_requested?
  end

  # The day staff can finish a leaving or return asked for a later date
  # (the status service refuses future dates); nil when it can be done now.
  def finish_on
    return unless lifecycle_request? && pending? && requested_effective_on
    return if requested_effective_on <= PayrollBusinessClock.today

    requested_effective_on
  end

  def w4_timing
    W4ReviewTiming.new(employee: employee, values: proposed_changes, request: self)
  end

  def profile_address_origin?
    own_record? || requested_by_link_id.present?
  end

  def profile_address?
    profile_address_origin? && request_kind == "update" && sensitive_payload_encrypted_before_type_cast.nil? &&
      proposed_changes.is_a?(Hash) && proposed_changes.present? &&
      (proposed_changes.keys.map(&:to_s) - ADDRESS_FIELDS).empty? &&
      proposed_changes.values.all? { |value| value.nil? || value.is_a?(String) }
  end

  # A client reviewer always gets the stronger check (email, name and the
  # identity history), whatever the lifecycle mode: a manager who is also on
  # the payroll must not decide their own W-4.
  def same_person_reviewer?(actor)
    # A W-4 signed on an emailed link names the manager who sent the link as
    # its requester, but the employee filled it in and signed it, so sending
    # the link alone doesn't stop that manager reviewing it. Their own W-4
    # still can't be theirs to review (the identity checks below).
    sent_link_only = w4? && employee_w4_signature&.emailed_link?
    return true if (!sent_link_only && requested_by_id == actor.id) || requested_by_link&.user_id == actor.id

    # Every W-4 gets the stronger check too: a staff reviewer whose own
    # record has no app link (a personal email, no login) must still not
    # decide their own W-4, now that sending a link doesn't block them.
    # A client's raise, leaving or return gets the same check as a W-4: a
    # staff reviewer whose name alone matches the person can't decide it.
    if w4? || lifecycle_request? || raise_request? || actor.client? ||
        (company.present? && CompanyFeatures.for(company).client_managed_employee_lifecycle?)
      EmployeeProfileIdentity.own_record_for_client_managed?(employee, actor)
    else
      EmployeeProfileIdentity.own_record?(employee, actor)
    end
  end

  def sensitive_payload
    return {} if sensitive_payload_encrypted.blank?

    JSON.parse(sensitive_payload_encrypted).deep_symbolize_keys
  rescue JSON::ParserError
    errors.add(:sensitive_payload_encrypted, "is invalid")
    raise ActiveRecord::RecordInvalid, self
  end

  def sensitive_payload=(payload)
    self.sensitive_payload_encrypted = payload.present? ? JSON.generate(payload) : nil
  end

  def compensation_requested?
    (proposed_changes.keys.map(&:to_s) & (EmployeeCompensationChangeService::COMPENSATION_ATTRIBUTES + %w[wage_rates])).any?
  end

  def proposed_compensation_effective_on
    return unless compensation_requested?
    return requested_effective_on if requested_effective_on.present?

    default = EmployeeCompensationChangeService.default_effective_on(employee)
    request_kind == "create" ? default : [ PayrollBusinessClock.today, default ].max
  end

  # The date a raise was put on payroll from (set by apply!), which may differ
  # from the one the client asked for when staff chose another.
  attr_reader :applied_compensation_effective_on

  # For an approved raise, the date staff put it on payroll from, recorded
  # with their approval (Admin::EmployeeChangeRequestsController#approve).
  def applied_effective_on
    return unless raise_request? && approved?

    AuditLog.where(company_id: company_id, action: "employee_change_requests#approve",
      record_type: "employee_change_requests", record_id: id)
      .order(:id).pick(Arel.sql("metadata ->> 'effective_on'"))
  end

  # What was there when the request was made, without how a raise's person
  # was paid then (pay_basis), which is kept only to check it at approval.
  def visible_original_values
    original_values.is_a?(Hash) ? original_values.except("pay_basis") : original_values
  end

  # seen_warnings: for a raise, leaving or return, the keys of the warnings
  # staff saw before approving. Checked under the locks against the warnings for
  # the date being applied; nil (console, jobs) skips the check.
  # raise_plan_revision and raise_job_ids describe the job rates staff reviewed
  # and chose. Console approvals can use the plan's default selection.
  def apply!(actor:, review_notes: nil, effective_on: nil, target_pay_date: nil, confirmed_election_id: nil, seen_warnings: nil,
             raise_plan_revision: nil, raise_job_ids: nil)
    if w4?
      return with_w4_review_lock(actor, approve: true) do |reviewer|
        W4ReviewDecision.new(self).apply!(actor: reviewer, effective_on: effective_on, target_pay_date: target_pay_date,
          confirmed_election_id: confirmed_election_id)
      end
    end

    return apply_lifecycle!(actor: actor, review_notes: review_notes, seen_warnings: seen_warnings) if lifecycle_request?

    ActiveRecord::Base.transaction do
      Company.lock.find(company_id)
      lock!
      ensure_pending!
      prelock_payment_method_periods! if !profile_address? && proposed_changes.is_a?(Hash) && proposed_changes.key?("payment_delivery_method")
      employee.lock!
      actor = authorized_review_actor!(actor)
      if raise_request?
        approval = EmployeeChangeRequestApprovalCheck.new(self, effective_on: effective_on)
        plan = approval.raise_plan
        verify_raise_plan_seen!(plan, approval, seen_warnings, raise_plan_revision, raise_job_ids)
        verify_raise_still_applies!
        verify_main_rate_unchanged!(effective_on.presence || proposed_compensation_effective_on)
        verify_warnings_seen!(seen_warnings, approval: approval)
      end
      verify_original_values!
      if profile_address?
        apply_profile_address!(reviewer: actor)
      else
        apply_proposed_changes!(actor: actor, effective_on: effective_on.presence || proposed_compensation_effective_on,
          raise_plan: plan, raise_job_ids: raise_job_ids)
      end
      if request_kind == "create"
        record_new_hire_contact_changes!(reviewer: actor)
        EmployeeDocumentReadiness.seed_new_hire!(employee: employee, actor: actor)
      end
      update!(
        status: :approved,
        reviewed_by: actor,
        review_notes: review_notes,
        reviewed_at: Time.current
      )
      notify_decision!(actor)
    end
  end

  def reject!(actor:, review_notes:, invalid_reason: nil)
    if w4?
      return with_w4_review_lock(actor) do |reviewer|
        W4ReviewDecision.new(self).reject!(actor: reviewer, reason: invalid_reason, note: review_notes)
      end
    end

    self.class.transaction do
      # Company first, as in apply! and W9IntakeContractors::RequestW9First: the
      # audit record's foreign key needs the company row after this row is locked.
      Company.lock.find(company_id)
      lock!
      ensure_pending!
      actor = authorized_review_actor!(actor)
      update!(
        status: :rejected,
        reviewed_by: actor,
        review_notes: review_notes,
        reviewed_at: Time.current
      )
      notify_decision!(actor)
    end
  end

  def reviewable_by?(actor)
    return false if w4? && Current.view_as_grant
    return false unless actor&.payroll_access_allowed? && actor.can_access_company?(company_id)
    return false unless staff_change_reviewer?(actor) || client_address_reviewer?(actor) || client_w4_reviewer?(actor)
    return false if (profile_address_origin? || w4? || lifecycle_request? || raise_request?) && same_person_reviewer?(actor)

    !w4? || employee_w4_signature&.assisted_by_user_id != actor.id
  end

  # Applying a W-4 also needs evidence a client manager can rely on (onboarding
  # spec v5 §6.3, §12). Staff apply any W-4 they can review. A client manager
  # can apply only a W-4 signature that carries signer evidence (slice 4a);
  # until then every W-4 stays with staff (test 19). Marking one invalid stays
  # open to any reviewer.
  def w4_approvable_by?(actor)
    reviewable_by?(actor) && (staff_change_reviewer?(actor) || employee_w4_signature&.signer_evidence_recorded? == true)
  end

  def staff_change_reviewer?(actor)
    StaffRolePolicy.allowed?(actor, :manage_client_configuration, company: company)
  end

  def client_w4_reviewer?(actor)
    w4? && ClientManagerPolicy.allowed?(actor, :review_w4, company: company)
  end

  private

  # Leaving and returning go through EmployeeStatusTransitionService, never
  # the plain employee update. Locks are taken Company, PayPeriod, Employee,
  # as the status service and payroll calculation take them: the runs a
  # leaving would touch are locked before the employee row, so an approval
  # racing a calculation waits instead of deadlocking.
  def apply_lifecycle!(actor:, review_notes:, seen_warnings: nil)
    ActiveRecord::Base.transaction do
      Company.lock.find(company_id)
      lock!
      ensure_pending!
      raise NotYet, requested_effective_on if finish_on
      if termination?
        EmployeeStatusTransitionService.open_run_groups(employee, effective_date: requested_effective_on)
          .fetch(:remove).order(:id).lock.load
      end
      employee.lock!
      actor = authorized_review_actor!(actor)
      verify_lifecycle_unchanged!
      verify_warnings_seen!(seen_warnings)
      notes = lifecycle_event_note
      if termination?
        EmployeeStatusTransitionService.terminate!(employee: employee, actor: actor, attributes: {
          effective_date: requested_effective_on, last_worked_on: requested_effective_on,
          reason_category: proposed_changes["reason_category"].presence, internal_notes: notes, source: "operator"
        })
      else
        EmployeeStatusTransitionService.reactivate!(employee: employee, actor: actor, attributes: {
          effective_date: requested_effective_on, internal_notes: notes, source: "operator"
        })
      end
      update!(status: :approved, reviewed_by: actor, review_notes: review_notes, reviewed_at: Time.current)
      notify_decision!(actor)
    end
  end

  def lifecycle_event_note
    note = "Asked by #{requested_by&.name.presence || 'the client'} in employee change request ##{id}."
    request_notes.present? ? "#{note} Their note: #{request_notes}".truncate(2_000) : note
  end

  # A return may start from terminated or inactive, as staff Reactivate
  # allows. Someone who hasn't started (a W-9 intake, a new hire waiting or
  # turned down) can neither leave nor come back.
  def verify_lifecycle_unchanged!
    if (reason = not_started_reason)
      raise LifecycleChanged, "#{employee.full_name} #{reason}, so this request can't be done. Refuse it with a note."
    end
    expected = termination? ? %w[active inactive] : EmployeeStatusTransitionService::REACTIVATABLE_STATUSES
    return if expected.include?(employee.status)

    now = employee.status == "terminated" ? "already marked as left" : "already active"
    raise LifecycleChanged, "#{employee.full_name} is #{now}, so this request no longer applies. Refuse it with a note."
  end

  def not_started_reason
    if employee.w9_intake_pending?
      "is a contractor still waiting on a W-9 and hasn't started"
    elsif employee.portal_pending_approval?
      "hasn't started: their new-hire details are still waiting for approval or were turned down"
    end
  end

  # A raise is checked against what the person's pay was when the client
  # asked (original_values["pay_basis"], never shown as a changed field):
  # they must still be working, not paid a variable amount each payday, and
  # paid the same way (hourly, salary, contractor), or the new amount means
  # something else now.
  def verify_raise_still_applies!
    name = employee.full_name
    unless employee.status == "active" && !employee.portal_pending_approval?
      now = if employee.status == "terminated" then "is marked as left"
      elsif employee.portal_pending_approval? then "hasn't started yet"
      else "is marked inactive"
      end
      raise NoLongerApplies, "#{name} #{now} since the client asked, so there's no pay to raise. Refuse this request with a note."
    end
    today = PayrollBusinessClock.today
    compensation = employee.payroll_compensation_on(today)
    if compensation.variable_salary?
      raise NoLongerApplies, "#{name}'s pay is now set each payday, so this raise no longer fits. " \
        "Refuse this request with a note; the client puts the amount on the payday form."
    end
    asked = original_values.is_a?(Hash) ? original_values["pay_basis"] : nil
    return unless asked.is_a?(Hash)

    now = EmployeeCompensationChangeService.snapshot(employee, today).slice(*PAY_BASIS_KEYS)
    return if PAY_BASIS_KEYS.all? { |key| asked[key].presence == now[key].presence }

    raise NoLongerApplies, "#{name}'s pay changed from #{pay_basis_words(asked)} to #{pay_basis_words(now)} " \
      "after the client asked for this raise, so the amount they asked for may not fit. " \
      "Refuse this request with a note and ask them to send a new one."
  end

  def pay_basis_words(basis)
    case basis["employment_type"]
    when "hourly" then "hourly"
    when "salary"
      { "annual" => "a yearly salary", "per_period" => "a salary per pay period",
        "variable" => "an amount set each payday" }.fetch(basis["salary_type"].to_s, "a salary")
    when "contractor"
      basis["contractor_pay_type"] == "hourly" ? "contractor, paid by the hour" : "contractor, paid a flat fee"
    else basis["employment_type"].to_s.tr("_", " ").presence || "unknown"
    end
  end

  # An hourly raise must change the rate payroll really pays. Payroll pays
  # the main wage rate on the day (Employee#default_payroll_rate_on), or the
  # pay rate when there are no wage rates. So the main rate must still be the
  # one captured when the client asked (original_values["wage_rates"]; none
  # captured means they had no wage rates) today, on the start date and on
  # every later date a wage rate is already due to change, or approving could
  # save the new pay where payroll doesn't read it, now or later on.
  def verify_main_rate_unchanged!(start)
    today = PayrollBusinessClock.today
    return unless employee.payroll_compensation_on(today).hourly_pay_basis?

    start = begin
      start.respond_to?(:to_date) && !start.is_a?(String) ? start.to_date : Date.iso8601(start.to_s)
    rescue Date::Error, ArgumentError
      nil
    end
    asked = raise_main_rate_id
    main_today = employee.primary_wage_rate_on(today)&.id
    same_amount = asked.nil? || employee.primary_wage_rate_on(today)&.rate.to_d == raise_main_rate_amount
    name = employee.full_name
    if same_amount && main_today == asked
      other = other_main_rate_on(start || today, asked)
      return unless other

      if other > today
        raise NoLongerApplies, "#{name}'s main pay rate is already set to change on #{other.strftime('%b %-d, %Y')}, " \
          "so payroll would stop paying this raise that day. Review or cancel that change on their pay history first, " \
          "then approve this request, or refuse it with a note."
      end
      raise NoLongerApplies, "On #{other.strftime('%b %-d, %Y')}, #{name}'s main pay rate was a different one from the rate " \
        "the client asked to raise, so payroll wouldn't pay the raise from that day. " \
        "Choose a later date in Raise starts, or refuse this request with a note."
    end
    raise NoLongerApplies, "#{name}'s main pay rate was added or changed after the client asked for this raise, " \
      "so approving it might not change what payroll pays them. " \
      "Refuse this request with a note and ask the client to send a new one."
  end

  # The first date from start on when payroll's main rate isn't the one the
  # raise changes, or nil. The main rate can only change on a day a wage
  # rate's version starts, or the day after one ends. When it already changed
  # between today and a later start, that earlier day is the one to name.
  def other_main_rate_on(start, asked)
    changes = employee.employee_wage_rate_versions.pluck(:effective_on, :ends_on)
      .flat_map { |from, to| [ from, to && to + 1 ] }.compact.uniq.sort
    different = ->(date) { employee.primary_wage_rate_on(date)&.id != asked }
    today = PayrollBusinessClock.today
    # A main rate that didn't exist yet on an earlier start date is refused by
    # the compensation service, which says so ("didn't exist yet on …").
    if different.call(start) && (start > today || employee.primary_wage_rate_on(start))
      return changes.select { |date| date > today && date <= start }.reverse.take_while(&different).last || start
    end
    changes.find { |date| date > start && different.call(date) }
  end

  # The wage-rate row a raise changes: the main rate captured when the client
  # asked, or nil when they had no wage rates then.
  def raise_main_rate_id
    raise_main_rate&.fetch("id", nil)&.to_i
  end

  def raise_main_rate_amount
    raise_main_rate&.fetch("rate", nil)&.to_d
  end

  def raise_main_rate
    rates = Array(original_values.is_a?(Hash) ? original_values["wage_rates"] : nil).select { |rate| rate.is_a?(Hash) }
    rates.find { |rate| rate["is_primary"] } || rates.first
  end

  def verify_raise_plan_seen!(plan, approval, seen_warnings, revision, job_ids)
    needs_revision = revision.present? || (seen_warnings && plan.jobs.any?)
    return if (!needs_revision || revision == plan.revision) && plan.valid_selection?(job_ids)

    raise RaisePlanChanged.new(approval.warnings, plan.review_payload)
  end

  def verify_warnings_seen!(seen, approval: EmployeeChangeRequestApprovalCheck.new(self))
    return if seen.nil?

    current = approval.warnings
    seen = Array(seen).map(&:to_s)
    raise WarningsChanged, current if current.any? { |warning| !seen.include?(warning[:key]) }
  end

  def validate_lifecycle_payload
    allowed = termination? ? %w[last_day reason_category] : %w[return_date]
    keys = proposed_changes.is_a?(Hash) ? proposed_changes.keys.map(&:to_s) : []
    errors.add(:proposed_changes, "doesn't match this kind of request") unless keys.any? && (keys - allowed).empty?
    if termination? && proposed_changes.is_a?(Hash) && proposed_changes["reason_category"].present? &&
        !EmployeeStatusEvent::TERMINATION_REASONS.include?(proposed_changes["reason_category"].to_s)
      errors.add(:proposed_changes, "has an unknown reason")
    end
    errors.add(:sensitive_payload_encrypted, "must be blank") if sensitive_payload_encrypted.present?
  end

  def proposed_address_excludes_taxpayer_ids
    return unless proposed_changes.is_a?(Hash)

    proposed_changes.stringify_keys.slice(*ADDRESS_FIELDS).each do |field, value|
      errors.add(field, EmployeeContactValidator::ADDRESS_TIN_ERROR) if W9Digital.full_tin?(value)
    end
  end

  def with_w4_review_lock(actor, approve: false)
    Current.prevent_view_as_side_effects!
    self.class.transaction do
      locked_company = lock_company_for_w4_review!(actor)
      employee.lock!
      lock!
      association(:company).target = locked_company
      ModuleSwitch.with_open!(locked_company, W4PaperEntryService::KEY) do
        unless pending?
          message = superseded? ? "This W-4 was replaced by a newer submission." : "This W-4 was already decided."
          raise W4ReviewDecision::Conflict, message
        end

        yield authorized_review_actor!(actor, approve: approve)
      end
    end
  end

  def notify_decision!(actor)
    if requested_by_link_id.present?
      PortalNotifications.employee_address_decided!(self, actor: actor)
    else
      PortalNotifications.employee_change_decided!(self, actor: actor)
    end
  end

  # A client manager's decision takes the organization lock FOR SHARE before
  # the company row and checks the client portal entitlement again inside it
  # (PlatformEntitlements.with_portal_write_locks).
  def lock_company_for_w4_review!(actor)
    return Company.lock.find(company_id) unless actor&.client?

    expected_organization_id = Company.where(id: company_id).pick(:organization_id)
    OrganizationLock.lock_all!([ expected_organization_id ], mode: "FOR SHARE", return_records: false)
    locked_company = Company.lock.find(company_id)
    if locked_company.organization_id != expected_organization_id
      raise ModuleSwitch::OrganizationChanged, "Company ##{locked_company.id} organization changed while acquiring locks"
    end
    PlatformEntitlements.require_module!(locked_company, PlatformEntitlements::CLIENT_PORTAL_MODULE)
    locked_company
  end

  # Every read here is fresh (no query cache, no profile cache), so the locked
  # actor's organization, assignments and identity checks come from the rows
  # as they stand now, not from earlier in the request.
  def authorized_review_actor!(actor, approve: false)
    actor, allowed, reviewable = ActiveRecord::Base.uncached do
      CompanyFeatures.without_cache do
        locked_actor = User.lock.find_by(id: actor&.id)
        company.company_assignments.where(user_id: locked_actor&.id).lock.load
        reviewable = reviewable_by?(locked_actor)
        [ locked_actor, (approve && w4?) ? reviewable && w4_approvable_by?(locked_actor) : reviewable, reviewable ]
      end
    end
    return actor if allowed
    if w4? && approve && reviewable
      raise W4ReviewDecision::AccessDenied, W4ReviewDecision::STAFF_REVIEW_ONLY
    end
    raise W4ReviewDecision::AccessDenied, "You cannot review this W-4." if w4?

    if actor && (profile_address_origin? || lifecycle_request? || raise_request?) && same_person_reviewer?(actor)
      errors.add(:base, "Someone else must review a change to your own record or a request you submitted")
    else
      errors.add(:base, "Client configuration access required")
    end
    raise ActiveRecord::RecordInvalid, self
  end

  def client_address_reviewer?(actor)
    actor.client? && actor.organization_id == company.organization_id && profile_address? &&
      CompanyFeatures.for(company).employee_portal_feature?(:profile_requests)
  end

  def assign_own_record_signal
    return unless own_record?
    return if own_record_signal.present?

    if company.present? && CompanyFeatures.for(company).client_managed_employee_lifecycle?
      self.own_record_signal = EmployeeProfileIdentity.own_record_signal_for_client_managed(employee, requested_by)
    elsif employee && requested_by
      self.own_record_signal = "strong"
    end
  end

  def validate_profile_address_origin
    if requested_by_link_id.present?
      unless profile_address? && original_values.is_a?(Hash) &&
          proposed_changes.keys.map(&:to_s).all? { |key| original_values.stringify_keys.key?(key) }
        errors.add(:proposed_changes, "must contain only address fields and their original values")
      end
      validate_requester_link
      return
    end

    client_managed = company.present? && CompanyFeatures.for(company).client_managed_employee_lifecycle?
    if !client_managed || profile_address?
      unless profile_address? && original_values.is_a?(Hash) &&
          proposed_changes.keys.map(&:to_s).all? { |key| original_values.stringify_keys.key?(key) }
        errors.add(:proposed_changes, "must contain only address fields and their original values")
      end
    elsif !original_values.is_a?(Hash) ||
        !proposed_changes.keys.map(&:to_s).all? { |key| original_values.stringify_keys.key?(key) }
      errors.add(:original_values, "must include original values for all proposed changes")
    end

    own_identity = if client_managed
      EmployeeProfileIdentity.own_record_for_client_managed?(employee, requested_by)
    else
      EmployeeProfileIdentity.own_record?(employee, requested_by)
    end

    if !requested_by&.client? || employee&.company_id != company_id || !own_identity
      errors.add(:own_record, "must be the client requester’s employee record")
    end
  end

  def validate_requester_link
    return unless requested_by_link_id
    return if requested_by_link && requested_by_link.user_id == requested_by_id &&
      requested_by_link.employee_id == employee_id && requested_by_link.company_id == company_id

    errors.add(:requested_by_link, "must match the requester and employee")
  end

  def preserve_w4_submission
    immutable = %w[company_id employee_id requested_by_id requested_by_link_id request_kind
      employee_w4_signature_id supersedes_w4_request_id proposed_changes original_values request_notes direct_changes_applied
      sensitive_payload_encrypted]
    if (changed & immutable).any?
      errors.add(:base, "Submitted W-4 entries cannot be edited")
    end
  end

  def validate_w4_evidence
    validate_requester_link
    errors.add(:employee, "must be a W-2 employee of this company") unless employee&.company_id == company_id && employee.w2_employee?
    if employee_w4_signature
      signature = employee_w4_signature
      signer_matches = if signature.assisted_in_person?
        signature.employee_account_link_id.nil? && requested_by_link_id.nil? &&
          signature.user_id.nil? && signature.assisted_by_user_id == requested_by_id
      elsif signature.emailed_link?
        # Signed on an emailed W-4 link: requested by the person who sent it.
        signature.employee_account_link_id.nil? && requested_by_link_id.nil? && signature.user_id.nil? &&
          signature.employee_w4_invite&.invited_by_id == requested_by_id
      else
        signature.employee_account_link_id == requested_by_link_id && signature.user_id == requested_by_id
      end
      unless signature.company_id == company_id && signature.employee_id == employee_id &&
          signer_matches && signature.election_attributes == proposed_changes
        errors.add(:employee_w4_signature, "must match the employee, signer and submitted values")
      end
    elsif requested_by_link_id.present?
      errors.add(:employee_w4_signature, "is required for an employee submission")
    end
    if supersedes_w4_request && (!supersedes_w4_request.w4? || supersedes_w4_request.employee_id != employee_id ||
        supersedes_w4_request.company_id != company_id)
      errors.add(:supersedes_w4_request, "must be a W-4 request for the same employee")
    end
    errors.add(:sensitive_payload_encrypted, "must be blank for W-4 requests") if sensitive_payload_encrypted.present?
  end

  def prelock_payment_method_periods!
    period_ids = PayrollItem.where(company_id: company_id, employee_id: employee_id, payment_delivery_method: nil)
      .joins(:pay_period).where(pay_periods: { status: %w[draft calculated approved] })
      .distinct.pluck(:pay_period_id).sort
    PayPeriod.where(id: period_ids).order(:id).lock.load if period_ids.any?
  end

  def apply_profile_address!(reviewer:)
    before_values = employee.slice(*proposed_changes.keys)
    # A rate left blank on file isn't part of an address request.
    employee.blank_rates_read_as_zero = true
    employee.update!(proposed_changes)
    EmployeeContactChangeToConfirm.record!(
      employee: employee, actor: requested_by, before_values: before_values,
      after_values: employee.slice(*proposed_changes.keys), reviewer: reviewer
    )
  end

  def record_new_hire_contact_changes!(reviewer:)
    return unless CompanyFeatures.for(company).employee_portal_feature?(:profile_requests)

    fields = direct_changes_applied.keys & EmployeeContactChangeToConfirm::FIELDS.values.flatten
    EmployeeContactChangeToConfirm.record!(
      employee: employee, actor: requested_by, before_values: {},
      after_values: employee.slice(*fields), reviewer: reviewer
    )
  end

  def ensure_pending!
    return if pending?
    raise Cancelled, "This request was cancelled. Refresh to see the latest requests." if cancelled?

    errors.add(:status, "must be pending before review actions can be applied")
    raise ActiveRecord::RecordInvalid, self
  end

  def apply_proposed_changes!(actor:, effective_on:, raise_plan: nil, raise_job_ids: nil)
    tin_identity_before = employee.slice(*TIN_IDENTITY_FIELDS)
    attrs = effective_proposed_changes
    wage_rates = attrs.delete(:wage_rates)
    validate_supported_change_keys!(attrs.keys)
    safe_attrs = attrs.slice(*PERMITTED_EMPLOYEE_UPDATE_KEYS)
    # Requests submitted before the portal stopped sending contractor defaults
    # for W-2 workers may still carry them; never save them onto a W-2 worker.
    unless (safe_attrs[:employment_type].presence || employee.employment_type).to_s == "contractor"
      safe_attrs = safe_attrs.except(*Employee::CONTRACTOR_ONLY_ATTRIBUTES)
    end
    validate_department_scope!(safe_attrs)
    validate_and_normalize_contact_attrs!(safe_attrs, actor: actor)

    election_received = safe_attrs.delete(:w4_election_received)
    w4_attrs = safe_attrs.extract!(*EmployeeW4Election::PROFILE_ATTRIBUTES)
    payment_delivery_method_requested = safe_attrs.key?(:payment_delivery_method)
    payment_delivery_method = safe_attrs.delete(:payment_delivery_method)

    requested_pay_rate = safe_attrs.key?(:pay_rate) ? safe_attrs.delete(:pay_rate) : EmployeeCompensationChangeService::UNCHANGED
    basis = safe_attrs.extract!(*EmployeeCompensationChangeService::BASIS_ATTRIBUTES.map(&:to_sym))
    # A contractor's TIN another contractor record here already has is refused (F8).
    employee.check_duplicate_contractor_tin = true
    # A rate left blank on file isn't part of this request.
    employee.blank_rates_read_as_zero = true
    employee.update!(safe_attrs) if safe_attrs.present?
    if payment_delivery_method_requested
      EmployeePaymentDefaultService.new(
        employee: employee,
        method: payment_delivery_method,
        actor: actor
      ).call
    end
    EmployeeW4ElectionChangeService.new(
      employee: employee,
      attributes: w4_attrs,
      actor: actor,
      source: "client_approved",
      reason: "Approved client employee change request ##{id}", election_received: election_received
    ).call! if w4_attrs.present?

    wage_rate_edits = []
    conflict_wage_rate_ids = nil
    if raise_plan
      wage_rate_edits = raise_plan.wage_rate_edits(selected_ids: raise_job_ids)
      wage_rates = nil
      conflict_wage_rate_ids = wage_rate_edits.pluck(:id)
    end
    result = EmployeeCompensationChangeService.new(
      employee: employee,
      actor: actor,
      source: "client_approved",
      reason: "Approved client employee change request ##{id}",
      effective_on: effective_on,
      pay_rate: requested_pay_rate,
      basis: basis,
      reject_scheduled_conflict: true,
      wage_rates: wage_rates.presence,
      wage_rate_edits: wage_rate_edits,
      conflict_wage_rate_ids: conflict_wage_rate_ids
    ).call!
    if raise_plan
      @applied_compensation_effective_on = result&.effective_on
      verify_raise_is_paid!(@applied_compensation_effective_on || effective_on, requested_pay_rate, wage_rate_edits)
    end
    refuse_duplicate_contractor_tin_after_basis!(tin_identity_before)
  end

  # The last word on a raise, once it is saved and before anything commits:
  # what payroll reads (Employee#default_payroll_rate_on) must be the new pay
  # on the day it starts and on every later day the person's pay can change.
  # The checks before saving explain the usual reasons; this one catches any
  # other, such as a start date before their pay history begins.
  def verify_raise_is_paid!(start, pay_rate, wage_rate_edits)
    asked = pay_rate.equal?(EmployeeCompensationChangeService::UNCHANGED) ? wage_rate_edits.first&.fetch(:rate, nil) : pay_rate
    return if asked.nil?

    start = start.is_a?(String) ? Date.iso8601(start) : start.to_date
    saved = Employee.find(employee.id)
    changes = [ saved.employee_compensation_changes, saved.employee_wage_rate_versions ].flat_map { |rows| rows.pluck(:effective_on, :ends_on) }
      .flat_map { |from, to| [ from, to && to + 1 ] }.compact.select { |date| date > start }
    job_ids = wage_rate_edits.pluck(:id).drop(1)
    [ start, *changes.uniq.sort ].each do |date|
      if saved.default_payroll_rate_on(date).to_d.round(2) != asked.to_d.round(2)
        raise_unpaid!(saved.full_name, date)
      end
      next if job_ids.empty?

      rates = saved.wage_rates_on(date).index_by(&:id)
      unpaid_id = job_ids.find { |id| !rates[id] || rates[id].rate.to_d.round(2) != asked.to_d.round(2) }
      if unpaid_id
        label = saved.wage_rates_on(start).find { |rate| rate.id == unpaid_id }&.label || saved.employee_wage_rates.find(unpaid_id).label
        raise_unpaid!(saved.full_name, date, job: label)
      end
    end
  end

  def raise_unpaid!(name, old, job: nil)
    day = old.strftime("%b %-d, %Y")
    if job
      raise NoLongerApplies, "Payroll wouldn't pay the new rate for #{job} from #{day}. Review that job's pay history, " \
        "choose a different date in Raise starts, or leave that job's rate as it is."
    end
    if old > PayrollBusinessClock.today
      raise NoLongerApplies, "#{name}'s pay is already set to change on #{day}, so payroll would stop paying this raise that day. " \
        "Review or cancel that change on their pay history first, then approve this request, or refuse it with a note."
    end
    raise NoLongerApplies, "Payroll would pay #{name} the old amount again from #{day}, because their pay history has its own entry that day. " \
      "Choose #{day} or later in Raise starts, or refuse this request with a note."
  end

  # The pay basis (employment type) lands without validations, so when an
  # approval makes the worker a contractor, or changes its TIN or contractor
  # type, the saved record is checked against other contractors (F8). Other
  # edits to legacy records that already share a TIN still go through.
  def refuse_duplicate_contractor_tin_after_basis!(before)
    saved = Employee.find(employee.id)
    return if saved.slice(*TIN_IDENTITY_FIELDS) == before

    saved.refuse_duplicate_contractor_tin!
  end

  def effective_proposed_changes
    visible = normalize_proposed_changes(proposed_changes.deep_symbolize_keys)
    protected_values = normalize_proposed_changes(sensitive_payload.fetch(:proposed, {}))
    validate_protected_identifiers!(visible, protected_values)
    visible.except(*IDENTIFIER_KEYS).merge(protected_values)
  end

  def effective_original_values
    visible = normalize_proposed_changes(original_values.deep_symbolize_keys)
    protected_values = normalize_proposed_changes(sensitive_payload.fetch(:original, {}))
    visible.except(*IDENTIFIER_KEYS).merge(protected_values)
  end

  def normalize_proposed_changes(attrs)
    return attrs unless attrs[:ssn].present?

    attrs.except(:ssn).merge(ssn_encrypted: attrs[:ssn])
  end

  def validate_protected_identifiers!(visible, protected_values)
    missing = visible.keys.intersection(IDENTIFIER_KEYS) - protected_values.keys
    return if missing.empty?

    errors.add(
      :proposed_changes,
      "contains an identifier that must be resubmitted securely: #{missing.join(', ')}"
    )
    raise ActiveRecord::RecordInvalid, self
  end

  def verify_original_values!
    expected_values = effective_original_values.slice(*effective_proposed_changes.keys)
    conflicts = expected_values.each_with_object([]) do |(key, expected), fields|
      actual = current_value_for(key)
      expected = raise_rate_amounts(expected) if key.to_sym == :wage_rates && raise_request?
      fields << key unless comparable_value(key, actual) == comparable_value(key, expected)
    end
    return if conflicts.empty?

    if raise_request?
      raise NoLongerApplies, "#{employee.full_name}'s pay changed after the client asked for this raise, " \
        "so the amount they asked for may not fit. Refuse this request with a note and ask them to send a new one."
    end
    errors.add(:base, "Employee data changed after this request was submitted: #{conflicts.join(', ')}")
    raise ActiveRecord::RecordInvalid, self
  end

  def current_value_for(key)
    if key.to_sym == :wage_rates && raise_request?
      # A raise carries only the main rate; compare that one, with its amount.
      ids = Array(original_values["wage_rates"]).filter_map { |rate| rate.is_a?(Hash) ? rate["id"] : nil }
      return raise_rate_amounts(current_wage_rates_payload.select { |rate| ids.include?(rate[:id]) })
    end
    return current_wage_rates_payload if key.to_sym == :wage_rates
    return false if key.to_sym == :w4_election_received

    if EmployeeCompensationChangeService::COMPENSATION_ATTRIBUTES.include?(key.to_s)
      EmployeeCompensationChangeService.snapshot(employee, PayrollBusinessClock.today).fetch(key.to_s)
    else
      employee.public_send(key)
    end
  end

  # A raise keeps the main rate's name and flags, so staff renaming it, or
  # marking it as the main one, doesn't make the client's request out of date.
  def raise_rate_amounts(rates)
    Array(rates).map { |rate| rate.to_h.symbolize_keys.slice(:id, :rate) }
  end

  def current_wage_rates_payload
    employee.wage_rates_on(PayrollBusinessClock.today).map do |rate|
      {
        id: rate.id,
        label: rate.label,
        rate: rate.rate.to_f,
        is_primary: rate.is_primary,
        active: rate.active
      }
    end
  end

  def comparable_value(key, value)
    return value.to_s.gsub(/\D/, "").presence if IDENTIFIER_KEYS.include?(key.to_sym)

    case value
    when BigDecimal, Numeric
      BigDecimal(value.to_s).to_s("F")
    when Date, Time, DateTime
      value.iso8601
    when Hash
      value.stringify_keys.sort.to_h.transform_values { |nested| comparable_value(:nested, nested) }
    when Array
      value.map { |nested| comparable_value(:nested, nested) }
    else
      value
    end
  end

  def validate_supported_change_keys!(keys)
    unsupported_keys = keys.map(&:to_sym) - PERMITTED_EMPLOYEE_UPDATE_KEYS - [ :wage_rates ]
    return if unsupported_keys.empty?

    errors.add(:proposed_changes, "contains unsupported fields: #{unsupported_keys.join(', ')}")
    raise ActiveRecord::RecordInvalid, self
  end

  def validate_and_normalize_contact_attrs!(safe_attrs, actor:)
    return unless safe_attrs.key?(:email) || safe_attrs.key?(:phone)

    result = EmployeeContactValidator.call(
      employee: employee,
      company: company,
      email: safe_attrs.key?(:email) ? safe_attrs[:email] : :unchanged,
      phone: safe_attrs.key?(:phone) ? safe_attrs[:phone] : :unchanged,
      actor: actor,
      source: "client"
    )
    unless result.valid?
      result.errors.each do |field, messages|
        messages.each { |message| errors.add(field, message) }
      end
      raise ActiveRecord::RecordInvalid, self
    end

    safe_attrs[:email] = result.normalized_email if safe_attrs.key?(:email)
    safe_attrs[:phone] = result.normalized_phone if safe_attrs.key?(:phone)
    safe_attrs[:contact_source] = "client"
  end

  def validate_department_scope!(attrs)
    return unless attrs.key?(:department_id)
    return if attrs[:department_id].blank?
    return if Department.exists?(id: attrs[:department_id], company_id: employee.company_id)

    errors.add(:proposed_changes, "contains a department outside the employee company")
    raise ActiveRecord::RecordInvalid, self
  end
end
