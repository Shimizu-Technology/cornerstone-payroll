# frozen_string_literal: true

# Staff API payloads for the Intake Match Review queue (#987). Dates of birth
# and bank numbers are masked like TaxClientPayload; the upload token digest
# never leaves the server.
module TaxIntakeSubmissionPayload
  MASKED_FIELDS = %w[date_of_birth spouse_dob].freeze

  module_function

  def summary(submission, matched_client: nil)
    payload = submission.payload.to_h
    {
      id: submission.id, status: submission.status, source: submission.source,
      first_name: payload["first_name"], last_name: payload["last_name"], email: payload["email"],
      tax_year: payload["tax_year"], submitted_at: submission.submitted_at.iso8601,
      matched_tax_client: (matched_client && { id: matched_client.id, display_name: matched_client.display_name }),
      tax_client_id: submission.tax_client_id, tax_return_id: submission.tax_return_id,
      upload_files_count: submission.upload_files_count, upload_bytes_total: submission.upload_bytes_total,
      upload_open: submission.upload_open?, reviewed_at: submission.reviewed_at&.iso8601,
      reviewed_by_id: submission.reviewed_by_id
    }
  end

  def detail(submission, matched_client:, documents:)
    summary(submission, matched_client: matched_client).merge(
      answers: answers(submission.payload.to_h),
      documents: documents.map { |document| TaxReturnDocumentPayload.summary(document) }
    )
  end

  def answers(payload)
    masked = payload.except(*TaxIntakeSubmission::BANK_FIELDS, *MASKED_FIELDS)
    MASKED_FIELDS.each do |field|
      masked[field] = TaxClientPayload.masked_date(payload[field]) if payload[field].present?
    end
    TaxIntakeSubmission::BANK_FIELDS.each do |field|
      masked[field] = TaxClientPayload.masked_number(payload[field]) if payload[field].present?
    end
    masked["dependents"] = Array(payload["dependents"]).map do |dependent|
      dependent.merge("date_of_birth" => TaxClientPayload.masked_date(dependent["date_of_birth"])).compact
    end.presence
    masked.compact
  end
end
