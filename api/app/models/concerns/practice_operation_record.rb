# frozen_string_literal: true

# Shared by the Operations Boards tables (#977). Rows with legacy_readonly
# are history migrated from the practice's old system (including payroll
# checklists that now live on the Payroll Run Board): readable everywhere a
# Tax staff scope reaches, written only by the Tax system scope (the Phase 4
# importer). The model refuses it here; PracticeOperationsGuards refuses it
# in PostgreSQL whoever runs the statement.
module PracticeOperationRecord
  extend ActiveSupport::Concern

  # Active Operations Board categories. payroll exists only on migrated,
  # read-only history.
  ACTIVE_CATEGORIES = %w[bookkeeping compliance general custom].freeze
  CATEGORIES = ([ "payroll" ] + ACTIVE_CATEGORIES).freeze
  RECURRENCES = %w[weekly biweekly monthly quarterly annually custom].freeze
  # Matches PracticeOperationsGuards::MAX_DEPENDENCIES in the database.
  MAX_DEPENDENCIES = 50

  included do
    include TaxPracticeRecord

    attr_readonly :legacy_source_id

    validates :legacy_source_id, length: { maximum: 200 }
    validate :legacy_rows_only_in_tax_system
    before_destroy :refuse_legacy_destroy
  end

  class_methods do
    def tax_system_scope?
      TenantScope.current&.mode == "tax_system"
    end
  end

  def readonly?
    super || (legacy_readonly_in_database == true && !self.class.tax_system_scope?)
  end

  private

  def legacy_rows_only_in_tax_system
    return unless legacy_readonly && will_save_change_to_legacy_readonly? && !self.class.tax_system_scope?

    errors.add(:legacy_readonly, "is set only on migrated history")
  end

  def refuse_legacy_destroy
    raise ActiveRecord::ReadOnlyRecord, "Migrated history is read-only" if readonly?
  end

  # A user column must name Tax staff of this organization; the composite
  # foreign key keeps the user in it.
  def staff_hold_tax_grants(*columns)
    columns.each do |column|
      next unless will_save_change_to_attribute?(column) && self[column].present?

      unless self[column].is_a?(Integer) && self[column].between?(1, 2**63 - 1)
        errors.add(column, "must be a valid user ID")
        next
      end
      next if TaxStaffAccessGrant.lookup_active(user_id: self[column], organization_id: organization_id)

      errors.add(column, "must hold an active Tax staff grant in this organization")
    end
  end

  # A list of distinct positive IDs; anything else is left for validation.
  def normalized_id_list(value)
    list = Array(value)
    return list unless list.all? { |id| id.is_a?(Integer) || id.to_s.match?(TenantScope::POSITIVE_ID) }

    list.map(&:to_i).uniq
  end

  def id_list_valid(column, maximum)
    list = self[column]
    unless list.is_a?(Array) && list.all? { |id| id.is_a?(Integer) && id.positive? && id <= 2**63 - 1 }
      return errors.add(column, "must be a list of record IDs")
    end

    errors.add(column, "can list at most #{maximum} records") if list.size > maximum
  end
end
