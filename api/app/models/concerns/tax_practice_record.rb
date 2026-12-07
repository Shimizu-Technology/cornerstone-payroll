# frozen_string_literal: true

# Shared by the isolated Tax Client Master and service catalog tables (#971).
# Their rows are readable and writable only inside TenantScope.with_tax_staff
# for their own organization (or as_tax_system), and never move to another
# organization: refuse_tax_organization_change refuses it in PostgreSQL too.
module TaxPracticeRecord
  extend ActiveSupport::Concern

  ISO_DATE = /\A\d{4}-\d{2}-\d{2}\z/
  EARLIEST_BIRTH_DATE = Date.new(1900, 1, 1)

  included do
    belongs_to :organization
    attr_readonly :organization_id
  end

  class_methods do
    def for_organization(organization)
      where(organization_id: organization.is_a?(Organization) ? organization.id : organization)
    end
  end

  private

  # For a child row: the parent must be in the same organization. The
  # composite (parent_id, organization_id) foreign key enforces it in SQL.
  def parent_in_same_organization(association)
    parent = public_send(association)
    return if parent.nil? || organization_id.nil? || parent.organization_id == organization_id

    errors.add(association, "must belong to the same organization")
  end

  # Birth dates are stored as ISO strings inside their ciphertext. A value
  # that doesn't parse is kept so birth_date_valid can refuse it.
  def normalized_birth_date(value)
    return value.iso8601 if value.is_a?(Date)

    text = value.to_s.strip
    return nil if text.empty?

    Date.iso8601(text).iso8601
  rescue Date::Error
    text
  end

  def birth_date_valid(field)
    value = public_send(field)
    return if value.nil?

    date = value.match?(ISO_DATE) ? Date.iso8601(value) : nil
    return if date&.between?(EARLIEST_BIRTH_DATE, Date.current)

    errors.add(field, "must be a valid past date (YYYY-MM-DD)")
  rescue Date::Error
    errors.add(field, "must be a valid past date (YYYY-MM-DD)")
  end
end
