# frozen_string_literal: true

# Staff API payloads for Tax transmittals, Tax Practice settings and Tax
# Practice notifications (#978). Amounts are whole cents.
module TaxTransmittalPayload
  SETTING_FIELDS = (%i[transmittal_prefix] + TaxPracticeSetting::EDITABLE).uniq.freeze
  NOTIFICATION_FIELDS = %i[
    id tax_client_id tax_return_id tax_transmittal_id kind channel status recipient_email subject body_preview metadata
    failure_reason created_by_id
  ].freeze

  module_function

  def summary(transmittal)
    {
      id: transmittal.id, transmittal_number: transmittal.transmittal_number, status: transmittal.status,
      tax_client_id: transmittal.tax_client_id, client_display_name: transmittal.tax_client.display_name,
      tax_return_id: transmittal.tax_return_id, tax_return: return_reference(transmittal.tax_return),
      transmittal_date: transmittal.transmittal_date.iso8601, item_count: Array(transmittal.items).size,
      items_total_cents: transmittal.items_total_cents, recipient_name: transmittal.recipient_name,
      sent_at: transmittal.sent_at&.iso8601, acknowledged_at: transmittal.acknowledged_at&.iso8601,
      created_by: creator(transmittal), editable: transmittal.editable?,
      created_at: transmittal.created_at.iso8601, updated_at: transmittal.updated_at.iso8601
    }
  end

  def detail(transmittal)
    summary(transmittal).merge(items: transmittal.items, notes: transmittal.notes, recipient_email: transmittal.recipient_email)
  end

  def settings(setting, organization: nil)
    org = organization || setting.organization
    runtime_regions = TaxComplianceRegionCheck.evaluate(setting: setting, demo: org&.demo? == true).as_json
    setting.slice(*SETTING_FIELDS).symbolize_keys.merge(
      contractor_notice_acknowledged_at: setting.contractor_notice_acknowledged_at&.iso8601,
      firm_display_name: setting.firm_display_name, saved: setting.persisted?,
      number_format: "#{setting.transmittal_prefix}-YYYY-NNNN",
      runtime_regions: runtime_regions,
      updated_at: setting.updated_at&.iso8601
    )
  end

  def notification(notification)
    notification.slice(*NOTIFICATION_FIELDS).symbolize_keys.merge(
      sent_at: notification.sent_at&.iso8601, read_at: notification.read_at&.iso8601,
      dismissed_at: notification.dismissed_at&.iso8601, created_at: notification.created_at.iso8601,
      updated_at: notification.updated_at.iso8601
    )
  end

  def return_reference(tax_return)
    tax_return&.slice(:id, :tax_year, :return_type)&.symbolize_keys&.merge(form_type: tax_return.display_form_type, agency_name: tax_return.display_agency)
  end

  def creator(transmittal)
    return { id: transmittal.created_by.id, name: transmittal.created_by.name } if transmittal.created_by
    return { id: nil, name: transmittal.legacy_created_by_name } if transmittal.legacy_created_by_name

    nil
  end
end
