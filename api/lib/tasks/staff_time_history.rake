# frozen_string_literal: true

require "digest"

# Operator task for historical Cornerstone Tax staff time reconciliation (p2.18, #841).
# Dry-run by default; pass APPLY=true and ACTOR_USER_ID=<id> to execute.
module StaffTimeHistoryTask
  module_function

  def database_target
    config = ActiveRecord::Base.connection_db_config.configuration_hash
    [
      config[:database],
      config[:host].presence || ENV["PGHOST"].presence || "local socket",
      config[:port] || ENV["PGPORT"]
    ].compact.join(" ")
  end

  def company!(env: ENV)
    company_id = Timekeeping::StaffTimeHistory.positive_id(env["COMPANY_ID"])
    raise Timekeeping::StaffTimeHistory::ValidationError.new("company_id_required", "Set COMPANY_ID to a valid company id.") unless company_id

    expected_name = env["EXPECTED_COMPANY_NAME"].to_s
    if expected_name.blank?
      raise Timekeeping::StaffTimeHistory::ValidationError.new("expected_company_name_required", "Set EXPECTED_COMPANY_NAME to confirm the target company.")
    end

    company = TenantScope.as_system(reason: "Resolve company for staff time history task") { Company.find_by(id: company_id) }
    unless company
      raise Timekeeping::StaffTimeHistory::NotFoundError.new("company_not_found", "Company #{company_id} not found.")
    end

    if company.name != expected_name
      raise Timekeeping::StaffTimeHistory::ConflictError.new(
        "company_name_mismatch",
        "Company #{company.id} name did not match EXPECTED_COMPANY_NAME.",
        details: { company_id: company.id }
      )
    end

    company
  end

  def expected_count!(env: ENV)
    raw = env["EXPECTED_COUNT"].to_s.strip
    count = raw.match?(/\A[1-9]\d{0,9}\z/) ? raw.to_i : nil
    unless count&.between?(1, Timekeeping::StaffTimeHistory::MAX_INTEGER)
      raise Timekeeping::StaffTimeHistory::ValidationError.new("invalid_expected_count", "Set EXPECTED_COUNT to a positive integer.")
    end

    count
  end

  def reason!(env: ENV)
    reason = Timekeeping::StaffTimeHistory.reason_text(env["REASON"]).gsub(/\A[[:space:]]+|[[:space:]]+\z/, "")
    raise Timekeeping::StaffTimeHistory::ValidationError.new("reason_required", "Set REASON to a plain-English explanation (1-500 chars).") if reason.blank?
    raise Timekeeping::StaffTimeHistory::ValidationError.new("reason_too_long", "Keep REASON under 500 characters.") if reason.length > 500

    reason
  end

  def resolve_actor!(env: ENV)
    actor_id = Timekeeping::StaffTimeHistory.positive_id(env["ACTOR_USER_ID"])
    unless actor_id
      raise Timekeeping::StaffTimeHistory::ValidationError.new("actor_user_id_required", "Set ACTOR_USER_ID to an active firm admin user id when APPLY=true.")
    end

    actor = TenantScope.as_system(reason: "Resolve actor for staff time history task") { User.find_by(id: actor_id) }
    unless actor
      raise Timekeeping::StaffTimeHistory::Error.new(
        "actor_unauthorized",
        "ACTOR_USER_ID must be an active firm admin with access to this company.",
        status: :forbidden
      )
    end

    actor
  end

  # Re-verifies the operator inside the write transaction under the company lock,
  # matching the admin authorization bar (active firm admin with company access).
  def authorizer(actor_id)
    lambda do |locked_company|
      actor = User.lock.find_by(id: actor_id)
      locked_company.company_assignments.where(user_id: actor&.id).lock.load if actor
      unless actor&.active? &&
          StaffRolePolicy.allowed?(actor, :manage_organization) &&
          StaffRolePolicy.allowed?(actor, :manage_client_administration, company: locked_company) &&
          actor.payroll_access_allowed? &&
          actor.can_access_company?(locked_company.id)
        raise Timekeeping::StaffTimeHistory::Error.new(
          "actor_unauthorized",
          "ACTOR_USER_ID must be an active firm admin with access to this company.",
          status: :forbidden
        )
      end

      actor
    end
  end

  def bulk_accept_unassigned(env: ENV, target_io: $stderr)
    # Print and flush DB target from config before any database read or write.
    db_target = database_target
    if target_io
      target_io.puts("Database target: #{db_target}")
      target_io.flush
    end

    company = company!(env: env)
    expected = expected_count!(env: env)
    reason = reason!(env: env)
    apply = env["APPLY"] == "true"
    actor = resolve_actor!(env: env) if apply

    TenantScope.with_company(company.id) do
      Timekeeping::StaffTimeHistory.require_available!(company)

      if apply
        result = Timekeeping::StaffTimeHistory::Disposition
                   .new(company: company, actor: actor, authorize: authorizer(actor.id))
                   .bulk_accept_unassigned!(reason: reason, expected_count: expected)
        {
          apply: true,
          database_target: db_target,
          company_id: company.id,
          actor_user_id: actor.id,
          kind: result[:kind],
          disposition: result[:disposition],
          expected_count: expected,
          resolved_count: result[:resolved_count],
          item_ids_sha256: result[:item_ids_sha256],
          reason_length: reason.length
        }
      else
        ids = TimekeepingHistoryReconciliationItem
                .where(
                  company_id: company.id,
                  source_instance: Timekeeping::StaffTimeHistory::SOURCE,
                  kind: Timekeeping::StaffTimeHistory::Disposition::BULK_ALLOWED_KIND,
                  status: "open"
                )
                .order(:id)
                .pluck(:id)
        {
          apply: false,
          database_target: db_target,
          company_id: company.id,
          kind: Timekeeping::StaffTimeHistory::Disposition::BULK_ALLOWED_KIND,
          disposition: Timekeeping::StaffTimeHistory::Disposition::BULK_ALLOWED_DISPOSITION,
          expected_count: expected,
          actual_count: ids.length,
          count_matches: ids.length == expected,
          first_item_id: ids.first,
          last_item_id: ids.last,
          item_ids_sha256: ids.any? ? Digest::SHA256.hexdigest(ids.join(",")) : nil,
          reason_length: reason.length
        }
      end
    end
  end

  def run
    yield
  rescue Timekeeping::StaffTimeHistory::Error => error
    warn JSON.pretty_generate({ code: error.code, error: error.message }.merge(error.details))
    abort "FAILED: #{error.code}"
  rescue Timekeeping::PracticeChoices::NotPracticeCompany
    abort "FAILED: Tax time history is only available to the organization's practice company."
  rescue ModuleSwitch::Off
    abort "FAILED: the phone clock is switched off for this company."
  end
end

namespace :staff_time_history do
  desc "Dry-run (default) or APPLY=true bulk accept open unassigned_time items: COMPANY_ID EXPECTED_COMPANY_NAME EXPECTED_COUNT REASON [ACTOR_USER_ID APPLY=true]"
  task bulk_accept_unassigned: :environment do
    StaffTimeHistoryTask.run do
      result = StaffTimeHistoryTask.bulk_accept_unassigned(env: ENV)
      puts JSON.pretty_generate(result)
      if !result[:apply] && !result[:count_matches]
        abort "FAILED: unassigned_count_changed (expected #{result[:expected_count]}, found #{result[:actual_count]})"
      end
      unless result[:apply]
        puts "DRY RUN ONLY. Re-run with APPLY=true and ACTOR_USER_ID=<id> after verifying the preview."
      end
    end
  end
end
