# frozen_string_literal: true

# A practice service type assigned to a tax client (#971).
class TaxClientServiceType < ApplicationRecord
  include TaxPracticeRecord

  belongs_to :tax_client
  belongs_to :practice_service_type

  validates :practice_service_type_id, uniqueness: { scope: :tax_client_id }
  validate { parent_in_same_organization(:tax_client) }
  validate { parent_in_same_organization(:practice_service_type) }
end
