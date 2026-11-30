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
    publisher_ids = client_audience? ? [] : policies.flat_map { |policy| policy.versions.map(&:published_by_id) }.uniq
    names = publisher_ids.any? ? User.where(id: publisher_ids).pluck(:id, :name).to_h : {}
    version_ids = policies.flat_map { |policy| policy.versions.map(&:id) }
    acks_by_version = load_acked_employee_ids_by_version(version_ids)

    render json: {
      turned_off_at: state[:turned_off_at],
      active: state[:active],
      never_activated: state[:never_activated],
      can_manage: can_manage_policies?(state),
      guam_today: PayrollBusinessClock.today.iso8601,
      policies: policies.map { |policy| serialize_policy(policy, names: names, acks_by_version: acks_by_version) }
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

    satisfying_ids = selected_version ? policy.satisfying_version_ids_for(selected_version) : []
    acks = if satisfying_ids.any?
      PolicyAcknowledgment.where(company_id: current_company_id, company_policy_version_id: satisfying_ids)
        .includes(:employee, :company_policy_version)
        .to_a
    else
      []
    end
    ack_by_employee = acks.group_by(&:employee_id).transform_values do |rows|
      rows.max_by { |ack| [ ack.company_policy_version.version_number, ack.id ] }
    end

    names = lookup_policy_names(versions: versions, acks: ack_by_employee.values)
    acks_by_version = load_acked_employee_ids_by_version(versions.map(&:id))

    covered = policy.active? ? HrAudienceRule.employees_scope(current_company_id, policy.audience_rule).order(:last_name, :first_name, :id).to_a : []
    covered_ids = covered.map(&:id).to_set
    extra_acked = ack_by_employee.values.map(&:employee).reject { |employee| covered_ids.include?(employee.id) }
      .sort_by { |e| [ e.last_name.to_s, e.first_name.to_s, e.id ] }
    status_only = client_audience? && policy.owner_party != "client"

    report_rows = (covered + extra_acked).map do |employee|
      ack = ack_by_employee[employee.id]
      serialize_report_row(
        employee: employee,
        ack: ack,
        in_current_audience: covered_ids.include?(employee.id),
        status_only: status_only,
        names: names
      )
    end

    render json: {
      turned_off_at: state[:turned_off_at],
      active: state[:active],
      never_activated: state[:never_activated],
      can_manage: can_manage_policies?(state),
      policy: serialize_policy(policy, names: names, acks_by_version: acks_by_version),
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
    if client_audience?
      return nil unless policies_switch&.open? && latest["hr.checklists.client_view"]&.open?
    end

    { active: policies_switch&.open? == true, turned_off_at: policies_switch&.turned_off_at, never_activated: policies_switch.nil? }
  end

  def load_acked_employee_ids_by_version(version_ids)
    return {} if version_ids.empty?

    grouped = Hash.new { |hash, key| hash[key] = [] }
    PolicyAcknowledgment.where(company_id: current_company_id, company_policy_version_id: version_ids)
      .pluck(:company_policy_version_id, :employee_id)
      .each { |version_id, employee_id| grouped[version_id] << employee_id }
    grouped
  end

  def lookup_policy_names(versions:, acks:)
    if client_audience?
      recorder_ids = acks.map(&:recorded_by_id).compact.uniq
      return {} if recorder_ids.empty?

      User.where(id: recorder_ids, role: "client").pluck(:id, :name).to_h
    else
      ids = (versions.map(&:published_by_id) + acks.map(&:recorded_by_id)).compact.uniq
      return {} if ids.empty?

      User.where(id: ids).pluck(:id, :name).to_h
    end
  end

  def version_compliance_counts(policy, version, covered_ids:, acks_by_version:)
    satisfying_ids = policy.satisfying_version_ids_for(version)
    acked_ids = satisfying_ids.flat_map { |vid| acks_by_version.fetch(vid, []) }.uniq
    covered_count = covered_ids.size
    acked_count = covered_count.positive? ? (acked_ids & covered_ids).size : acked_ids.size
    [ acked_count, covered_count, [ covered_count - acked_count, 0 ].max ]
  end

  def serialize_policy(policy, names:, acks_by_version: nil, ack_counts: nil)
    if client_audience?
      serialize_client_policy(policy, acks_by_version: acks_by_version)
    else
      serialize_staff_policy(policy, names: names, acks_by_version: acks_by_version, ack_counts: ack_counts)
    end
  end

  def serialize_staff_policy(policy, names:, acks_by_version: nil, ack_counts: nil)
    covered_ids = policy.active? ? HrAudienceRule.employees_scope(current_company_id, policy.audience_rule).pluck(:id) : []
    versions = policy.versions.sort_by(&:version_number).reverse.map do |version|
      acked, covered_count, pending_count = if acks_by_version
        version_compliance_counts(policy, version, covered_ids: covered_ids, acks_by_version: acks_by_version)
      else
        count = (ack_counts || {}).fetch(version.id, 0)
        [ count, covered_ids.size, [ covered_ids.size - count, 0 ].max ]
      end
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
        pending_count: pending_count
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
      status_only: false,
      latest_version: versions.first,
      versions: versions
    }
  end

  def serialize_client_policy(policy, acks_by_version:)
    status_only = policy.owner_party != "client"
    covered_ids = policy.active? ? HrAudienceRule.employees_scope(current_company_id, policy.audience_rule).pluck(:id) : []
    versions = policy.versions.sort_by(&:version_number).reverse.map do |version|
      acked, covered_count, pending_count = version_compliance_counts(
        policy, version, covered_ids: covered_ids, acks_by_version: acks_by_version || {}
      )
      payload = {
        id: version.id,
        version_number: version.version_number,
        version_label: version.version_label,
        effective_on: version.effective_on,
        published_at: version.published_at,
        requires_reacknowledgment: version.requires_reacknowledgment,
        acknowledged_count: acked,
        covered_count: covered_count,
        pending_count: pending_count
      }
      unless status_only
        payload[:summary] = version.summary
        payload[:master_copy_location] = version.master_copy_location
      end
      payload
    end
    {
      id: policy.id,
      title: policy.title,
      owner_party: policy.owner_party,
      audience_rule: policy.audience_rule,
      ack_due_days: policy.ack_due_days,
      status: policy.status,
      archived_at: policy.archived_at,
      status_only: status_only,
      latest_version: versions.first,
      versions: versions
    }
  end

  def serialize_report_row(employee:, ack:, in_current_audience:, status_only:, names:)
    row = {
      employee_id: employee.id,
      employee_name: employee.full_name,
      employee_status: employee.status,
      in_current_audience: in_current_audience,
      status: ack ? "acknowledged" : "pending",
      acknowledged_on: ack&.acknowledged_on,
      method: ack&.method
    }
    if ack && !status_only
      row[:paper_location] = ack.paper_location
      row[:note] = ack.note
      row[:recorded_by_name] = names[ack.recorded_by_id] if !client_audience? || names.key?(ack.recorded_by_id)
    end
    row
  end
end
