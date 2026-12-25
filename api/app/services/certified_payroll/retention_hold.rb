# frozen_string_literal: true

module CertifiedPayroll
  # The retention hold on stored files (docs/certified-payroll/BUILD_PLAN.md
  # CP-1.8a, SPEC.md §6 item 4). A stored object is held while a certified
  # payroll record that names it is still inside its retention period: a signed
  # WH-347 or ink-signed scan (until the report's retention date), or a wage
  # determination PDF, current or replaced (until the project's). Every code
  # path that deletes stored objects asks first: cleanup jobs call held? and
  # skip a held key; the storage adapters call refuse_delete! so any other
  # caller is refused too. spec/lint/retention_hold_lint_spec.rb enforces both.
  #
  # Certified payroll writes every file it keeps under KEY_PREFIX
  # (certified_payroll/company_<id>/signed_reports/... and
  # .../wage_determinations/...; staging puts its write prefix in front). A key
  # without it is never held, and costs no query. Any key with it is checked
  # by certified_payroll_storage_key_held, which reads every company's rows
  # whatever the caller's tenant scope. An upload left behind by a failed
  # signing names no row, so its cleanup still goes ahead.
  module RetentionHold
    KEY_PREFIX = "certified_payroll/"
    MESSAGE = "This file is a certified payroll record under its retention period (29 CFR 5.5(a)(3)) and can't be deleted."

    class Held < StandardError
      def initialize(message = MESSAGE)
        super
      end
    end

    module_function

    def held?(storage_key)
      key = storage_key.to_s
      return false unless key.include?(KEY_PREFIX)

      ApplicationRecord.connection.select_value(
        ApplicationRecord.sanitize_sql_array([ "SELECT certified_payroll_storage_key_held(?)", key ])
      ) == true
    end

    def refuse_delete!(storage_key)
      raise Held if held?(storage_key)

      true
    end
  end
end
