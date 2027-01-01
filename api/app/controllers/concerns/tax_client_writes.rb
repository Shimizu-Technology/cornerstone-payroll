# frozen_string_literal: true

# The tax client fields staff may send and how a saved client is recorded,
# shared by every endpoint that adds or changes one. Include it in a
# TaxPractice::BaseController.
module TaxClientWrites
  extend ActiveSupport::Concern

  TAX_CLIENT_FIELDS = %i[
    client_type first_name last_name business_name date_of_birth spouse_name spouse_dob filing_status
    mailing_address email phone notification_preference has_tax_returns is_new_client has_prior_year_return
    changes_from_prior_year denied_eic_actc denied_eic_actc_year has_crypto_transactions other_income comments
    bank_routing_number bank_account_number bank_account_type wants_direct_deposit
  ].freeze

  private

  def client_params
    params.require(:client).permit(*TAX_CLIENT_FIELDS)
  end

  # A Payroll company is linked only through payroll_link, under consent.
  def names_payroll_company?
    params[:client].respond_to?(:key?) && params[:client][:linked_company_id].present?
  end

  # Inside the caller's transaction.
  def create_tax_client!(client)
    client.save!
    record_client_mutation!(client, client.saved_changes.keys)
  end

  def refuse_payroll_link
    render_tax_refused(code: "payroll_link_requires_consent", resource_type: "TaxClient",
      error: "Link a Payroll company through the client's payroll link, under an active §7216 consent",
      metadata: { invalid_fields: %w[linked_company_id] })
  end

  # Field names only, never values.
  def record_client_mutation!(client, fields)
    record_tax_audit!("mutation", resource: client, tax_client_id: client.id,
      metadata: { changed_fields: (fields - %w[updated_at created_at]).sort })
  end
end
