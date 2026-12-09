# frozen_string_literal: true

module PlatformEntitlements
  # Firm Operations (org.firm_ops) governs the firm's finance surfaces, which
  # have no operational switch of their own: invoicing, finance books and
  # keys, expenses, general transmittals, and client profitability. When an
  # organization is enforced without the module, every write to those
  # surfaces and the five background jobs that act on them stop, while reads
  # keep working so historical records stay available. Advisory and
  # legacy (no-row) organizations are never affected.
  module FirmOperations
    MODULE_KEY = "org.firm_ops"
    ERROR_CODE = "module_not_entitled"
    ERROR_MESSAGE = "Firm Operations is not in this organization's plan. Existing records stay readable, " \
                    "but changes are turned off until a platform admin adds Firm Operations."

    # Controllers outside the finance_request? prefixes that Firm Operations also owns.
    CONTROLLER_PATHS = %w[
      api/v1/admin/general_transmittals
      api/v1/admin/client_profitability
      api/v1/finance/access
    ].freeze
    FINANCE_CONTROLLER_PREFIXES = %w[api/v1/admin/invoice api/v1/admin/expense api/v1/admin/finance_].freeze

    # POST actions reviewed as read-only: each renders an existing record or a
    # sample and writes nothing, so it stays available like a GET.
    READ_ONLY_ACTIONS = {
      "api/v1/admin/invoices" => %w[preview_pdf],
      "api/v1/admin/invoice_billing_profiles" => %w[sample_pdf],
      "api/v1/admin/general_transmittals" => %w[preview_pdf]
    }.freeze

    class << self
      def controller?(controller_path)
        controller_path.start_with?(*FINANCE_CONTROLLER_PREFIXES) || CONTROLLER_PATHS.include?(controller_path)
      end

      def read_request?(controller_path:, action_name:, request_method:)
        request_method.in?(%w[GET HEAD]) || READ_ONLY_ACTIONS.fetch(controller_path, []).include?(action_name)
      end

      def permits?(organization)
        PlatformEntitlements.for_organization(organization).permits?(MODULE_KEY)
      end

      # Organizations whose current entitlement is enforced without Firm
      # Operations. Background jobs skip their work.
      def blocked_organization_ids
        OrganizationEntitlement.current.where(enforcement_mode: ENFORCED)
                               .reject { |record| record.module_keys.include?(MODULE_KEY) }
                               .map(&:organization_id)
      end

      def refusal
        { error: ERROR_MESSAGE, code: ERROR_CODE, module_key: MODULE_KEY }
      end
    end
  end
end
