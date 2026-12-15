# frozen_string_literal: true

# Scheduled clock handoff readiness gate & rehearsal CLI (p3.17, #890).
# Safe to exercise on demo company Harbor Finch (#14) with rehearsal_only=true
# and disburses_money=false.
module TimekeepingHandoffTask
  module_function

  def company!
    abort "Set COMPANY_ID" if ENV["COMPANY_ID"].blank?

    company = TenantScope.as_system(reason: "Resolve company for clock handoff rehearsal task") do
      Company.find_by(id: ENV["COMPANY_ID"])
    end
    abort "Company #{ENV['COMPANY_ID']} not found" unless company
    if ENV["EXPECTED_COMPANY_NAME"].present? && ENV["EXPECTED_COMPANY_NAME"] != company.name
      abort "Company #{company.id} is #{company.name.inspect}, not #{ENV['EXPECTED_COMPANY_NAME'].inspect}"
    end
    unless Timekeeping::HandoffRehearsal.enabled?(company)
      abort "FAILED: company #{company.id} must be a demo company with timekeeping.phone_clock and timekeeping.cutoff_controls ON."
    end

    company
  end

  def authorizer
    abort "Set ACTOR_USER_ID" if ENV["ACTOR_USER_ID"].blank?

    actor_id = ENV.fetch("ACTOR_USER_ID")
    lambda do |locked_company|
      actor = User.lock.find_by(id: actor_id)
      unless actor && StaffRolePolicy.allowed?(actor, :manage_period_ownership_fence) &&
          actor.payroll_access_allowed? && actor.can_access_company?(locked_company.id)
        raise Timekeeping::HandoffRehearsal::Error.new(
          "actor_unauthorized",
          "ACTOR_USER_ID must be an active firm admin with access to this company.",
          status: :forbidden
        )
      end
      actor
    end
  end

  def run
    yield
  rescue Timekeeping::HandoffRehearsal::Error, Timekeeping::PeriodOwnershipFence::Error => error
    warn JSON.pretty_generate({ code: error.code, error: error.message }.merge(error.details))
    abort "FAILED: #{error.code}"
  rescue ModuleSwitch::Off
    abort "FAILED: timekeeping switches are off for this company."
  end
end

namespace :timekeeping_handoff do
  desc "Read-only clock handoff readiness check: COMPANY_ID NATIVE_EFFECTIVE_ON"
  task readiness: :environment do
    company = TimekeepingHandoffTask.company!
    abort "Set NATIVE_EFFECTIVE_ON (YYYY-MM-DD)" if ENV["NATIVE_EFFECTIVE_ON"].blank?

    TimekeepingHandoffTask.run do
      evaluation = TenantScope.with_company(company.id) do
        Timekeeping::HandoffRehearsal::Runner.new(company: company, authorize: ->(_) { nil })
          .readiness(native_effective_on: ENV.fetch("NATIVE_EFFECTIVE_ON"))
      end
      puts JSON.pretty_generate(Timekeeping::HandoffRehearsal::Presenter.evaluation(evaluation))
      abort "BLOCKED: #{evaluation.blocking_codes.join(', ')}" if evaluation.blocked?
    end
  end

  desc "Evaluate and persist immutable readiness gate receipt: COMPANY_ID NATIVE_EFFECTIVE_ON ACTOR_USER_ID REASON [REQUEST_ID]"
  task evaluate: :environment do
    company = TimekeepingHandoffTask.company!
    abort "Set NATIVE_EFFECTIVE_ON (YYYY-MM-DD)" if ENV["NATIVE_EFFECTIVE_ON"].blank?
    abort "Set REASON" if ENV["REASON"].blank?

    TimekeepingHandoffTask.run do
      result = TenantScope.with_company(company.id) do
        Timekeeping::HandoffRehearsal::Runner.new(company: company, authorize: TimekeepingHandoffTask.authorizer)
          .evaluate!(
            request_id: ENV["REQUEST_ID"].presence || SecureRandom.uuid,
            native_effective_on: ENV.fetch("NATIVE_EFFECTIVE_ON"),
            reason: ENV.fetch("REASON"),
            mode: ENV.fetch("MODE", "readiness_check")
          )
      end
      rehearsal = TenantScope.with_company(company.id) do
        TimekeepingHandoffRehearsal.includes(:items).find(result.rehearsal.id)
      end
      puts JSON.pretty_generate(Timekeeping::HandoffRehearsal::Presenter.show(rehearsal))
      abort "BLOCKED: #{rehearsal.blocking_codes.join(', ')}" if rehearsal.blocked?
    end
  end

  desc "Run repeatable end-to-end clock handoff rehearsal (rehearsal_only=true, disburses_money=false): COMPANY_ID NATIVE_EFFECTIVE_ON ACTOR_USER_ID REASON [INCLUDE_ROLLBACK=true] [REQUEST_ID]"
  task rehearse: :environment do
    company = TimekeepingHandoffTask.company!
    abort "Set NATIVE_EFFECTIVE_ON (YYYY-MM-DD)" if ENV["NATIVE_EFFECTIVE_ON"].blank?
    abort "Set REASON" if ENV["REASON"].blank?
    include_rollback = ENV.fetch("INCLUDE_ROLLBACK", "true") != "false"

    TimekeepingHandoffTask.run do
      result = TenantScope.with_company(company.id) do
        Timekeeping::HandoffRehearsal::Runner.new(company: company, authorize: TimekeepingHandoffTask.authorizer)
          .run_end_to_end_rehearsal!(
            request_id: ENV["REQUEST_ID"].presence || SecureRandom.uuid,
            native_effective_on: ENV.fetch("NATIVE_EFFECTIVE_ON"),
            reason: ENV.fetch("REASON"),
            include_rollback: include_rollback
          )
      end
      rehearsal = TenantScope.with_company(company.id) do
        TimekeepingHandoffRehearsal.includes(:items).find(result.rehearsal.id)
      end
      puts JSON.pretty_generate(
        rehearsal: Timekeeping::HandoffRehearsal::Presenter.show(rehearsal),
        phases: result.phases,
        drill_passed: result.drill_passed,
        disburses_money: false
      )
      abort "Clock handoff drill incomplete. Review the phase results." unless result.drill_passed
    end
  end
end
