# frozen_string_literal: true

require "json"

# Operator output is an allowlist: ids, counts, booleans, fixed values and
# issue codes. Names, legal names, invoice numbers and exception text never
# reach stdout or stderr.
module DemoOrgCompanyTransferTask
  TASK = "operations:demo_org:transfer_company"
  POSITIVE_INTEGER = /\A[1-9][0-9]*\z/
  COUNT_KEYS = %i[
    payroll_periods employee_count selected_invoice_count company_invoice_count assistant_sessions_to_unlink
    home_users_to_move staff_home_users_to_rehome assignments_to_remove company_entitlement_versions_to_move
    firm_default_versions_to_copy checklist_overrides_to_remove portal_notification_events_to_move
  ].freeze
  VALUE_KEYS = %i[destination_mode destination_enforcement_mode destination_primary_company firm_defaults
                  reverse_transfer_possible switches_kept_open].freeze

  class InvalidInput < StandardError; end

  module_function

  def id!(name, required: true)
    raw = ENV.fetch(name, nil)
    return nil if raw.nil? && !required
    raise InvalidInput, name unless raw&.match?(POSITIVE_INTEGER)

    Integer(raw, 10)
  end

  # Unset or "true" previews; only the exact string "false" applies.
  def dry_run!
    case ENV.fetch("DRY_RUN", nil)
    when nil, "true" then true
    when "false" then false
    else raise InvalidInput, "DRY_RUN"
    end
  end

  def summary(preview, status:)
    capacity = preview.fetch(:destination_client_capacity, {})
    {
      task: TASK, status: status,
      company_id: preview.dig(:company, :id),
      source_organization_id: preview.dig(:source_organization, :id),
      destination_organization_id: preview.dig(:destination_organization, :id),
      destination_demo: preview.dig(:destination_organization, :demo),
      destination_status: preview.dig(:destination_organization, :status),
      destination_live_client_count: capacity[:count],
      destination_client_limit: capacity[:limit],
      blocker_codes: preview.fetch(:blockers).flat_map { |message| OrganizationCompanyTransfer.issue_codes(message) }.uniq,
      warning_codes: preview.fetch(:warnings, []).flat_map { |message| OrganizationCompanyTransfer.issue_codes(message) }.uniq
    }.merge(preview.slice(*COUNT_KEYS, *VALUE_KEYS))
  end

  def fail!(code, detail = {})
    begin
      warn JSON.generate({ task: TASK, status: "failed", error: code }.merge(detail))
    rescue StandardError
      nil
    end
    exit 1
  end
end

namespace :operations do
  namespace :demo_org do
    desc "Preview (default) or move a demo company into an existing active demo organization " \
         "(COMPANY_ID, DESTINATION_ORGANIZATION_ID, ACTOR_ID; DRY_RUN=false and EXPECTED_SOURCE_ORGANIZATION_ID to apply). " \
         "Exits non-zero when blocked. See docs/runbooks/DEMO_ORG_COMPANY_TRANSFER.md"
    task transfer_company: :environment do
      task_helper = DemoOrgCompanyTransferTask
      begin
        begin
          dry_run = task_helper.dry_run!
          company_id = task_helper.id!("COMPANY_ID")
          destination_id = task_helper.id!("DESTINATION_ORGANIZATION_ID")
          actor_id = task_helper.id!("ACTOR_ID")
          expected_source_id = task_helper.id!("EXPECTED_SOURCE_ORGANIZATION_ID", required: !dry_run)
        rescue task_helper::InvalidInput => e
          task_helper.fail!("invalid_input", input: e.message)
        end

        result = TenantScope.as_system(reason: "Demo organization company transfer") do
          actor = User.find_by(id: actor_id)
          next [ :fail, "actor_not_active_super_admin" ] unless actor&.super_admin? && actor.active?

          company = Company.find_by(id: company_id)
          destination = Organization.find_by(id: destination_id)
          next [ :fail, "not_found" ] unless company && destination

          transfer = OrganizationCompanyTransfer.new(company: company, destination_organization: destination)
          preview = transfer.preview
          next [ :blocked, task_helper.summary(preview, status: "blocked") ] if preview.fetch(:blockers).any?
          next [ :ok, task_helper.summary(preview, status: "ready") ] if dry_run

          Current.set(user: actor) do
            transfer.transfer!(expected_source_organization_id: expected_source_id, actor: actor)
          end
          [ :ok, task_helper.summary(preview, status: "transferred") ]
        rescue OrganizationCompanyTransfer::Conflict => e
          [ :fail, "conflict", { issue_codes: OrganizationCompanyTransfer.issue_codes(e.message) } ]
        rescue ActiveRecord::RecordInvalid
          [ :fail, "record_invalid" ]
        end

        outcome, payload, detail = result
        case outcome
        when :ok then puts JSON.generate(payload)
        when :blocked
          puts JSON.generate(payload)
          task_helper.fail!("blocked", blocker_codes: payload.fetch(:blocker_codes))
        else task_helper.fail!(payload, detail || {})
        end
      rescue StandardError => e
        task_helper.fail!("unexpected_error", error_class: e.class.name)
      end
    end
  end
end
