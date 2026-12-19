# frozen_string_literal: true

module CloseoutChecklists
  # Resolves the defaults for the four core fulfillment steps of one company.
  #
  # Precedence per step: a company step-default row for that step wins as a
  # whole; otherwise the organization's stored values apply over the
  # platform defaults, setting by setting. Assignees come only from company
  # rows, because organization defaults hold no user references.
  #
  # Company rows can be passed in (company_defaults: { step_key => row or
  # hash }). When they are not, the resolver reads company_fulfillment_step_defaults
  # once that table's model exists, so the fulfillment step generator can call
  # it as is.
  class FulfillmentStepDefaultsResolver
    COMPANY_MODEL_NAME = "CompanyFulfillmentStepDefault"

    def self.call(company, company_defaults: nil, organization_defaults: :load)
      new(company, company_defaults:, organization_defaults:).call
    end

    def initialize(company, company_defaults: nil, organization_defaults: :load)
      @company = company
      @company_defaults = company_defaults
      @organization_defaults = organization_defaults
    end

    def call
      Catalog::CORE_STEP_KEYS.map { |step_key| resolve(step_key) }
    end

    def resolve(step_key)
      raise ArgumentError, "Unknown core step #{step_key.inspect}" unless Catalog::CORE_STEP_KEYS.include?(step_key)

      company_row = company_rows[step_key]
      return from_company(step_key, company_row) if company_row

      stored = organization_record&.core_step_defaults_for(step_key) || {}
      platform = Catalog::PLATFORM_CORE_STEP_DEFAULTS.fetch(step_key)
      settings = platform.merge(stored.slice(*Catalog::CORE_STEP_ATTRIBUTES))
      {
        "step_key" => step_key,
        **settings,
        "default_assignee_id" => nil,
        "source" => stored.slice(*Catalog::CORE_STEP_ATTRIBUTES).any? ? "organization" : "platform"
      }
    end

    private

    attr_reader :company

    def from_company(step_key, row)
      attributes = row.respond_to?(:attributes) ? row.attributes : row.to_h.stringify_keys
      platform = Catalog::PLATFORM_CORE_STEP_DEFAULTS.fetch(step_key)
      settings = Catalog::CORE_STEP_ATTRIBUTES.to_h do |name|
        [ name, attributes[name].nil? ? platform.fetch(name) : attributes[name] ]
      end
      { "step_key" => step_key, **settings, "default_assignee_id" => attributes["default_assignee_id"], "source" => "company" }
    end

    def organization_record
      return @organization_record if defined?(@organization_record)

      @organization_record = if @organization_defaults == :load
        OrganizationFulfillmentStepDefault.find_by(organization_id: company.organization_id)
      else
        @organization_defaults
      end
    end

    def company_rows
      @company_rows ||= begin
        rows = @company_defaults.nil? ? load_company_rows : @company_defaults
        rows.to_h.transform_keys(&:to_s)
      end
    end

    def load_company_rows
      model = COMPANY_MODEL_NAME.safe_constantize
      return {} unless model

      model.where(company_id: company.id).index_by(&:step_key)
    end
  end
end
