# frozen_string_literal: true

# Refreshes the client, category and task choices Cornerstone Tax maintains
# (Timekeeping::PracticeChoices::Sync) for the practice company that has
# refreshed once and still has Phone clock on, so nothing syncs for a company
# until an administrator has chosen to, and no other company ever gets Tax's
# client list. No-op until Cornerstone Tax is connected. An administrator's
# refresh button runs the same sync on demand.
#
# A practice company whose organization's Tax Practice timekeeping master is
# on (p4.05) is refreshed from Tax Practice instead
# (TimekeepingNativePracticeChoicesSyncJob), whether or not Cornerstone Tax
# is connected, and never from Cornerstone Tax's feed.
class TimekeepingPracticeChoicesRefreshJob < ApplicationJob
  # Scoped in perform: a system-scoped read picks the companies, then each
  # company's write runs under its own company scope. Never one scope held
  # across the Tax request.
  self.rls_mode = nil

  queue_as :default

  # Hands the one Tax answer (or the one Tax failure) to each company's Sync.
  class FetchedFeed
    def initialize(payload: nil, error: nil)
      @payload = payload
      @error = error
    end

    def fetch
      raise @error if @error

      @payload
    end
  end

  def perform
    eligible_organization_ids(Timekeeping::PracticeChoices::NATIVE_SOURCE).each_value do |organization_id|
      TimekeepingNativePracticeChoicesSyncJob.perform_now(organization_id)
    end
    return unless TaxWorkHours::Configuration.current.connected?

    company_ids = eligible_organization_ids(Timekeeping::PracticeChoices::SOURCE).keys
    return if company_ids.empty?

    # The feed is the same for every company, so it is fetched once, here, with
    # no scope, transaction or lock open: no database connection is held while
    # Tax answers or a retry waits.
    feed = fetch_feed
    company_ids.each do |id|
      TenantScope.with_company(id) do
        company = Company.find_by(id: id)
        next unless company

        Timekeeping::PracticeChoices::Sync.new(company: company, client: feed).call
      end
    rescue TaxWorkHours::Error => error
      # Recorded on the company's refresh status for the staff console.
      Rails.logger.warn("[PracticeChoices] company=#{id} #{error.code}")
    rescue ModuleSwitch::Off, Timekeeping::PracticeChoices::NotPracticeCompany, Timekeeping::PracticeChoices::SourceChanged
      # Switched off, no longer the practice company, or switched over to Tax
      # Practice since it was listed.
      Rails.logger.info("[PracticeChoices] company=#{id} no longer eligible")
    end
  end

  private

  def fetch_feed
    FetchedFeed.new(payload: TaxWorkHours::ChoicesClient.new.fetch)
  rescue TaxWorkHours::Error => error
    FetchedFeed.new(error: error)
  end

  # { company ID => organization ID } for companies that have refreshed from
  # source before, are live and operating, are their organization's practice
  # company, still have Phone clock on and still read source. Read only; Sync
  # checks the same again under its locks.
  def eligible_organization_ids(source)
    TenantScope.as_system(reason: "Find the practice company that keeps its choices in step with Cornerstone Tax") do
      refreshed = TimekeepingPracticeChoiceSync.where(source_instance: source).order(:company_id).pluck(:company_id)
      Company.where(id: refreshed).order(:id).select do |company|
        company.active? && company.operating? && !company.practice_copy? &&
          Timekeeping::PracticeChoices.practice_company?(company) &&
          ModuleSwitch.on?(company, Timekeeping::PracticeChoices::SWITCH_KEY) &&
          Timekeeping::PracticeChoices.source_for(company) == source
      end.to_h { |company| [ company.id, company.organization_id ] }
    end
  end
end
