# frozen_string_literal: true

# One staged draft per client and tax year, so recording or discarding one
# year's history never touches another year's draft.
class PriorProviderHistoryDraft < ApplicationRecord
  MAX_BYTES = 2.megabytes
  TAX_YEARS = 2000..2100

  class YearTaken < StandardError; end

  belongs_to :company
  belongs_to :updated_by, class_name: "User"

  validates :step, inclusion: { in: 0..3 }
  validates :tax_year, inclusion: { in: TAX_YEARS }, uniqueness: { scope: :company_id }
  validate :payload_shape

  def self.parse_tax_year(value)
    year = Integer(value.to_s, 10)
    year if TAX_YEARS.cover?(year)
  rescue ArgumentError, TypeError
    nil
  end

  # The locked draft a save edits and the tax year it is saved under (the
  # payload's). An explicit tax year names the draft being edited. Without one
  # (single-year callers), it is the payload year's draft, else the client's
  # only draft. Callers hold the client lock, so the lookup cannot race.
  def self.for_update(company_id:, payload:, tax_year: nil)
    explicit = tax_year.presence && (parse_tax_year(tax_year) || raise(ArgumentError, "Tax year must be 2000–2100"))
    payload_year = parse_tax_year(payload.is_a?(Hash) ? payload.stringify_keys["tax_year"] : nil)
    drafts = lock.where(company_id: company_id).order(:tax_year).to_a
    record = if explicit
      drafts.find { |draft| draft.tax_year == explicit }
    else
      drafts.find { |draft| draft.tax_year == payload_year } || (drafts.first if drafts.one?)
    end
    record ||= new(company_id: company_id, tax_year: explicit || payload_year || PayrollBusinessClock.today.year)
    year = payload_year || record.tax_year
    if drafts.any? { |draft| draft.tax_year == year && draft.id != record.id }
      raise YearTaken, "A draft for #{year} is already saved. Open that draft or discard it first."
    end
    [ record, year ]
  end

  private

  def payload_shape
    errors.add(:payload, "must be an object") unless payload.is_a?(Hash)
    errors.add(:payload, "is too large to save") if payload.to_json.bytesize > MAX_BYTES
  end
end
