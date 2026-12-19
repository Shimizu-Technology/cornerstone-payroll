# frozen_string_literal: true

# Staff API payloads for the Tax Client Master (#971). Dates of birth and
# refund bank numbers are always masked here; only revealed_sensitive returns
# them, and Tax Practice controllers audit that reveal fail-closed.
module TaxClientPayload
  MASKED_DATE = "****-**-**"

  module_function

  def summary(client)
    {
      id: client.id, client_type: client.client_type, display_name: client.display_name,
      first_name: client.first_name, last_name: client.last_name, business_name: client.business_name,
      email: client.email, phone: client.phone, filing_status: client.filing_status,
      system_kind: client.system_kind, internal: client.internal?,
      archived: client.archived?, archived_at: client.archived_at&.iso8601,
      created_at: client.created_at.iso8601, updated_at: client.updated_at.iso8601
    }
  end

  def detail(client, contacts:, dependents:, service_types:)
    summary(client).merge(
      date_of_birth: masked_date(client.date_of_birth), has_date_of_birth: client.date_of_birth.present?,
      spouse_name: client.spouse_name,
      spouse_dob: masked_date(client.spouse_dob), has_spouse_dob: client.spouse_dob.present?,
      mailing_address: client.mailing_address, notification_preference: client.notification_preference,
      has_tax_returns: client.has_tax_returns, is_new_client: client.is_new_client,
      has_prior_year_return: client.has_prior_year_return, changes_from_prior_year: client.changes_from_prior_year,
      denied_eic_actc: client.denied_eic_actc, denied_eic_actc_year: client.denied_eic_actc_year,
      has_crypto_transactions: client.has_crypto_transactions, other_income: client.other_income,
      comments: client.comments, wants_direct_deposit: client.wants_direct_deposit,
      bank_account_type: client.bank_account_type,
      bank_routing_number: masked_number(client.bank_routing_number),
      bank_account_number: masked_number(client.bank_account_number),
      has_bank_details: client.bank_routing_number.present? && client.bank_account_number.present?,
      legacy_source_id: client.legacy_source_id,
      contacts: contacts.map { |contact| contact(contact) },
      dependents: dependents.map { |dependent| dependent(dependent) },
      service_types: service_types.map { |type| { id: type.id, name: type.name, color: type.color, is_active: type.is_active } }
    )
  end

  def contact(contact)
    contact.slice(:id, :tax_client_id, :first_name, :last_name, :email, :phone, :role, :is_primary).symbolize_keys
  end

  def dependent(dependent)
    dependent.slice(:id, :tax_client_id, :name, :relationship, :months_lived_with_client, :is_student, :is_disabled,
      :can_be_claimed_by_other).symbolize_keys.merge(
        date_of_birth: masked_date(dependent.date_of_birth), has_date_of_birth: dependent.date_of_birth.present?
      )
  end

  def revealed_sensitive(client, dependents:)
    client.slice(*TaxClient::SENSITIVE_FIELDS).symbolize_keys.merge(
      id: client.id, dependents: dependents.map { |dependent| { id: dependent.id, date_of_birth: dependent.date_of_birth } }
    )
  end

  def masked_date(value)
    MASKED_DATE if value.present?
  end

  # The last four digits, unless that would be the whole number.
  def masked_number(value)
    return if value.blank?

    value.to_s.length <= 4 ? "****" : "****#{value.to_s.last(4)}"
  end
end
