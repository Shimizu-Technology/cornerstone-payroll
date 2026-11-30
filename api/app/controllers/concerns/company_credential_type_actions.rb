# frozen_string_literal: true

module CompanyCredentialTypeActions
  extend ActiveSupport::Concern

  included do
    before_action :prepare_credential_type_request!
    rescue_from ModuleSwitch::Off, ActiveRecord::RecordNotFound do
      render json: { error: "Credentials are unavailable" }, status: :not_found
    end
    rescue_from EmployeeCredentials::Manager::Forbidden do |error|
      render json: { error: error.message }, status: :forbidden
    end
    rescue_from EmployeeCredentials::Manager::Conflict do |error|
      render json: { error: error.message }, status: :conflict
    end
    rescue_from EmployeeCredentials::Manager::Invalid do |error|
      render json: { error: error.message }, status: :unprocessable_entity
    end
  end

  def index
    state = credential_switch_state
    return head :no_content unless state

    today = PayrollBusinessClock.today
    types = CompanyCredentialType.where(company_id: current_company_id)
      .order(Arel.sql("CASE WHEN status = 'active' THEN 0 ELSE 1 END"), :name, :id)
      .to_a
    active_credentials = EmployeeCredential.where(company_id: current_company_id, state: "active")
      .includes(:employee, :company_credential_type)
      .order(Arel.sql("expires_on ASC NULLS LAST"), :id)
      .to_a

    latest_terms = EmployeeCredentials::Manager.latest_termination_event_ids(
      current_company_id,
      active_credentials.map(&:employee_id)
    )
    active_credentials.reject! { |cred| cred.stale_after_termination?(latest_terms[cred.employee_id]) }

    counts_by_type = Hash.new { |hash, key| hash[key] = { current: 0, expiring_soon: 0, expired: 0, total_active: 0 } }
    summary = { current: 0, expiring_soon: 0, expired: 0, total_active: 0 }
    credential_rows = active_credentials.map do |cred|
      derived = cred.derived_status(as_of: today)
      bucket = counts_by_type[cred.company_credential_type_id]
      bucket[:total_active] += 1
      summary[:total_active] += 1
      if %w[current expiring_soon expired].include?(derived)
        bucket[derived.to_sym] += 1
        summary[derived.to_sym] += 1
      end
      serialize_credential_overview_row(cred, today: today, derived: derived)
    end

    render json: {
      turned_off_at: state[:turned_off_at],
      active: state[:active],
      never_activated: state[:never_activated],
      can_manage: can_manage_credential_types?(state[:active]),
      guam_today: today.iso8601,
      summary: summary,
      credential_types: types.map { |type| serialize_credential_type(type, counts: counts_by_type[type.id]) },
      credentials: credential_rows
    }
  end

  private

  def prepare_credential_type_request!
    skip_default_audit_log!
    response.headers["Cache-Control"] = "private, no-store"
  end

  def credential_switch_state
    return nil if current_company.practice_copy?

    latest = CompanyModuleSwitch.where(company_id: current_company_id, key: [ "hr.credentials", "hr.checklists.client_view" ])
      .select("DISTINCT ON (key) company_module_switches.*")
      .order(:key, id: :desc)
      .index_by(&:key)
    cred_switch = latest["hr.credentials"]
    if client_audience?
      return nil unless cred_switch&.open? && latest["hr.checklists.client_view"]&.open?
    end

    { active: cred_switch&.open? == true, turned_off_at: cred_switch&.turned_off_at, never_activated: cred_switch.nil? }
  end

  def serialize_credential_type(type, counts: nil)
    if client_audience?
      serialize_client_credential_type(type, counts: counts)
    else
      serialize_staff_credential_type(type, counts: counts)
    end
  end

  def serialize_staff_credential_type(type, counts: nil)
    {
      id: type.id,
      name: type.name,
      category: type.category,
      owner_party: type.owner_party,
      applies_to: type.applies_to,
      reminder_days: type.reminder_days,
      renewal_note: type.renewal_note,
      status: type.status,
      archived_at: type.archived_at,
      counts: counts || { current: 0, expiring_soon: 0, expired: 0, total_active: 0 }
    }
  end

  def serialize_client_credential_type(type, counts: nil)
    status_only = type.owner_party != "client"
    payload = {
      id: type.id,
      name: type.name,
      category: type.category,
      owner_party: type.owner_party,
      reminder_days: type.reminder_days,
      status: type.status,
      archived_at: type.archived_at,
      counts: counts || { current: 0, expiring_soon: 0, expired: 0, total_active: 0 }
    }
    unless status_only
      payload[:applies_to] = type.applies_to
      payload[:renewal_note] = type.renewal_note
    end
    payload
  end

  def serialize_credential_overview_row(cred, today:, derived:)
    {
      id: cred.id,
      employee_id: cred.employee_id,
      employee_name: cred.employee.full_name,
      employee_status: cred.employee.status,
      company_credential_type_id: cred.company_credential_type_id,
      credential_type_name: cred.company_credential_type.name,
      owner_party: cred.company_credential_type.owner_party,
      issued_on: cred.issued_on,
      expires_on: cred.expires_on,
      days_until_expiry: cred.days_until_expiry(as_of: today),
      derived_status: derived,
      verified_at: cred.verified_at
    }
  end
end
