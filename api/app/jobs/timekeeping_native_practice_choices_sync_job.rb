# frozen_string_literal: true

# Refreshes the practice company's client, category and task choices from the
# organization's own Tax Practice clients, service types and tasks once its
# Tax Practice timekeeping master is on (p4.05, TaxPracticeNativeMaster), in
# place of Cornerstone Tax's feed. Queued after a Tax Practice client or
# service catalog change commits (enqueue), by an administrator's refresh,
# and by TimekeepingPracticeChoicesRefreshJob's scheduled run.
#
# Scoped in perform and never nested: the organization and its practice
# company are read in the Payroll system scope, the catalog in an audited Tax
# system scope (NativeFeed), and the choices are written in the practice
# company's scope (Sync, which re-checks the switch, the practice company and
# Phone clock under its locks). Does nothing once the switch is off, for a
# company that isn't the practice company or has Phone clock off. A refresh
# never deletes a choice, so work already recorded keeps its choice.
class TimekeepingNativePracticeChoicesSyncJob < ApplicationJob
  REASON = "Refresh the practice company's choices from Tax Practice"

  self.rls_mode = nil

  queue_as :default

  # Called after a Tax Practice change commits. Returns whether a refresh was
  # queued: never inside TaxServiceCatalogSync.suppressed (the Phase 4
  # historical import), nor while the switch is off.
  def self.enqueue(organization)
    return false if TaxServiceCatalogSync.suppressed?
    return false unless organization.present? && TaxPracticeNativeMaster.enabled?(organization)

    perform_later(organization.id)
    true
  end

  def perform(organization_id)
    organization, company_id = TenantScope.as_system(reason: REASON) do
      found = Organization.find_by(id: organization_id)
      [ found, found && ClientProfitabilitySetting.find_by(organization_id: found.id)&.effective_practice_company&.id ]
    end
    return unless organization&.active? && company_id && TaxPracticeNativeMaster.enabled?(organization)

    payload = Timekeeping::PracticeChoices::NativeFeed.new(organization: organization).fetch
    result = TenantScope.with_company(company_id) do
      company = Company.find_by(id: company_id)
      next unless company

      Timekeeping::PracticeChoices::Sync.new(company: company, source: Timekeeping::PracticeChoices::NATIVE_SOURCE,
                                             client: TimekeepingPracticeChoicesRefreshJob::FetchedFeed.new(payload: payload)).call
    end
    PayrollTelemetry.log(:info, "timekeeping_native_practice_choices_synced", organization_id: organization.id, company_id: company_id,
                         changed: result&.changed)
  rescue ModuleSwitch::Off, Timekeeping::PracticeChoices::NotPracticeCompany, Timekeeping::PracticeChoices::SourceChanged => error
    Rails.logger.info("[PracticeChoices] organization=#{organization_id} native refresh skipped: #{error.class.name.demodulize}")
  end
end
