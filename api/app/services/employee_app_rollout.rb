# frozen_string_literal: true

# Company-scoped read model. Credentials and login records are never serialized.
class EmployeeAppRollout
  EXPIRING_WITHIN = 3.days
  DISPLAY_LABELS = {
    not_invited: "Not invited", invited: "Invited", reinvited: "Re-invited", invite_expired: "Invite expired",
    locked: "Locked", active: "Signed up", deactivated: "Deactivated", former: "Former", revoked: "Revoked"
  }.freeze

  attr_reader :enabled

  def initialize(company, now: Time.current)
    @company = company
    @now = now
    @enabled = EmployeeAccountLink.new(company: company).portal_enabled?
  end

  def employees
    @company.employees.order(:last_name, :first_name, :id)
  end

  def latest_access(employee)
    latest_access_scope.where(employee_id: employee.id).first
  end

  def employee_status(employee, access, include_issuer: false)
    status = {
      id: employee.id,
      name: employee.display_name,
      email: employee.email,
      status: status_of(access),
      access_id: access&.id,
      activated_at: access&.activated_at,
      former_access_until: access&.former_access_until,
      invite_expires_at: access&.invite_expires_at,
      invite_delivery: access&.invite_delivery,
      # How the link's login signs in; for a phone, only its last 4 digits.
      sign_in_method: sign_in_method_of(access&.user),
      sign_in_phone_last4: access&.user&.sign_in_phone_e164&.last(4),
      locked_until: access&.activation_locked_until,
      reset_pending: access&.sign_up_reset_pending? || false,
      can_invite: employee.active? && (!access || access.revoked? || access.former?)
    }
    status[:invited_by_name] = access&.invited_by&.name if include_issuer
    status
  end

  def sign_in_method_of(user)
    return unless user

    return "phone" if user.phone_sign_in?

    "email" if user.email.present?
  end

  # Each employee's latest access, keyed by employee id. DISTINCT ON returns
  # one row per employee, even across rehires and resends.
  def latest_accesses(scope = nil)
    links = latest_access_scope.select("DISTINCT ON (employee_id) employee_account_links.*")
    links = links.where(employee_id: scope) if scope
    links.reorder(:employee_id, id: :desc).index_by(&:employee_id)
  end

  def summary(actor:)
    latest = latest_accesses
    contact_context = EmployeeContactValidator.contact_details_context(company: @company)
    login_emails = matching_login_emails(contact_context.fetch(:company_email_counts).keys)
    candidate_rows = []
    todo = { locked: [], needs_contact_details: [], expiring: [], reset_pending: [], cleanup: [] }
    counts = { ready_to_invite: 0, needs_info: 0, invited: 0, active: 0, needs_contact_details: 0, locked: 0, former: 0 }
    people = []
    logins = User.where(id: latest.values.filter_map(&:user_id)).pluck(:id, :active).to_h
    own = own_record_hints(actor)
    roster = employees.to_a
    statuses = roster.to_h { |employee| [ employee.id, employee_status(employee, latest[employee.id]) ] }
    blockers = invite_blockers(roster.select { |employee| statuses[employee.id][:can_invite] })

    roster.each do |employee|
      access = latest[employee.id]
      row = statuses[employee.id]
      blocker = blockers[employee.id]
      contact = EmployeeContactValidator.contact_details_status(employee, context: contact_context)
      email = EmployeeLinks.normalized_email(employee.email)
      email_ready = EmployeeLinks.email_format?(email) && contact["email_issue"].nil?
      needs_contact = employee.active? && (contact["needs_contact_details"] || !email_ready)

      review_email = false
      if row[:can_invite]
        review_email = email_ready && login_emails.include?(email) &&
          !EmployeeContactValidator.validate_for_invite(employee, company: @company, actor: actor).valid?
        if blocker
          # Counted only where the person list says Needs info: turned-off
          # access shows as Turned off (person), not as needing details.
          counts[:needs_info] += 1 unless turned_off_access?(access)
        else
          candidate_rows << row.slice(:id, :name, :email).merge(email_ready: email_ready && !review_email, email_review_required: review_email)
          counts[:ready_to_invite] += 1 if email_ready && !review_email
        end
      end
      counts[row[:status]] += 1 if counts.key?(row[:status])
      counts[:needs_contact_details] += 1 if needs_contact
      todo[:needs_contact_details] << row.slice(:id, :name) if needs_contact
      todo[:locked] << row.slice(:id, :name, :locked_until) if row[:status] == :locked
      if access&.invited?
        if row[:reset_pending]
          todo[:reset_pending] << row.slice(:id, :name) if actor.staff_member?
        elsif access.invite_expires_at && access.invite_expires_at <= @now + EXPIRING_WITHIN
          todo[:expiring] << row.slice(:id, :name, :invite_expires_at).merge(expired: access.invite_expires_at <= @now)
        end
      end
      if employee.status == "inactive" && employee.termination_date.nil? && !employee.portal_pending_approval?
        todo[:cleanup] << row.slice(:id, :name)
      end
      next unless employee.active?

      people << person(employee, access, row, email_ready: email_ready, email_issue: contact["email_issue"],
        review_email: review_email, login_active: logins[access&.user_id], own: own.call(employee), blocker: blocker)
    end

    { enabled: enabled, counts: counts, candidates: candidate_rows, todo: todo, lock_alert: recent_lock_alert, people: people }
  end

  # One active employee's place in the rollout, for the invite list's status
  # filters. not_invited: no current invite or login (including an earlier
  # invite that expired unused, or a rehire's closed link). needs_info: an
  # invite would be refused (InviteEligibility.blocker, given as
  # needs_info_reason). turned_off: a login or access someone turned off.
  PERSON_STATES = %i[set_up invited not_invited needs_info missing_email locked turned_off].freeze

  def person(employee, access, row, email_ready:, email_issue:, review_email:, login_active:, own:, blocker: nil)
    expired = access&.invited? && access.invite_expires_at.present? && access.invite_expires_at <= @now || false
    state = case row[:status]
    when :locked then :locked
    when :invited then :invited
    when :active then login_active == false ? :turned_off : :set_up
    when :revoked then turned_off_access?(access) ? :turned_off : nil
    end
    state ||= if blocker then :needs_info
    elsif email_ready then :not_invited
    else :missing_email
    end
    {
      id: employee.id, name: employee.display_name, email: employee.email.presence,
      contact_revision: employee.contact_revision, state: state, access_id: access&.id,
      email_problem: (email_problem(employee.email, email_issue) unless email_ready),
      needs_info_reason: (blocker if state == :needs_info),
      email_review_required: review_email,
      invite_expires_at: (access.invite_expires_at&.iso8601 if access&.invited?), invite_expired: expired,
      invite_delivery: (access.invite_delivery if access&.invited?), reset_pending: access&.sign_up_reset_pending? || false,
      # Turned-off access is re-invited only on purpose, from the employee record.
      can_invite: state == :not_invited && row[:can_invite] && email_ready && !review_email,
      can_resend: state == :invited && access.invite_delivery != "code" && !access.sign_up_reset_pending? && email_ready,
      needs_attention: state.in?(%i[needs_info missing_email locked]) || review_email || expired || (state == :invited && row[:reset_pending]),
      own_record: own
    }
  end

  private

  # Access someone turned off, as opposed to an invite that expired unused.
  def turned_off_access?(access)
    access.present? && status_of(access) == :revoked && access.revoked_reason != "invite_expired"
  end

  # Why each of these people can't be invited yet, by employee id, from the
  # same rule the invite uses. Ready-to-pay checks run as one batch.
  # The readiness check reads each person's pay rates, compensation history,
  # W-4s and withholding letters; they are loaded for everyone at once here
  # (as the client Employees list does), so the check costs the same number
  # of queries for 5 people or 500.
  READINESS_PRELOADS = %i[employee_wage_rates employee_wage_rate_versions employee_compensation_changes
    employee_w4_elections employee_withholding_letters].freeze

  def invite_blockers(candidates)
    gated = candidates.select(&:readiness_gate_enforced?)
    ActiveRecord::Associations::Preloader.new(records: gated, associations: READINESS_PRELOADS).call if gated.any?
    readiness = gated.any? ? EmployeeReadinessEvaluator.evaluate_batch(gated, company: @company) : {}
    candidates.each_with_object({}) do |employee, result|
      reason = EmployeeLinks::InviteEligibility.blocker(employee, readiness: readiness[employee.id])
      result[employee.id] = reason if reason
    end
  end

  def email_problem(email, issue)
    return "missing" if email.blank?

    issue.presence || "invalid"
  end

  # A client manager's own employee record, by the cheap strong and name
  # signals EmployeeProfileIdentity uses: a link to their login, their login
  # email, or their full name. Only where client-managed updates route those
  # edits to Cornerstone (ClientEmployeeUpdateService); the save itself
  # stays the authority.
  def own_record_hints(actor)
    return ->(_employee) { false } unless actor&.client? && CompanyFeatures.for(@company).client_managed_employee_lifecycle?

    linked = EmployeeAccountLink.where(company: @company, user_id: actor.id).pluck(:employee_id).to_set
    lambda do |employee|
      linked.include?(employee.id) || EmployeeProfileIdentity.normalized_email_match?(employee.email, actor.email) ||
        EmployeeProfileIdentity.normalized_full_name_match?(employee.first_name, employee.last_name, actor.name)
    end
  end

  def matching_login_emails(employee_emails)
    email = EmployeeContactValidator.normalized_email_node(User.arel_table[:email])
    User.where(email.in(employee_emails)).distinct.pluck(email).to_set
  end

  def latest_access_scope
    EmployeeAccountLink.where(company: @company).includes(:invited_by, :user).order(id: :desc)
  end

  public

  # The status people see, shared by the company report (EmployeeAppStatusReport)
  # and the employee panel. Invite actions keep using status_of. A signed-up link
  # whose login was turned off reads "Deactivated"; an open invite that follows
  # an earlier sign-up (a rehire's new link, or a sign-up reset) reads "Re-invited".
  def display_status(access, user:, reinvited:)
    status = status_of(access)
    return (user && !user.active? ? :deactivated : :active) if status == :active
    return status unless status == :invited
    return :invite_expired if access.invite_expires_at && access.invite_expires_at <= @now

    reinvited ? :reinvited : :invited
  end

  # Open invites, among these links, that follow an earlier link for the same
  # employee or a sign-up reset (finished or pending).
  def reinvited_link_ids(links)
    open = links.select(&:invited?)
    return Set.new if open.empty?

    reset = AuditLog.where(company_id: @company.id, record_type: EmployeeLinks::AUDIT_RECORD_TYPE, record_id: open.map(&:id),
      action: "employee_links#sign_up_reset").distinct.pluck(:record_id).to_set
    by_employee = links.group_by(&:employee_id)
    open.select do |link|
      reset.include?(link.id) || link.sign_up_reset_pending? || by_employee[link.employee_id].any? { |other| other.id < link.id }
    end.to_set(&:id)
  end

  def status_of(access)
    return :not_invited unless access
    # Activation locks are only written while a link is still invited and are
    # cleared on bind/claim, so an active link never carries one.
    return :locked if access.invited? && access.activation_locked?(@now)

    access.status.to_sym
  end

  private

  def recent_lock_alert
    AuditLog.where(company: @company, action: "employee_links#activation_lock_alert")
      .where(created_at: (@now - EmployeeAccountLink::LOCK_DURATION)..)
      .order(created_at: :desc, id: :desc).pick(:created_at)
  end
end
