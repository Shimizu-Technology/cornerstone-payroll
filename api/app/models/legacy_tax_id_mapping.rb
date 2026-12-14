# frozen_string_literal: true

# One entry in the Phase 4 legacy Tax ID crosswalk (#994): the cornerstone-tax
# row legacy_id of entity_type became native_id in this organization.
#
# Stored in RLS_TAX_PROTECTED_TABLES (never Payroll PROTECTED_TABLES), so only
# the organization's Tax staff scope and the audited Tax system scope see it.
# An entry never changes once recorded; LegacyTaxIdMappingGuards refuses it in
# PostgreSQL too.
class LegacyTaxIdMapping < ApplicationRecord
  include TaxPracticeRecord

  ENTITY_TYPES = LegacyTaxIdMappingGuards::ENTITY_TYPES
  SHARED_NATIVE_ENTITY_TYPES = LegacyTaxIdMappingGuards::SHARED_NATIVE_ENTITY_TYPES
  MAX_ID = 2**63 - 1

  attr_readonly :entity_type, :legacy_id, :native_id

  validates :entity_type, inclusion: { in: ENTITY_TYPES }
  validates :legacy_id, :native_id, numericality: { only_integer: true, in: 1..MAX_ID }
  validates :legacy_id, uniqueness: { scope: %i[organization_id entity_type] }
  validates :native_id, uniqueness: { scope: %i[organization_id entity_type] },
    unless: -> { SHARED_NATIVE_ENTITY_TYPES.include?(entity_type) }

  scope :of_type, ->(entity_type) { where(entity_type: entity_type) }

  # { legacy_id => native_id } for one entity type in an organization.
  def self.native_ids(organization, entity_type)
    for_organization(organization).of_type(entity_type).pluck(:legacy_id, :native_id).to_h
  end
end
