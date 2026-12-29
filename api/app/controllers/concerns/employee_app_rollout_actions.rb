# frozen_string_literal: true

module EmployeeAppRolloutActions
  extend ActiveSupport::Concern

  # Printed codes are shown once, in the response, so a code wave stays small
  # enough to print. Email invites of any size go out in the background
  # (EmployeeAppInviteBatch).
  MAX_WAVE_SIZE = 25
  REQUEST_KEY = /\A[A-Za-z0-9-]{16,64}\z/
  APP_OFF = "The employee app isn't turned on for this company."
  EMPLOYEE_NOT_FOUND = "Employee not found in this company."
  EMAIL_ON_FILE_ONLY = "Email invites go only to the employee's email on file. Update their contact details first."

  included do
    before_action :disable_response_caching
    before_action :check_rollout_company
    before_action :refuse_support_session!, only: %i[change bulk_invite bulk_resend]
    before_action :require_rollout_access, only: %i[change bulk_invite bulk_resend]

    rescue_from ActiveRecord::RecordNotFound do
      render json: { error: EMPLOYEE_NOT_FOUND }, status: :not_found
    end

    rescue_from EmployeeLinks::Error do |error|
      render json: { error: EmployeeLinks::AppUrl.client_message_for(error.message, current_user) }, status: :unprocessable_content
    end

    rescue_from EmployeeLinks::Forbidden do |error|
      render json: { error: error.message }, status: :forbidden
    end

    rescue_from EmployeeLinks::SignUpAccepted do |error|
      message = if current_user.client? && error.message == EmployeeLinks::Resend::ACCEPTED_STALE
        "This person already created their account, but that sign-up can no longer finish. Ask #{current_company.payroll_firm_name} to reset this sign-up."
      else
        error.message
      end
      render json: { error: message, code: "sign_up_accepted" }, status: :conflict
    end
  end

  def show
    summary = rollout.summary(actor: current_user)
    render json: { data: summary.merge(can_manage_invites: can_manage_invites?, can_print_codes: can_print_codes?,
      max_wave_size: MAX_WAVE_SIZE, max_batch_size: EmployeeAppInviteBatch::MAX_SIZE,
      invite_batch: batch_payload(EmployeeAppInviteBatch.latest(current_company))) }
  end

  def invite_batch
    batch = EmployeeAppInviteBatch.find(current_company, params[:batch_id].to_s[/\A\d{1,18}\z/])
    return render json: { error: "This group of invites wasn't found. Refresh the page." }, status: :not_found unless batch

    render json: { data: batch_payload(batch) }
  end

  def employee
    record = rollout.employees.find(params[:employee_id])
    render json: { data: employee_payload(record) }
  end

  def change
    record = rollout.employees.find(params[:employee_id])
    skip_default_audit_log!
    operation = params[:operation]
    options = { actor: current_user, request: request }
    EmployeeLinks.require_staff!(current_user, current_company) if %w[reset_sign_up replace_phone_login].include?(operation)
    access = access_for_change(record) unless operation == "invite"
    refuse_other_address!(record.email)

    result = case operation
    when "invite"
      issue_invite(record, options)
    when "resend"
      EmployeeLinks::Resend.call(link: access, **options, **delivery_options)
    when "unlock"
      EmployeeLinks::Unlock.call(link: access, **options)
      {}
    when "revoke"
      EmployeeLinks::Revoke.call(link: access, reason: reason, **options)
      {}
    when "reset_sign_up"
      EmployeeLinks::ResetSignUp.call(link: access, reason: reason, **options, **delivery_options)
    when "replace_phone_login"
      raise EmployeeLinks::Error, APP_OFF unless rollout.enabled

      # The printed code's address, fixed before the code is issued.
      @link_origin ||= EmployeeLinks::AppUrl.require_live_address!(current_company)
      EmployeeLinks::ReplacePhoneLogin.call(link: access, reason: reason,
        identity_check_method: params[:identity_check_method], **options)
    end
    delivery = result.is_a?(EmployeeLinks::Invite::Result) ? delivery_result(result) : result
    render json: { data: employee_payload(record.reload), **delivery }
  end

  def bulk_invite
    if params[:delivery] != "code"
      employee_ids = batch_employee_ids
      refuse_other_address!(nil)
      delivery_options
      return start_batch("invite", employee_ids)
    end

    employee_ids = params[:employee_ids]
    unless employee_ids.is_a?(Array) && employee_ids.size.between?(1, MAX_WAVE_SIZE) &&
        employee_ids.all? { |id| positive_id?(id) }
      raise EmployeeLinks::Error, "Select between 1 and #{MAX_WAVE_SIZE} employees."
    end
    refuse_other_address!(nil)
    delivery = delivery_options.merge(confirm_same_person_email: false)

    skip_default_audit_log!
    # Only this company's records get names or service calls. Preserve the
    # submitted order so results match the operator's wave.
    ids = employee_ids.map(&:to_i).uniq
    records = rollout.employees.where(id: ids).index_by(&:id)
    options = { actor: current_user, request: request, **delivery }
    render json: { data: ids.map { |id| invite_row(id, records[id], options) } }
  end

  # Resends every open email invite in the list, in the background.
  def bulk_resend
    employee_ids = batch_employee_ids
    refuse_other_address!(nil)
    raise EmployeeLinks::Error, "Group resends go by email." unless params[:delivery].nil? || params[:delivery] == "email"

    params[:delivery] = "email"
    delivery_options
    start_batch("resend", employee_ids)
  end

  private

  # Any number of employees, each named once, in the order given.
  def batch_employee_ids
    employee_ids = params[:employee_ids]
    unless employee_ids.is_a?(Array) && employee_ids.any? && employee_ids.all? { |id| positive_id?(id) }
      raise EmployeeLinks::Error, "Select at least one employee."
    end
    ids = employee_ids.map(&:to_i).uniq
    if ids.size > EmployeeAppInviteBatch::MAX_SIZE
      raise EmployeeLinks::Error, "Select up to #{EmployeeAppInviteBatch::MAX_SIZE} employees at a time."
    end
    ids
  end

  def start_batch(operation, employee_ids)
    key = params[:request_key]
    raise EmployeeLinks::Error, "Refresh the page and try again." unless key.is_a?(String) && key.match?(REQUEST_KEY)

    skip_default_audit_log!
    batch, replayed = EmployeeAppInviteBatch.start!(company: current_company, actor: current_user, operation: operation,
      employee_ids: employee_ids, request_key: key, request: request)
    render json: { data: batch.payload(for_staff: current_user.staff_member?) }, status: replayed ? :ok : :accepted
  end

  # A client never sees which staff member started a group or a staff-only
  # reason. Looking at a stuck group queues its job again.
  def batch_payload(batch)
    return unless batch

    batch.nudge! unless Current.impersonated_session?
    batch.payload(for_staff: current_user.staff_member?)
  end

  def disable_response_caching
    response.headers["Cache-Control"] = "private, no-store"
  end

  def check_rollout_company
    return if current_company && (params[:company_id].nil? || params[:company_id] == current_company.id.to_s)

    render json: { error: "Company not found." }, status: :not_found
  end

  def require_rollout_access
    EmployeeLinks.require_invitation_management!(current_user, current_company)
  end

  # A support session (View As, or Clerk's Sign in as) only looks: no invite,
  # resend, unlock, revoke, reset or printed code goes out under someone
  # else's sign-in. View As is already refused as read only
  # (ViewAsEnforcement); this refuses Sign in as with the tracker's words.
  def refuse_support_session!
    return unless Current.impersonated_session?

    render json: { error: OnboardingForms::Guard::IMPERSONATION_MESSAGE, code: "impersonated" }, status: :forbidden
  end

  # A support session (View As, or Clerk's Sign in as) only looks: no Invite buttons.
  def can_manage_invites?
    !Current.impersonated_session? && EmployeeLinks.manage_invitations_allowed?(current_user, current_company)
  end

  def staff_actions?
    EmployeeLinks.staff_management_allowed?(current_user, current_company)
  end

  # A support session makes no printed sign-up codes either.
  def can_print_codes?
    !Current.impersonated_session? && staff_actions?
  end

  # Invites are always sent to the address on the employee's record; a
  # request naming any other address is refused rather than ignored.
  def refuse_other_address!(email_on_file)
    return unless params.key?(:email)
    return if email_on_file && params[:email].is_a?(String) && EmployeeLinks.same_email?(params[:email], email_on_file)

    raise EmployeeLinks::Error, EMAIL_ON_FILE_ONLY
  end

  def rollout
    @rollout ||= EmployeeAppRollout.new(current_company)
  end

  def employee_payload(record)
    access = rollout.latest_access(record)
    manages_access = !Current.impersonated_session? &&
      EmployeeLinks.access_management_allowed?(current_user, current_company)
    rollout.employee_status(record, access, include_issuer: current_user.staff_member?).merge(
      enabled: rollout.enabled, can_manage_invites: can_manage_invites?,
      staff_actions: staff_actions?, can_print_codes: can_print_codes?,
      can_replace_phone_login: !Current.impersonated_session? && staff_actions? &&
        StaffRolePolicy.allowed?(current_user, :reset_two_step_sign_in, company: current_company),
      can_unlock: manages_access,
      can_revoke: manages_access && (staff_actions? || !access&.former?),
      # A client manager can't re-invite an employee whose own app login was
      # turned off (EmployeeContactValidator); staff confirm that login.
      reinvite_needs_staff: (!staff_actions? && access&.user&.portal_employee?) || false,
      agreements: agreements_payload(record)
    )
  end

  # Terms, paperless answers and app use for the profile panel, from the same
  # read model as the company report (EmployeeAppStatusReport).
  def agreements_payload(record)
    report = EmployeeAppStatusReport.new(current_company)
    row = report.row(record)
    row.slice(:terms, :pay_statements, :w2gu).merge(
      account: row[:account].slice(:status, :label, :signed_up, :invite_sent_at, :signed_up_at, :last_opened_at,
        :earlier_employment_last_opened_at),
      current_terms_version: EmployeeTermsVersion.current&.version,
      opens_recorded_since: EmployeeAppStatusReport::APP_OPENS_RECORDED_SINCE.iso8601,
      delivery_consent_enabled: CompanyFeatures.for(current_company).employee_portal_feature?(:delivery_consent)
    )
  end

  def positive_id?(value)
    (value.is_a?(Integer) || value.is_a?(String)) && value.to_s.match?(/\A[1-9]\d{0,18}\z/) && value.to_i <= 2**63 - 1
  end

  def access_for_change(record)
    access = rollout.latest_access(record)
    return access if access && positive_id?(params[:access_id]) && access.id == params[:access_id].to_i

    raise EmployeeLinks::Error, "This employee's app access changed. Refresh and try again."
  end

  def reason
    params[:reason] if params[:reason].is_a?(String)
  end

  def delivery_options
    raise EmployeeLinks::Error, APP_OFF unless rollout.enabled

    delivery = params[:delivery]
    raise EmployeeLinks::Error, "Choose email or a printed sign-up code." unless %w[email code].include?(delivery)
    # Printed codes are staff-only (EmployeeLinks.require_code_issuer!),
    # refused here as a 403 before any invite in a wave is attempted.
    EmployeeLinks.require_code_issuer!(current_user, current_company) if delivery == "code"
    # Checked once, before any invite; printed codes reuse it, so an expired check can't blank a sheet's address.
    @link_origin ||= EmployeeLinks::AppUrl.require_live_address!(current_company)
    if delivery == "code" && !@link_origin
      raise EmployeeLinks::Error, "The employee app address isn't set up for this company."
    end

    { delivery: delivery, confirm_same_person_email: params[:confirm_same_person_email] == true }
  end

  def issue_invite(record, options)
    EmployeeLinks::Invite.call(employee: record, **options, **delivery_options, explain_demo_refusal: true)
  end

  def delivery_result(result)
    return { email_status: result.email_status } unless result.code

    { print: {
      name: result.link.employee.display_name,
      code: result.code,
      url: EmployeeLinks::AppUrl.entry_url(current_company, path: result.path, origin: @link_origin),
      expires_at: result.link.invite_expires_at,
      phone_sign_in: EmployeeLinks.phone_sign_in_allowed?(current_company),
      # What the sheet tells them to have ready: a business signs up with its
      # EIN, everyone else with date of birth and SSN last 4 (Verify).
      identity_check: result.link.employee.business_contractor? ? "ein" : "dob_ssn"
    } }
  end

  def invite_row(id, record, options)
    return { id: id, error: EMPLOYEE_NOT_FOUND } unless record

    { id: id, **delivery_result(EmployeeLinks::Invite.call(employee: record, **options)) }
  rescue EmployeeLinks::Error => error
    { id: id, error: EmployeeLinks::AppUrl.client_message_for(error.message, current_user) }
  rescue StandardError => error
    # Keep already-issued codes in the response even if a later row fails.
    Rails.logger.error("[EmployeeAppRollout] Invite failed for employee #{id}: #{error.class}")
    { id: id, error: "Couldn't complete this invite. Check the employee's app status before trying again." }
  end
end
