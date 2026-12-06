# frozen_string_literal: true

# Refreshes the client, category and task choices Cornerstone Tax maintains
# (Timekeeping::PracticeChoices::Sync) for the practice company that has
# refreshed once and still has Phone clock on, so nothing syncs for a company
# until an administrator has chosen to, and no other company ever gets Tax's
# client list. No-op until Cornerstone Tax is connected. An administrator's
# refresh button runs the same sync on demand.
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
    return unless TaxWorkHours::Configuration.current.connected?

    company_ids = eligible_company_ids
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
    rescue ModuleSwitch::Off, Timekeeping::PracticeChoices::NotPracticeCompany
      # Switched off or no longer the practice company since it was listed.
      Rails.logger.info("[PracticeChoices] company=#{id} no longer eligible")
    end
  end

  private

  def fetch_feed
    FetchedFeed.new(payload: TaxWorkHours::ChoicesClient.new.fetch)
  rescue TaxWorkHours::Error => error
    FetchedFeed.new(error: error)
  end

  # Companies that have refreshed before, are live and operating, are their
  # organization's practice company and still have Phone clock on. Read only;
  # Sync checks the same again under its locks.
  def eligible_company_ids
    TenantScope.as_system(reason: "Find the practice company that keeps its choices in step with Cornerstone Tax") do
      refreshed = TimekeepingPracticeChoiceSync.where(source_instance: Timekeeping::PracticeChoices::SOURCE).order(:company_id).pluck(:company_id)
      Company.where(id: refreshed).order(:id).select do |company|
        company.active? && company.operating? && !company.practice_copy? &&
          Timekeeping::PracticeChoices.practice_company?(company) &&
          ModuleSwitch.on?(company, Timekeeping::PracticeChoices::SWITCH_KEY)
      end.map(&:id)
    end
  end
end
