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
  # .../wage_determinations/...; staging puts its write prefix in front).
  #
  # - A key that isn't canonical (StagingStoragePolicy.canonical_key?: "a/./b",
  #   "a//b", "/a", a backslash, %-encoding, ?, # or a control character) is
  #   held without a query: a backend may resolve it to a retained object.
  #   So is a trailing slash: File.expand_path drops it.
  # - A canonical key that doesn't mention KEY_PREFIX in any case is never
  #   held, and costs no query. One that does and has an uppercase letter is
  #   held without a query (the app writes these keys in lowercase, and a
  #   case-insensitive filesystem resolves any casing to the same file).
  # - Any other key is checked by certified_payroll_storage_key_held, which
  #   reads every company's rows whatever the caller's tenant scope and holds
  #   a certified key it can't place (an uppercase prefix, no company). An
  #   upload left behind by a failed signing names no row, so its cleanup
  #   still goes ahead.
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
      return false if key.strip.empty?
      return true unless StagingStoragePolicy.canonical_key?(key)
      return false unless key.downcase.include?(KEY_PREFIX)
      return true unless key == key.downcase

      ApplicationRecord.connection.select_value(
        ApplicationRecord.sanitize_sql_array([ "SELECT certified_payroll_storage_key_held(?)", key ])
      ) == true
    end

    def refuse_delete!(storage_key)
      raise Held if held?(storage_key)

      true
    end

    # A prefix delete reaches every key under it. Refused for a prefix that
    # is empty or isn't canonical (one trailing slash allowed), that names
    # KEY_PREFIX in any case (with or without its slash), or whose last
    # segment, without a trailing slash, starts KEY_PREFIX ("cert" and
    # "staging/2026-10-25/cert" reach "certified_payroll/..." keys). Any other
    # prefix deletes key by key through refuse_delete!.
    def refuse_delete_prefix!(prefix)
      value = prefix.to_s
      raise Held unless StagingStoragePolicy.canonical_key?(value, allow_trailing_slash: true)

      downcased = value.downcase
      raise Held if "#{downcased.delete_suffix('/')}/".include?(KEY_PREFIX)
      raise Held if !downcased.end_with?("/") && KEY_PREFIX.start_with?(downcased.split("/").last)

      true
    end
  end
end
