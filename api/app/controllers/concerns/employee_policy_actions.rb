# frozen_string_literal: true

module EmployeePolicyActions
  extend ActiveSupport::Concern

  included do
    before_action :load_policy_employee!
    rescue_from ModuleSwitch::Off, ActiveRecord::RecordNotFound do
      render json: { error: "Policy or acknowledgment unavailable" }, status: :not_found
    end
    rescue_from CompanyPolicies::Manager::Forbidden do |error|
      render json: { error: error.message }, status: :forbidden
    end
    rescue_from CompanyPolicies::Manager::Conflict do |error|
      render json: { error: error.message }, status: :conflict
    end
    rescue_from CompanyPolicies::Manager::Invalid do |error|
      render json: { error: error.message }, status: :unprocessable_entity
    end
  end

  def index
    state = employee_policy_switch_state
    return head :no_content unless state

    policies = CompanyPolicy.where(company_id: current_company_id).includes(:versions).order(:title, :id).to_a
    acks = PolicyAcknowledgment.where(company_id: current_company_id, employee_id: @policy_employee.id)
      .includes(:company_policy_version)
      .order(acknowledged_on: :desc, id: :desc)
      .to_a
    acks_by_policy = acks.group_by { |ack| ack.company_policy_version.company_policy_id }
    recorder_names = User.where(id: acks.map(&:recorded_by_id).uniq).pluck(:id, :name).to_h

    relevant = policies.select do |policy|
      (policy.active? && HrAudienceRule.matches?(@policy_employee, policy.audience_rule)) ||
        acks_by_policy.key?(policy.id)
    end

    render json: {
      turned_off_at: state[:turned_off_at],
      active: state[:active],
      guam_today: PayrollBusinessClock.today.iso8601,
      policies: relevant.map do |policy|
        latest = policy.latest_version
        policy_acks = acks_by_policy.fetch(policy.id, [])
        current_ack = latest && policy_acks.find { |ack| ack.company_policy_version_id == latest.id }
        if !current_ack && latest && !latest.requires_reacknowledgment?
          current_ack = policy_acks.first
        end
        status_only = client_audience? && policy.owner_party != "client"
        writable = state[:active] && policy.active? && latest.present? && current_ack.nil? &&
          !Current.view_as_grant && (!client_audience? || (!current_user.client_viewer? && !status_only))

        {
          id: policy.id,
          title: policy.title,
          owner_party: policy.owner_party,
          status: policy.status,
          status_only: status_only,
          writable: writable,
          latest_version: latest && {
            id: latest.id,
            version_number: latest.version_number,
            version_label: latest.version_label,
            effective_on: latest.effective_on,
            summary: latest.summary,
            master_copy_location: latest.master_copy_location,
            published_at: latest.published_at,
            requires_reacknowledgment: latest.requires_reacknowledgment
          },
          current_acknowledgment: serialize_acknowledgment(current_ack, recorder_names: recorder_names, status_only: status_only),
          acknowledgments: policy_acks.map { |ack| serialize_acknowledgment(ack, recorder_names: recorder_names, status_only: status_only) }
        }
      end
    }
  end

  def create_acknowledgment
    ack = CompanyPolicies::Manager.record_acknowledgment!(
      employee: @policy_employee,
      actor: current_user,
      version_id: params[:company_policy_version_id],
      acknowledged_on: params[:acknowledged_on],
      paper_location: params[:paper_location],
      note: params[:note],
      client_audience: client_audience?
    ) { revalidate_policy_write! }

    render json: serialize_acknowledgment(ack, recorder_names: { current_user.id => current_user.name }, status_only: false),
      status: :created
  end

  private

  def load_policy_employee!
    skip_default_audit_log!
    response.headers["Cache-Control"] = "private, no-store"
    @policy_employee = Employee.where(company_id: current_company_id).find(params[:employee_id])
  end

  def employee_policy_switch_state
    return nil if current_company.practice_copy?

    latest = CompanyModuleSwitch.where(company_id: current_company_id, key: [ "hr.policies", "hr.checklists.client_view" ])
      .select("DISTINCT ON (key) company_module_switches.*")
      .order(:key, id: :desc)
      .index_by(&:key)
    policies_switch = latest["hr.policies"]
    return nil unless policies_switch
    return nil if client_audience? && !(policies_switch.open? && latest["hr.checklists.client_view"]&.open?)

    { active: policies_switch.open?, turned_off_at: policies_switch.turned_off_at }
  end

  def serialize_acknowledgment(ack, recorder_names:, status_only:)
    return nil unless ack

    payload = {
      id: ack.id,
      company_policy_version_id: ack.company_policy_version_id,
      version_label: ack.company_policy_version.version_label,
      method: ack.method,
      acknowledged_on: ack.acknowledged_on
    }
    unless status_only
      payload.merge!(
        paper_location: ack.paper_location,
        recorded_by_name: recorder_names[ack.recorded_by_id],
        note: ack.note
      )
    end
    payload
  end
end
