# frozen_string_literal: true

# Emails a company's kiosk admins once 7 days and once 1 day before a paired
# tablet's setup ends (kiosk spec 8.1 M6, 8.8). Each reminder and its
# reminded-at column commit together under FOR UPDATE SKIP LOCKED, so two
# workers never send one twice; renew and pairing clear both columns. The
# kiosk tables force RLS, so devices are found as system and each company's
# work runs in its own tenant scope [R4-SF2].
class TimekeepingKioskRenewalReminderJob < ApplicationJob
  queue_as :default

  # Nearest first: a device first seen inside a day gets only the 1-day email.
  WINDOWS = [
    [ "1d", 1.day, %i[renewal_1d_reminded_at renewal_7d_reminded_at] ],
    [ "7d", 7.days, %i[renewal_7d_reminded_at] ]
  ].freeze

  def perform
    now = Time.current
    company_ids = TenantScope.as_system(reason: "Discover companies with kiosk setups due for renewal") do
      due_devices(TimekeepingKioskDevice.all, now).distinct.pluck(:company_id)
    end
    company_ids.each do |company_id|
      TenantScope.with_company(company_id) { remind_company!(company_id, now) }
    end
  end

  private

  def due_devices(scope, now)
    scope.paired.where("expires_at > ? AND expires_at <= ?", now, now + 7.days)
      .where("renewal_7d_reminded_at IS NULL OR (renewal_1d_reminded_at IS NULL AND expires_at <= ?)", now + 1.day)
  end

  def remind_company!(company_id, now)
    # Same gates as the admin and tablet paths: an inactive, non-operating,
    # non-demo or practice-copy company, a deactivated organization, or a
    # switch that is off gets no reminders and no reminded-at writes.
    company = Company.find_by(id: company_id)
    return unless company&.active? && company.operating? && company.demo? && !company.practice_copy? &&
      company.organization&.active? && ModuleSwitch.on?(company, Timekeeping::Kiosk::SWITCH_KEY)

    # A tablet paired under an earlier activation, or at an archived site,
    # can't be renewed, so it isn't reminded.
    open_activation_id = CompanyModuleSwitch.open.where(company_id: company_id, key: Timekeeping::Kiosk::SWITCH_KEY).pick(:id)
    return unless open_activation_id

    device_ids = due_devices(TimekeepingKioskDevice.where(company_id: company_id, module_switch_id: open_activation_id), now)
      .order(:id).pluck(:id)
    device_ids.each do |device_id|
      remind_device!(company_id, device_id, open_activation_id, now)
    rescue StandardError => error
      Rails.logger.error("Kiosk renewal reminder failed: device=#{device_id} error=#{error.class}")
    end
  end

  def remind_device!(company_id, device_id, open_activation_id, now)
    TimekeepingKioskDevice.transaction do
      device = due_devices(TimekeepingKioskDevice.where(company_id: company_id, id: device_id, module_switch_id: open_activation_id), now)
        .lock("FOR UPDATE SKIP LOCKED")
        .first
      next unless device

      site = TimekeepingSite.find_by(company_id: company_id, id: device.site_id)
      next unless site&.active?

      window, _lead, columns = WINDOWS.find do |_window, window_lead, window_columns|
        device.expires_at <= now + window_lead && device.public_send(window_columns.first).nil?
      end
      next unless window

      PortalNotifications.timekeeping_kiosk_renewal_due!(device: device, window: window, site_name: site.name)
      device.update!(columns.index_with { |column| device.public_send(column) || now })
    end
  end
end
