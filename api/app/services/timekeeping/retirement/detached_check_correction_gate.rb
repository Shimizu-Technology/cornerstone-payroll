# frozen_string_literal: true

module Timekeeping
  module Retirement
    # The dark gate for check corrections on legacy AIRE paychecks while the
    # prior timekeeping service is detached (p5.04, #901). Both must hold:
    # - RETIREMENT_DETACHED_CHECK_CORRECTIONS_ENABLED is "true" (trimmed, any
    #   case); and
    # - the company is a demo company, or this is not a production build, or
    #   it is a validated DEPLOYMENT_ENV=rehearsal production build.
    # No real company in production can turn it on. With the flag off, every
    # check entry point runs exactly as before.
    module DetachedCheckCorrectionGate
      FLAG = "RETIREMENT_DETACHED_CHECK_CORRECTIONS_ENABLED"
      # Voiding a whole payroll needs the same authority (pay_periods#void).
      AUTHORITY = :break_glass

      class Refused < StandardError; end

      module_function

      # The flag alone, read first so a disabled gate costs no query.
      def flag_on?(env = ENV)
        env[FLAG].to_s.strip.casecmp?("true")
      end

      def enabled_for?(company, env: ENV)
        flag_on?(env) && eligible_scope?(company, env: env)
      end

      # Where detached corrections could ever have run, flag aside: a demo
      # company, a non-production build or a validated rehearsal. Never a
      # live real company in production.
      def eligible_scope?(company, env: ENV)
        return false unless company

        company.demo? || !Rails.env.production? || validated_rehearsal?(env)
      end

      def validated_rehearsal?(env = ENV)
        return false unless Rails.env.production? && env["DEPLOYMENT_ENV"].to_s == "rehearsal"

        require Rails.root.join("lib/rehearsal_deployment")
        RehearsalDeployment.validate!(env: env)
      rescue StandardError
        false
      end

      # The gate and the actor's Payroll authority, read fresh (never from a
      # memoized user): whole-payroll authority, an active payroll login in
      # the company's organization, and access to this company.
      def authorize!(company, actor)
        raise Refused, "Detached check corrections are not available for this company" unless enabled_for?(company)

        user = actor && User.uncached { User.find_by(id: actor.id) }
        allowed = user && StaffRolePolicy.allowed?(user, AUTHORITY) && user.payroll_access_allowed?(deactivate_closed_practice: false) &&
          user.organization_id == company.organization_id && user.accessible_company_ids.include?(company.id)
        raise Refused, "Detached check corrections need payroll admin authority for this company" unless allowed

        user
      end
    end
  end
end
