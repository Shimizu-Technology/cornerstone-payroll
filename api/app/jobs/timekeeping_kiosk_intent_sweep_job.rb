# frozen_string_literal: true

# Marks every kiosk intent with no outcome as unresolved 5 minutes after its
# commit grant expires (kiosk spec 8.10), so a tablet that reloaded, crashed
# or lost power still leaves a Didn't save record and a notice at the next
# sign-in. A punch can't land after its grant, so an intent swept here never
# has a punch on the timecard. The kiosk tables force RLS, so companies are
# found as system and each company's intents are swept in its own tenant
# scope, under FOR UPDATE SKIP LOCKED so two runs never fight over a row
# [R4-SF2].
class TimekeepingKioskIntentSweepJob < ApplicationJob
  queue_as :default

  BATCH_SIZE = 500

  def perform
    now = Time.current
    cutoff = now - Timekeeping::KioskDelivery::SWEEP_DELAY
    company_ids = TenantScope.as_system(reason: "Discover companies with kiosk intents past their grant") do
      due_intents(TimekeepingKioskActionIntent.all, cutoff).distinct.pluck(:company_id)
    end
    company_ids.each do |company_id|
      TenantScope.with_company(company_id) { sweep_company!(company_id, cutoff, now) }
    rescue StandardError => error
      Rails.logger.error("Kiosk intent sweep failed: company=#{company_id} error=#{error.class}")
    end
  end

  private

  # Served by idx_tk_kiosk_intents_sweep (company_id, grant_expires_at) WHERE outcome IS NULL.
  def due_intents(scope, cutoff)
    scope.where(outcome: nil).where("grant_expires_at < ?", cutoff)
  end

  # Uncached so a long-running worker never reads a company or intent row
  # from the query cache. Gated like the other kiosk jobs, but deliberately
  # not on ModuleSwitch.on?: spec 8.10 sweeps a module-off
  # company's open intents to unresolved too, so its Didn't save list stays
  # true after the module is switched off.
  def sweep_company!(company_id, cutoff, now)
    ActiveRecord::Base.uncached do
      company = Company.find_by(id: company_id)
      next unless company&.active? && company.operating? && company.demo? && !company.practice_copy? &&
        company.organization&.active?

      loop do
        swept = TimekeepingKioskActionIntent.transaction do
          intents = due_intents(TimekeepingKioskActionIntent.where(company_id: company_id), cutoff)
            .order(:id)
            .limit(BATCH_SIZE)
            .lock("FOR UPDATE SKIP LOCKED")
            .to_a
          intents.each { |intent| intent.update!(outcome: "unresolved", outcome_reason: "sweep", outcome_at: now) }
          intents.size
        end
        break if swept < BATCH_SIZE
      end
    end
  end
end
