# frozen_string_literal: true

module CloseoutChecklists
  # A company's effective custom checklist: the firm's templates merged by
  # item_key with the company's overrides, followed by the company's own
  # items. Overrides for templates the firm has since removed are ignored.
  class EffectiveChecklist
    def self.for(company, organization_defaults: :load, overrides: nil)
      new(company, organization_defaults:, overrides:).items
    end

    def initialize(company, organization_defaults: :load, overrides: nil)
      @company = company
      @organization_defaults = if organization_defaults == :load
        OrganizationFulfillmentStepDefault.find_by(organization_id: company.organization_id)
      else
        organization_defaults
      end
      @overrides = overrides || CompanyChecklistItemOverride.where(company_id: company.id).order(:position, :id).to_a
    end

    def items
      by_key = @overrides.index_by(&:item_key)
      firm = templates.each_with_index.map do |template, index|
        override = by_key[template.fetch("item_key")]
        override&.source == "firm_override" ? merged(template, override, index) : inherited(template, index)
      end
      custom = @overrides.select { |override| override.source == "company_custom" }.map { |override| company_item(override) }
      firm + custom
    end

    def templates
      Array(@organization_defaults&.custom_item_templates)
    end

    private

    def inherited(template, index)
      {
        "item_key" => template.fetch("item_key"),
        "source" => "firm_default",
        "label" => template.fetch("label"),
        "category" => template.fetch("category"),
        "enabled" => template.fetch("default_enabled"),
        "auto_check_signal" => template.fetch("auto_check_signal"),
        "proof_required" => template.fetch("proof_required"),
        "due_offset_days_from_payday" => nil,
        "default_assignee_id" => nil,
        "position" => index,
        "override_id" => nil,
        "firm_template" => template
      }
    end

    def merged(template, override, index)
      inherited(template, index).merge(
        "source" => "firm_override",
        "label" => override.label.presence || template.fetch("label"),
        "category" => override.category.presence || template.fetch("category"),
        "enabled" => override.enabled,
        "auto_check_signal" => override.auto_check_signal || template.fetch("auto_check_signal"),
        "proof_required" => override.proof_required.nil? ? template.fetch("proof_required") : override.proof_required,
        "due_offset_days_from_payday" => override.due_offset_days_from_payday,
        "default_assignee_id" => override.default_assignee_id,
        "override_id" => override.id
      )
    end

    def company_item(override)
      {
        "item_key" => override.item_key,
        "source" => "company_custom",
        "label" => override.label,
        "category" => override.category,
        "enabled" => override.enabled,
        "auto_check_signal" => override.auto_check_signal || "none",
        "proof_required" => override.proof_required == true,
        "due_offset_days_from_payday" => override.due_offset_days_from_payday,
        "default_assignee_id" => override.default_assignee_id,
        "position" => templates.size + override.position,
        "override_id" => override.id,
        "firm_template" => nil
      }
    end
  end
end
