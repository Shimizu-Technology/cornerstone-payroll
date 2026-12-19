# frozen_string_literal: true

class W9ReviewDetails
  CLASSIFICATION_LABELS = {
    "individual_sole_proprietor" => "Individual / sole proprietor",
    "c_corporation" => "C corporation",
    "s_corporation" => "S corporation",
    "partnership" => "Partnership",
    "trust_estate" => "Trust / estate",
    "llc" => "Limited liability company (LLC)",
    "other" => "Other"
  }.freeze

  def initialize(review_request, actor:)
    @review = review_request
    @actor = actor
    @submission = review_request.submission
    @employee = review_request.employee
  end

  def summary
    {
      id: @review.id,
      employee_id: @review.employee_id,
      employee_name: @employee.display_name,
      company_name: @review.company.name,
      status: @review.status,
      source: @submission.source,
      form_revision: @submission.form_revision,
      received_on: @submission.received_on.iso8601,
      tin_type: @submission.tin_type,
      masked_tin: @submission.masked_tin,
      backup_withholding_item2_struck: @submission.backup_withholding_item2_struck?,
      applied_for: @submission.applied_for?,
      tin_follow_up_due_on: @review.tin_follow_up_due_on&.iso8601,
      follow_up_overdue: @review.follow_up_overdue?,
      flags: flags,
      created_at: @review.created_at.iso8601
    }
  end

  def detail
    summary.merge(
      can_review: can_review?,
      can_apply: can_apply?,
      apply_blocked_reason: (W9ReviewDecision::STAFF_REVIEW_ONLY if can_review? && !can_apply?),
      can_download_agency_copy: can_download_agency_copy?,
      tin_replacement: tin_replacement,
      tin_replacement_unavailable: tin_replacement_unavailable?,
      tin_match_status: (TinMatchStatus.for(@employee) if staff_viewer?),
      signed_form_upload_id: @submission.signed_form_upload_id,
      can_download_scan: can_download_scan?,
      typed_name: @submission.typed_name,
      signer_title: @submission.signer_title,
      signed_at: @submission.signed_at&.utc&.iso8601,
      auth_method: @submission.auth_method,
      verified_at: @submission.verified_at&.utc&.iso8601,
      payload_sha256: @submission.payload_sha256,
      ceremony_digest: @submission.ceremony_digest,
      access_events_count: Array(@submission.access_events).size,
      reviewed_by_name: @review.reviewed_by&.name,
      reviewed_at: @review.reviewed_at&.utc&.iso8601,
      applied_at: @review.applied_at&.utc&.iso8601,
      review_reason_code: @review.review_reason_code,
      review_reason_label: W9Digital::INVALID_REASONS[@review.review_reason_code],
      review_notes: @review.review_notes,
      form: form_fields,
      proposed_name: W9ReviewIdentity.proposed_name(@employee, @submission),
      paper_profile: @submission.paper_upload? ? W9ReviewIdentity.paper_profile(@employee) : nil,
      comparison: comparison_rows
    )
  end

  private

  def can_review?
    return @can_review if defined?(@can_review)

    @can_review = @review.reviewable_by?(@actor)
  end

  def can_apply?
    can_review? && @review.approvable_by?(@actor)
  end

  def can_download_agency_copy?
    return false if @submission.paper_upload?

    EmployeeTaxIdHistory.full_copy_allowed?(@actor, @review.company)
  end

  def can_download_scan?
    !@actor&.client? || ClientManagerPolicy.scan_copy_denial(@actor, @review.company).nil?
  end

  def staff_viewer?
    @actor.present? && !@actor.client?
  end

  # Both last fours when applying this W-9 would replace a different taxpayer
  # ID on file (W9ApplyGuards). The comparison uses the W-9's keyed
  # fingerprint, never its TIN.
  def tin_replacement
    return @tin_replacement if defined?(@tin_replacement)

    @tin_replacement_unavailable = false
    @tin_replacement = begin
      if @review.pending? && !@submission.paper_upload? && !@submission.applied_for?
        current = @employee.form_1099_tin
        if current && W9ApplyGuards.replaces_tin?(@employee, @submission)
          {
            current_masked_tin: W9TinFingerprint.mask_tin(current[:type].downcase, current[:digits].last(4)),
            proposed_masked_tin: @submission.masked_tin,
            on_file_version: W9ApplyGuards.on_file_version(@employee)
          }
        end
      end
    rescue KeyError
      # The fingerprint key can't be read, so the review can't tell whether
      # this W-9 replaces the TIN on file. Staff are told; Apply refuses with
      # 503 if it does (W9ApplyGuards).
      @tin_replacement_unavailable = true
      nil
    end
  end

  def tin_replacement_unavailable?
    tin_replacement
    @tin_replacement_unavailable
  end

  def flags
    items = []
    items << "Backup withholding (Part II item 2 struck)" if @submission.backup_withholding_item2_struck?
    if @submission.applied_for?
      items << (@review.follow_up_overdue? ? "Applied For — taxpayer ID overdue" : "Applied For — awaiting taxpayer ID")
    end
    items << "Paper W-9 scan" if @submission.paper_upload?
    items << "Foreign partners / owners / beneficiaries (Line 3b)" if @submission.payload["line3b_foreign_partners"] == true
    items << "A complete W-9 is already on file" if @submission.applied_for? && @employee.w9_on_file? && @review.pending?
    items
  end

  def form_fields
    return nil if @submission.paper_upload?

    p = @submission.payload
    {
      line1_name: p["line1_name"],
      line2_business_name: p["line2_business_name"],
      line3a_tax_classification: p["line3a_tax_classification"],
      line3a_tax_classification_label: CLASSIFICATION_LABELS[p["line3a_tax_classification"]] || p["line3a_tax_classification"],
      line3a_llc_tax_code: p["line3a_llc_tax_code"],
      line3a_other_description: p["line3a_other_description"],
      line3b_foreign_partners: p["line3b_foreign_partners"] == true,
      line4_exempt_payee_code: p["line4_exempt_payee_code"],
      line4_fatca_exemption_code: p["line4_fatca_exemption_code"],
      line5_address: p["line5_address"],
      line6_city: p["line6_city"],
      line6_state: p["line6_state"],
      line6_zip: p["line6_zip"],
      line7_account_numbers: p["line7_account_numbers"],
      tin_type: p["tin_type"],
      masked_tin: @submission.masked_tin,
      backup_withholding_item2_struck: p["backup_withholding_item2_struck"] == true
    }
  end

  def comparison_rows
    return [
      { label: "W-9 on file", before: @employee.w9_on_file? ? "Yes" : "No", after: "Yes (paper scan)" }
    ] if @submission.paper_upload?
    return applied_for_comparison_rows if @submission.applied_for?

    p = @submission.payload
    current_tin = @employee.form_1099_tin
    before_tin = current_tin ? W9TinFingerprint.mask_tin(current_tin[:type].downcase, current_tin[:digits].last(4)) : "None"
    before_address = [ @employee.address_line1, @employee.city, @employee.state, @employee.zip ].compact_blank.join(", ").presence || "None"
    after_address = [ p["line5_address"], p["line6_city"], p["line6_state"], p["line6_zip"] ].compact_blank.join(", ")
    business_name = if @submission.tin_type == "ein"
      p["line1_name"]
    else
      p["line2_business_name"]
    end

    [
      { label: "Line 1 legal name", before: @employee.business_contractor? ? (@employee.business_name.presence || @employee.full_name) : @employee.full_name, after: p["line1_name"] },
      { label: "Business / DBA name", before: @employee.business_name.presence || "None", after: business_name.presence || "None" },
      { label: "Taxpayer ID (masked)", before: before_tin, after: @submission.masked_tin },
      { label: "Mailing address", before: before_address, after: after_address },
      { label: "W-9 on file", before: @employee.w9_on_file? ? "Yes" : "No", after: "Yes" }
    ]
  end

  def applied_for_comparison_rows
    return [] unless @review.pending?

    rows = []
    rows << { label: "W-9 on file", before: "Yes", after: "No" } if @employee.w9_on_file?
    if @employee.employee_document_requirements.linked_contractor_tax_forms.exists?
      rows << { label: "Signed contractor tax form", before: "Verified", after: "Missing" }
    end
    rows
  end
end
