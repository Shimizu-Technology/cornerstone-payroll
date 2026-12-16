# frozen_string_literal: true

# An organization's pay-period close-out checklist defaults: values for the
# four core fulfillment steps and the firm's custom item templates. One row
# per organization. Templates never hold user references; assignees live on
# company overrides as real foreign keys.
class OrganizationFulfillmentStepDefault < ApplicationRecord
  belongs_to :organization
  belongs_to :updated_by, class_name: "User", optional: true

  validates :organization_id, uniqueness: true
  validate :core_step_defaults_valid
  validate :custom_item_templates_valid

  def core_step_defaults_for(step_key)
    (core_step_defaults || {}).fetch(step_key, {})
  end

  private

  def core_step_defaults_valid
    CloseoutChecklists::Catalog.core_step_default_errors(core_step_defaults).each { |message| errors.add(:core_step_defaults, message) }
  end

  def custom_item_templates_valid
    CloseoutChecklists::Catalog.template_errors(custom_item_templates).each { |message| errors.add(:custom_item_templates, message) }
  end
end
