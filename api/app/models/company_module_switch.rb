# frozen_string_literal: true

class CompanyModuleSwitch < ApplicationRecord
  belongs_to :company
  belongs_to :turned_on_by, class_name: "User"
  belongs_to :turned_off_by, class_name: "User", optional: true

  validates :key, inclusion: { in: ModuleSwitch::KEYS }
  validates :turned_on_at, presence: true

  after_create_commit :enqueue_hr_catch_up, if: -> { catch_up_from? && ([ HrTaskSources::KEY ] + HrComplianceTasks::KEYS).include?(key) }
  after_create_commit :enqueue_credential_termination_reconciliation, if: -> { key == EmployeeCredentials::Manager::KEY }

  after_commit { WebsiteHostRegistry.invalidate_public_form_hosts! if key == ModuleSwitch::WEBSITE_PUBLISHING_KEY }

  scope :open, -> { where(turned_off_at: nil) }

  def open?
    turned_off_at.nil?
  end

  private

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
