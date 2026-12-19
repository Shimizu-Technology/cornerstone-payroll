# frozen_string_literal: true

module EmployeeCredentialActions
  extend ActiveSupport::Concern

  included do
    before_action :load_credential_employee!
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
    state = employee_credential_switch_state
    return head :no_content unless state

    today = PayrollBusinessClock.today
    types = CompanyCredentialType.where(company_id: current_company_id, status: "active").order(:name, :id).to_a
    credentials = EmployeeCredential.where(company_id: current_company_id, employee_id: @credential_employee.id)
      .includes(:company_credential_type, :client_document, :replaced_by_credential)
      .order(Arel.sql("CASE WHEN state = 'active' THEN 0 ELSE 1 END"), created_at: :desc, id: :desc)
      .to_a

    latest_term_id = EmployeeCredentials::Manager.latest_termination_event_id(current_company_id, @credential_employee.id)
    user_ids = credentials.flat_map { |c| [ c.recorded_by_id, c.verified_by_id, c.state_changed_by_id ] }.compact.uniq
    user_names = lookup_display_names(user_ids)

    render json: {
      turned_off_at: state[:turned_off_at],
      active: state[:active],
      guam_today: today.iso8601,
      credential_types: types.map { |type| serialize_credential_type_option(type, active_switch: state[:active]) },
      linkable_documents: linkable_documents_payload,
      credentials: credentials.map do |cred|
        serialize_credential(
          cred,
          today: today,
          active_switch: state[:active],
          user_names: user_names,
          latest_termination_event_id: latest_term_id
        )
      end
    }
  end

  def create
    credential = EmployeeCredentials::Manager.record!(
      employee: @credential_employee,
      actor: current_user,
      attrs: credential_create_params,
      client_audience: client_audience?
    ) { revalidate_credential_write! }

    user_ids = [ credential.recorded_by_id, credential.verified_by_id, credential.state_changed_by_id ].compact.uniq
    user_names = lookup_display_names(user_ids)
    render json: serialize_credential(credential, today: PayrollBusinessClock.today, active_switch: true, user_names: user_names),
      status: :created
  end

  def update
    credential = EmployeeCredential.where(company_id: current_company_id, employee_id: @credential_employee.id).find(params[:id])
    updated = EmployeeCredentials::Manager.update!(
      credential: credential,
      actor: current_user,
      attrs: credential_update_params,
      client_audience: client_audience?
    ) { revalidate_credential_write! }

    user_ids = [ updated.recorded_by_id, updated.verified_by_id, updated.state_changed_by_id ].compact.uniq
    user_names = lookup_display_names(user_ids)
    render json: serialize_credential(updated, today: PayrollBusinessClock.today, active_switch: true, user_names: user_names)
  end

  private

  def load_credential_employee!
    skip_default_audit_log!
    response.headers["Cache-Control"] = "private, no-store"
    @credential_employee = Employee.where(company_id: current_company_id).find(params[:employee_id])
  end

  def employee_credential_switch_state
    return nil if current_company.practice_copy?

    latest = CompanyModuleSwitch.where(company_id: current_company_id, key: [ "hr.credentials", "hr.checklists.client_view" ])
      .select("DISTINCT ON (key) company_module_switches.*")
      .order(:key, id: :desc)
      .index_by(&:key)
    cred_switch = latest["hr.credentials"]
    return nil unless cred_switch
    return nil if client_audience? && !(cred_switch.open? && latest["hr.checklists.client_view"]&.open?)

    { active: cred_switch.open?, turned_off_at: cred_switch.turned_off_at }
  end

  def linkable_documents_payload
    scope = ClientDocumentScanner.usable(ClientDocument.where(company_id: current_company_id).active)
      .where("employee_id IS NULL OR employee_id = ?", @credential_employee.id)
    scope = credential_document_access.scope(scope) if client_audience?
    scope.recent_first.limit(50).filter_map do |doc|
      next unless ClientDocumentScanner.adapter.allowed?(document: doc, purpose: :download)

      { id: doc.id, title: doc.title, file_name: doc.file_name, category: doc.category, scan_status: doc.scan_status }
    end
  end

  def credential_document_access
    @credential_document_access ||= ClientDocumentAccess.new(company: current_company, user: current_user)
  end

  def credential_create_params
    params.permit(
      :company_credential_type_id, :issued_on, :expires_on, :identifier_last4,
      :paper_location, :client_document_id, :replaces_credential_id, :verify, :note, :state_reason
    ).to_h.symbolize_keys
  end

  def credential_update_params
    params.permit(
      :paper_location, :client_document_id, :verify, :note, :state, :state_reason,
      :issued_on, :expires_on, :identifier_last4, :company_credential_type_id, :replaces_credential_id
    ).to_h.symbolize_keys
  end

  def lookup_display_names(user_ids)
    return {} if user_ids.empty?

    scope = User.where(id: user_ids)
    scope = scope.where(role: "client") if client_audience?
    scope.pluck(:id, :name).to_h
  end

  def serialize_credential_type_option(type, active_switch:)
    if client_audience?
      serialize_client_credential_type_option(type, active_switch: active_switch)
    else
      serialize_staff_credential_type_option(type, active_switch: active_switch)
    end
  end

  def serialize_staff_credential_type_option(type, active_switch:)
    {
      id: type.id,
      name: type.name,
      category: type.category,
      owner_party: type.owner_party,
      reminder_days: type.reminder_days,
      renewal_note: type.renewal_note,
      writable: active_switch && !Current.view_as_grant
    }
  end

  def serialize_client_credential_type_option(type, active_switch:)
    status_only = type.owner_party != "client"
    payload = {
      id: type.id,
      name: type.name,
      category: type.category,
      owner_party: type.owner_party,
      reminder_days: type.reminder_days,
      writable: active_switch && !Current.view_as_grant && !current_user.client_viewer? && !status_only
    }
    payload[:renewal_note] = type.renewal_note unless status_only
    payload
  end

  def serialize_credential(cred, today:, active_switch:, user_names:, latest_termination_event_id: nil)
    if client_audience?
      serialize_client_credential(
        cred,
        today: today,
        active_switch: active_switch,
        user_names: user_names,
        latest_termination_event_id: latest_termination_event_id
      )
    else
      serialize_staff_credential(
        cred,
        today: today,
        active_switch: active_switch,
        user_names: user_names,
        latest_termination_event_id: latest_termination_event_id
      )
    end
  end

  def effective_credential_state(cred, today:, latest_termination_event_id:)
    stale = cred.stale_after_termination?(latest_termination_event_id)
    state = stale ? "inactive" : cred.state
    derived = stale ? "inactive" : cred.derived_status(as_of: today)
    reason = stale ? "Employee terminated" : cred.state_reason
    days = state == "active" ? cred.days_until_expiry(as_of: today) : nil
    [ state, derived, reason, days ]
  end

  def serialize_staff_credential(cred, today:, active_switch:, user_names:, latest_termination_event_id:)
    type = cred.company_credential_type
    state, derived, reason, days = effective_credential_state(cred, today: today, latest_termination_event_id: latest_termination_event_id)
    can_write = active_switch && !Current.view_as_grant && %w[active waived].include?(state)

    {
      id: cred.id,
      company_credential_type_id: cred.company_credential_type_id,
      credential_type_name: type.name,
      category: type.category,
      owner_party: type.owner_party,
      renewal_note: type.renewal_note,
      issued_on: cred.issued_on,
      expires_on: cred.expires_on,
      days_until_expiry: days,
      state: state,
      derived_status: derived,
      identifier_last4: cred.identifier_last4,
      verified_at: cred.verified_at,
      verified_by_name: user_names[cred.verified_by_id],
      recorded_by_name: user_names[cred.recorded_by_id],
      replaces_credential_id: cred.replaces_credential_id,
      replaced_by_credential_id: cred.replaced_by_credential&.id,
      status_only: false,
      writable: can_write,
      can_waive: can_write,
      paper_location: cred.paper_location,
      state_reason: reason,
      state_changed_by_name: user_names[cred.state_changed_by_id],
      state_changed_at: cred.state_changed_at,
      note: cred.note,
      client_document: cred.client_document && {
        id: cred.client_document.id,
        title: cred.client_document.title,
        file_name: cred.client_document.file_name,
        scan_status: cred.client_document.scan_status
      }
    }
  end

  def serialize_client_credential(cred, today:, active_switch:, user_names:, latest_termination_event_id:)
    type = cred.company_credential_type
    state, derived, reason, days = effective_credential_state(cred, today: today, latest_termination_event_id: latest_termination_event_id)
    status_only = type.owner_party != "client"

    if status_only
      return {
        id: cred.id,
        company_credential_type_id: cred.company_credential_type_id,
        credential_type_name: type.name,
        category: type.category,
        owner_party: type.owner_party,
        issued_on: cred.issued_on,
        expires_on: cred.expires_on,
        days_until_expiry: days,
        state: state,
        derived_status: derived,
        verified_at: cred.verified_at,
        status_only: true,
        writable: false,
        can_waive: false
      }
    end

    can_write = active_switch && !Current.view_as_grant && !current_user.client_viewer? && %w[active waived].include?(state)
    payload = {
      id: cred.id,
      company_credential_type_id: cred.company_credential_type_id,
      credential_type_name: type.name,
      category: type.category,
      owner_party: type.owner_party,
      renewal_note: type.renewal_note,
      issued_on: cred.issued_on,
      expires_on: cred.expires_on,
      days_until_expiry: days,
      state: state,
      derived_status: derived,
      identifier_last4: cred.identifier_last4,
      verified_at: cred.verified_at,
      verified_by_name: user_names[cred.verified_by_id],
      recorded_by_name: user_names[cred.recorded_by_id],
      replaces_credential_id: cred.replaces_credential_id,
      replaced_by_credential_id: cred.replaced_by_credential&.id,
      status_only: false,
      writable: can_write,
      can_waive: false,
      paper_location: cred.paper_location,
      state_reason: reason,
      state_changed_by_name: user_names[cred.state_changed_by_id],
      state_changed_at: cred.state_changed_at,
      note: cred.note
    }

    doc = cred.client_document
    if doc && credential_document_access.visible?(doc)
      payload[:client_document] = {
        id: doc.id,
        title: doc.title,
        file_name: doc.file_name,
        scan_status: doc.scan_status
      }
    end
    payload
  end
end
