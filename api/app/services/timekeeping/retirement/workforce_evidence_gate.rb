# frozen_string_literal: true

module Timekeeping
  module Retirement
    # Dark gate for the retained workforce evidence archive (p5.01, #897). It
    # opens only when WORKFORCE_EVIDENCE_ARCHIVE_ENABLED is exactly "true" and
    # the company is contained: a demo company, or any company in a
    # non-production environment or a validated DEPLOYMENT_ENV=rehearsal
    # production build (StatementSupportVerifier's rule). Every other company,
    # and every practice copy, sees nothing. Switching it on for a real
    # company in production is a separate, named change.
    module WorkforceEvidenceGate
      FLAG = "WORKFORCE_EVIDENCE_ARCHIVE_ENABLED"
      Isolation = Cutover::LegacyContinuityGuard::Isolation

      module_function

      def enabled?(company, env: ENV)
        return false unless flag_on?(env)
        return false unless company.present? && !company.practice_copy? && company.organization&.active?

        company.demo? || containment_problem(env).nil?
      end

      def flag_on?(env = ENV)
        env[FLAG].to_s == "true"
      end

      # Isolation's own rules, narrowed: a production build is contained only
      # as a validated isolated rehearsal, never as staging or local.
      def containment_problem(env = ENV)
        problem = Isolation.containment_problem(env)
        return problem if problem
        return "isolated_rehearsal_required" if Rails.env.production? && env["DEPLOYMENT_ENV"].to_s != "rehearsal"

        nil
      end
    end
  end
end
