# frozen_string_literal: true

class CompanyModuleSwitch < ApplicationRecord
  belongs_to :company
  belongs_to :turned_on_by, class_name: "User"
  belongs_to :turned_off_by, class_name: "User", optional: true

  validates :key, inclusion: { in: ModuleSwitch::KEYS }
  validates :turned_on_at, presence: true

  after_create_commit :enqueue_hr_catch_up, if: -> { catch_up_from? && ([ HrTaskSources::KEY ] + HrComplianceTasks::KEYS).include?(key) }
  after_create_commit :enqueue_credential_termination_reconciliation, if: -> { key == EmployeeCredentials::Manager::KEY }

  after_commit { WebsiteHostRegistry.invalidate_public_hosts! if key == ModuleSwitch::WEBSITE_PUBLISHING_KEY }
  after_commit :enqueue_website_teardown, if: :website_publishing_closed?

  scope :open, -> { where(turned_off_at: nil) }

  # Rows whose checks hold a non-blank result for every Phone clock go-live
  # readiness check (ModuleSwitch::PHONE_CLOCK_GO_LIVE_CHECK_KEYS). Apply it
  # only to Phone clock rows of real companies.
  # A result must be a JSON string with something other than whitespace in it (the same
  # characters Ruby's ModuleSwitch.readiness_result_present? treats as blank); numbers,
  # booleans, arrays, objects and null never count.
  scope :phone_clock_go_live_ready, lambda {
    keys = ModuleSwitch::PHONE_CLOCK_GO_LIVE_CHECK_KEYS
    where(<<~SQL.squish, keys, ModuleSwitch::READINESS_BLANK_CHARACTERS, keys.size)
      CASE WHEN jsonb_typeof(company_module_switches.checks) = 'array' THEN (
        SELECT COUNT(DISTINCT readiness.value ->> 'key')
        FROM jsonb_array_elements(company_module_switches.checks) AS readiness(value)
        WHERE jsonb_typeof(readiness.value) = 'object'
          AND jsonb_typeof(readiness.value -> 'key') = 'string'
          AND readiness.value ->> 'key' IN (?)
          AND jsonb_typeof(readiness.value -> 'result') = 'string'
          AND btrim(readiness.value ->> 'result', ?) <> ''
      ) ELSE 0 END = ?
    SQL
  }

  # Rows made by ModuleSwitch.turn_on_for_rehearsal! (the second factor was waived for the
  # isolated rehearsal). Whether such a row still counts depends on the company: see
  # ModuleSwitch.inert_activation?.
  scope :second_factor_waived_for_rehearsal, lambda {
    where(<<~SQL.squish, ModuleSwitch::REHEARSAL_WAIVER_CHECK_KEY)
      CASE WHEN jsonb_typeof(company_module_switches.checks) = 'array' THEN EXISTS (
        SELECT 1 FROM jsonb_array_elements(company_module_switches.checks) AS waiver(value)
        WHERE jsonb_typeof(waiver.value) = 'object' AND waiver.value ->> 'key' = ?
      ) ELSE FALSE END
    SQL
  }

  def open?
    turned_off_at.nil?
  end

  private

  def website_publishing_closed?
    key == ModuleSwitch::WEBSITE_PUBLISHING_KEY && saved_change_to_turned_off_at? && turned_off_at.present?
  end

  # Turning company Website publishing off, directly or through a plan
  # downgrade, unpublishes the company's site and removes its custom-domain
  # routing (#989).
  def enqueue_website_teardown
    trigger = off_reason.to_s.start_with?(PlatformEntitlements::DowngradeCascade::OFF_REASON_PREFIX) ? "entitlement_revoked" : "company_publishing_off"
    WebsiteTeardownJob.perform_later(nil, company_id, trigger, turned_off_by_id)
  rescue StandardError => error
    PayrollTelemetry.log(:error, "website_teardown_enqueue_failed", company_id: company_id, error_class: error.class.name)
  end

  def enqueue_hr_catch_up
    HrTaskSources.enqueue_catch_up(self)
  end

  def enqueue_credential_termination_reconciliation
    return if Current.view_as_grant || company.practice_copy?

    HrTaskSources.scoped(company_id) do
      next unless CompanyModuleSwitch.where(company_id: company_id, key: key).where.not(id: id).exists?

      DeactivateEmployeeCredentialsForTerminationJob.perform_later(company_id, id)
    end
  rescue StandardError => error
    Rails.logger.error("[Credential reconciliation enqueue] switch=#{id} error=#{error.class}")
  end
end
