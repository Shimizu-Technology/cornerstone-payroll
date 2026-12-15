# frozen_string_literal: true

module Timekeeping
  # Records or revokes the dated ownership that lets a company pay reviewed
  # native time through a payable run (p2.11). Off by default: without an
  # active authorization covering a pay period, Payroll time stays
  # preview-only. A live demo company with the phone clock on, or an active
  # real company running live payroll opted into Phone clock + Cutoff notices
  # (Timekeeping::RealCompanyRollout) whose period ownership fence (when
  # deployed) is native_active, can be authorized.
  class NativePayOwnership
    class Error < StandardError; end

    SWITCH_KEY = Timekeeping::ShiftReview::SWITCH_KEY

    def initialize(actor:)
      @actor = actor
    end

    def authorize!(company:, expected_company_name:, starts_on:, reason:, ends_on: nil)
      Current.prevent_view_as_side_effects!
      starts_on = parse_date!(starts_on, "start date")
      ends_on = parse_date!(ends_on, "end date") if ends_on.present?
      raise Error, "The end date must be on or after the start date." if ends_on && ends_on < starts_on

      authorization = nil
      ModuleSwitch.with_open_locks(company, [ SWITCH_KEY ]) do |locked|
        locked_company = locked.fetch(:company)
        verify_company!(locked_company, expected_company_name)
        verify_opt_in!(locked_company)
        raise Error, "Turn on the phone clock for #{locked_company.name} first." unless locked.fetch(:activations).key?(SWITCH_KEY)
        verify_actor!(locked_company)

        # A real company's cutoff switch, FOR SHARE after the phone clock.
        Timekeeping::RealCompanyRollout.with_opt_in!(locked_company) do
          if (problem = Timekeeping::NativePayApply.fence_problem(locked_company, lock: "FOR SHARE", starts_on: starts_on))
            raise Error, problem.last
          end

          authorization = NativeTimePayAuthorization.create!(
            company: locked_company, starts_on: starts_on, ends_on: ends_on, reason: reason.to_s.strip,
            authorized_by: @actor, authorized_at: Time.current
          )
          AuditLog.record!(user: @actor, company_id: locked_company.id, organization_id: locked_company.organization_id,
            action: "payroll_time.authorize", event_category: "payroll",
            record_type: "NativeTimePayAuthorization", record_id: authorization.id, subject_name: locked_company.name,
            metadata: { starts_on: starts_on.iso8601, ends_on: ends_on&.iso8601, reason: authorization.reason })
        end
      end
      authorization
    rescue ActiveRecord::StatementInvalid => e
      raise Error, "Payroll time is already authorized for some of those dates. Revoke that authorization first." if overlap?(e)

      raise
    rescue ActiveRecord::RecordInvalid => e
      raise Error, e.record.errors.full_messages.join(", ")
    end

    def revoke!(authorization_id:, reason:)
      Current.prevent_view_as_side_effects!
      authorization = NativeTimePayAuthorization.find(authorization_id)
      ModuleSwitch.with_open_locks(authorization.company, []) do |locked|
        locked_company = locked.fetch(:company)
        verify_actor!(locked_company)
        authorization = NativeTimePayAuthorization.lock.find(authorization.id)
        raise Error, "This authorization was already revoked." if authorization.revoked_at

        text = reason.to_s.strip
        raise Error, "Give a reason of at least 10 characters." if text.length < 10

        authorization.update!(revoked_at: Time.current, revoked_by: @actor, revoke_reason: text)
        AuditLog.record!(user: @actor, company_id: locked_company.id, organization_id: locked_company.organization_id,
          action: "payroll_time.revoke_authorization", event_category: "payroll",
          record_type: "NativeTimePayAuthorization", record_id: authorization.id, subject_name: locked_company.name,
          metadata: { starts_on: authorization.starts_on.iso8601, ends_on: authorization.ends_on&.iso8601, reason: text })
      end
      authorization
    end

    private

    def verify_company!(company, expected_name)
      unless company.name == expected_name.to_s
        raise Error, "Company ##{company.id} is #{company.name.inspect}, not #{expected_name.to_s.inspect}."
      end
      return unless company.practice_copy? || !company.active? || !company.operating? ||
        company.payroll_environment != "live" || company.test_workspace_archived_at.present?

      raise Error, "Payroll time can pay workers only at an active company that runs live payroll."
    end

    def verify_opt_in!(company)
      return if Timekeeping::RealCompanyRollout.opted_in?(company)

      raise Error, "Turn on cutoff notices for #{company.name} before Payroll time can pay its workers."
    end

    def verify_actor!(company)
      actor = User.lock("FOR SHARE").find_by(id: @actor&.id)
      allowed = actor&.active? && actor.payroll_access_allowed? &&
        (actor.super_admin? || (actor.org_admin? && actor.organization_id == company.organization_id))
      raise Error, "Only a platform or organization admin can change Payroll time pay authorization." unless allowed
    end

    def parse_date!(value, label)
      Date.iso8601(value.to_s)
    rescue Date::Error
      raise Error, "Enter the #{label} as YYYY-MM-DD."
    end

    def overlap?(error)
      error.cause.is_a?(PG::ExclusionViolation) || error.message.include?("native_time_pay_authorizations_no_overlap")
    end
  end
end
