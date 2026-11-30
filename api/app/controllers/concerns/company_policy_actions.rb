# frozen_string_literal: true

module CompanyPolicyActions
  extend ActiveSupport::Concern

  included do
    before_action :prepare_policy_request!
    rescue_from ModuleSwitch::Off, ActiveRecord::RecordNotFound do
      render json: { error: "Policies are unavailable" }, status: :not_found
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
    state = policy_switch_state
    return head :no_content unless state

    policies = CompanyPolicy.where(company_id: current_company_id)
      .includes(:versions)
      .order(Arel.sql("CASE WHEN status = 'active' THEN 0 ELSE 1 END"), :title, :id)
      .to_a
    publisher_ids = policies.flat_map { |policy| policy.versions.map(&:published_by_id) }.uniq
    names = User.where(id: publisher_ids).pluck(:id, :name).to_h
    version_ids = policies.flat_map { |policy| policy.versions.map(&:id) }
    ack_counts = version_ids.any? ? PolicyAcknowledgment.where(company_id: current_company_id, company_policy_version_id: version_ids).group(:company_policy_version_id).count : {}

    render json: {
      turned_off_at: state[:turned_off_at],
      active: state[:active],
      can_manage: can_manage_policies?(state[:active]),
      guam_today: PayrollBusinessClock.today.iso8601,
      policies: policies.map { |policy| serialize_policy(policy, names: names, ack_counts: ack_counts) }
    }
  end

  def show
    state = policy_switch_state
    return head :no_content unless state

    policy = CompanyPolicy.where(company_id: current_company_id).includes(:versions).find(params[:id])
    versions = policy.versions.sort_by(&:version_number).reverse
    selected_version = if params[:version_id].present?
      versions.find { |version| version.id == params[:version_id].to_i } || raise(ActiveRecord::RecordNotFound)
    else
      versions.first
    end

    publisher_ids = versions.map(&:published_by_id)
    acks = selected_version ? PolicyAcknowledgment.where(company_id: current_company_id, company_policy_version_id: selected_version.id).includes(:employee).to_a : []
    ack_by_employee = acks.index_by(&:employee_id)
    names = User.where(id: (publisher_ids + acks.map(&:recorded_by_id)).uniq).pluck(:id, :name).to_h
    ack_counts = versions.any? ? PolicyAcknowledgment.where(company_id: current_company_id, company_policy_version_id: versions.map(&:id)).group(:company_policy_version_id).count : {}

    covered = policy.active? ? HrAudienceRule.employees_scope(current_company_id, policy.audience_rule).order(:last_name, :first_name, :id).to_a : []
    covered_ids = covered.map(&:id).to_set
    extra_acked = acks.map(&:employee).reject { |employee| covered_ids.include?(employee.id) }.sort_by { |e| [ e.last_name.to_s, e.first_name.to_s, e.id ] }
    status_only = client_audience? && policy.owner_party != "client"

    report_rows = (covered + extra_acked).map do |employee|
      ack = ack_by_employee[employee.id]
      row = {
        employee_id: employee.id,
        employee_name: employee.full_name,
        employee_status: employee.status,
        in_current_audience: covered_ids.include?(employee.id),
        status: ack ? "acknowledged" : "pending",
        acknowledged_on: ack&.acknowledged_on,
        method: ack&.method
      }
      if ack && !status_only
        row.merge!(paper_location: ack.paper_location, recorded_by_name: names[ack.recorded_by_id], note: ack.note)
      end
      row
    end

    render json: {
      turned_off_at: state[:turned_off_at],
      active: state[:active],
      can_manage: can_manage_policies?(state[:active]),
      policy: serialize_policy(policy, names: names, ack_counts: ack_counts),
      selected_version_id: selected_version&.id,
      status_only: status_only,
      acknowledgments_report: report_rows
    }
  end

  private

  def prepare_policy_request!
    skip_default_audit_log!
    response.headers["Cache-Control"] = "private, no-store"
  end

  def policy_switch_state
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

  def serialize_policy(policy, names:, ack_counts:)
    covered_count = policy.active? ? HrAudienceRule.employees_scope(current_company_id, policy.audience_rule).count : 0
    versions = policy.versions.sort_by(&:version_number).reverse.map do |version|
      acked = ack_counts.fetch(version.id, 0)
      {
        id: version.id,
        version_number: version.version_number,
        version_label: version.version_label,
        effective_on: version.effective_on,
        summary: version.summary,
        master_copy_location: version.master_copy_location,
        published_at: version.published_at,
        published_by_name: names[version.published_by_id],
        requires_reacknowledgment: version.requires_reacknowledgment,
        acknowledged_count: acked,
        covered_count: covered_count,
        pending_count: [ covered_count - acked, 0 ].max
      }
    end
    {
      id: policy.id,
      title: policy.title,
      owner_party: policy.owner_party,
      audience_rule: policy.audience_rule,
      ack_due_days: policy.ack_due_days,
      status: policy.status,
      archived_at: policy.archived_at,
      latest_version: versions.first,
      versions: versions
    }
  end
end
