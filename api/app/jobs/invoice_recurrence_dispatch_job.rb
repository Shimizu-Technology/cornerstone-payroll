# frozen_string_literal: true

# Runs as system: the Firm Operations check reads organization_entitlements,
# an RLS-protected table, for every organization with due recurrences.
class InvoiceRecurrenceDispatchJob < ApplicationJob
  self.rls_mode = :system

  queue_as :default

  def perform
    blocked = PlatformEntitlements::FirmOperations.blocked_organization_ids
    InvoiceRecurrenceGenerator.generate_due!(except_organization_ids: blocked)
  end
end
