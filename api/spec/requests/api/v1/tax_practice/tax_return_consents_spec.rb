# frozen_string_literal: true

require "rails_helper"

# p2.07 (#974): IRS §7216 consents behind TaxPractice::BaseController. Staff
# record offline Use or Disclosure consents backed by a clean signed document
# in the Tax Documents Vault, read and revoke them, and every request lands
# in tax_audit_logs (never Payroll's audit_logs).
RSpec.describe "Api::V1::TaxPractice::TaxReturnConsents", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:other_org) { create(:organization) }
  let(:preparer) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_consent_preparer") }
  let!(:client) do
    as_tax_staff(organization) { TaxClient.create!(organization: organization, client_type: "business", business_name: "Sample Kitchen LLC") }
  end
  let!(:tax_return) { as_tax_staff(organization) { TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2026) } }
  let!(:evidence) { clean_tax_document!(tax_return) }
  let(:consents_path) { "/api/v1/tax_practice/clients/#{client.id}/consents" }
  let(:granted_at) { 2.hours.ago.change(usec: 0) }
  let(:valid_consent) do
    { consent_kind: "use", purpose_key: "payroll_entity_link", disclosure_version: "2026.1", disclosure_text_sha256: "D" * 64,
      signer_name: "Signer Sample", signature_evidence_document_id: evidence.id, granted_at: granted_at.iso8601,
      copy_delivered_at: granted_at.iso8601, copy_delivery_channel: "email" }
  end

  around do |example|
    original = ENV.fetch("REQUIRE_MFA", nil)
    ENV["REQUIRE_MFA"] = "false"
    example.run
  ensure
    original.nil? ? ENV.delete("REQUIRE_MFA") : ENV["REQUIRE_MFA"] = original
  end

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    tax_workspace_on!(organization)
    tax_grant!(preparer, organization)
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def record!(consent = valid_consent)
    post consents_path, headers: tax_sign_in(preparer), params: { consent: consent }, as: :json
  end

  def stored_consents
    as_tax_staff(organization) { TaxReturnConsent.where(tax_client_id: client.id).order(:id).to_a }
  end

  it "records an offline Use consent with a one-year default expiry and audits it in tax_audit_logs only" do
    payroll_before = payroll_audit_actions
    record!
    expect(response).to have_http_status(:created), response.body
    body = response.parsed_body.fetch("consent")
    expect(body).to include("consent_kind" => "use", "purpose_key" => "payroll_entity_link", "signature_method" => "staff_offline",
      "signature_evidence_document_id" => evidence.id, "disclosure_text_sha256" => "d" * 64, "status" => "active", "active" => true,
      "recipient_name" => nil, "copy_delivery_channel" => "email", "created_by_id" => preparer.id)
    expect(Time.iso8601(body.fetch("expires_at"))).to eq(granted_at + 1.year)

    entry = tax_audit_entries.last
    expect(entry).to have_attributes(event_category: "mutation", outcome: "success", resource_type: "TaxReturnConsent",
      resource_id: body.fetch("id").to_s, tax_client_id: client.id, organization_id: organization.id)
    expect(entry.metadata).to include("consent_kind" => "use", "purpose_key" => "payroll_entity_link",
      "evidence_document_id" => evidence.id, "created" => true)
    expect(entry.metadata.to_json).not_to include("Signer Sample")
    expect(payroll_audit_actions).to eq(payroll_before)
  end

  it "records a Disclosure consent scoped to one return, naming its recipient" do
    record!(valid_consent.merge(consent_kind: "disclosure", purpose_key: "third_party_disclosure", recipient_name: "Recipient Bank",
      tax_return_id: tax_return.id, expires_at: (granted_at + 90.days).iso8601))
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.fetch("consent")).to include("recipient_name" => "Recipient Bank", "tax_return_id" => tax_return.id,
      "expires_at" => (granted_at + 90.days).iso8601)
    expect(tax_audit_entries.last.metadata.to_json).not_to include("Recipient Bank")
  end

  it "refuses a combined Use and Disclosure consent in any shape, and audits each refusal" do
    [ %w[use disclosure], "use_and_disclosure", "both", "use,disclosure" ].each do |kind|
      record!(valid_consent.merge(consent_kind: kind))
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "tax_consent_combined_refused")
      expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 422)
      expect(tax_audit_entries.last.metadata).to include("code" => "tax_consent_combined_refused", "invalid_fields" => [ "consent_kind" ])
    end
    expect(stored_consents).to be_empty
  end

  it "refuses an offline consent without a clean signed document of the same client" do
    other_client = as_tax_staff(organization) { TaxClient.create!(organization: organization, first_name: "Other", last_name: "Sample") }
    other_return = as_tax_staff(organization) { TaxReturn.create!(organization: organization, tax_client: other_client, tax_year: 2026) }
    other_document = clean_tax_document!(other_return)
    pending = clean_tax_document!(tax_return, status: "pending")

    record!(valid_consent.except(:signature_evidence_document_id))
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "tax_consent_signature_evidence_required")
    [ pending.id, other_document.id, 2**63, "abc" ].each do |document_id|
      record!(valid_consent.merge(signature_evidence_document_id: document_id))
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "tax_consent_signature_evidence_invalid")
    end
    record!(valid_consent.merge(signature_method: "portal_esign"))
    expect(response.parsed_body).to include("code" => "tax_consent_portal_esign_only_from_portal")
    expect(stored_consents).to be_empty
    expect(tax_audit_entries.last(7).map(&:outcome)).to all(eq("denied"))
  end

  it "refuses mismatched kinds, a Use recipient, a missing Disclosure recipient and a scoped payroll link" do
    { { consent_kind: "disclosure" } => "consent_kind", { recipient_name: "Someone" } => "recipient_name",
      { consent_kind: "disclosure", purpose_key: "third_party_disclosure" } => "recipient_name",
      { tax_year: 2026 } => "base", { granted_at: 1.day.from_now.iso8601 } => "granted_at",
      { expires_at: 1.year.ago.iso8601 } => "expires_at", { expires_at: "not-a-date" } => "expires_at",
      { disclosure_text_sha256: "short" } => "disclosure_text_sha256" }
      .each do |change, field|
        record!(valid_consent.merge(change))
        expect(response).to have_http_status(:unprocessable_content), "#{change}: #{response.body}"
        expect(response.parsed_body).to include("code" => "tax_consent_invalid")
        expect(tax_audit_entries.last.metadata.fetch("invalid_fields")).to include(field)
      end
    record!(valid_consent.merge(consent_kind: "disclosure", purpose_key: "third_party_disclosure", recipient_name: "Bank",
      tax_return_id: 2**63 - 1))
    expect(response.parsed_body).to include("code" => "tax_consent_invalid")
    expect(stored_consents).to be_empty
  end

  it "never lets one signed document back both a Use and a Disclosure consent, audited" do
    disclosure = valid_consent.merge(consent_kind: "disclosure", purpose_key: "third_party_disclosure", recipient_name: "Recipient Bank")
    record!
    expect(response).to have_http_status(:created)
    record!(valid_consent.merge(purpose_key: "advisory_cross_service"))
    expect(response).to have_http_status(:created)

    record!(disclosure)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "tax_consent_evidence_kind_conflict")
    expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 422)
    expect(tax_audit_entries.last.metadata).to include("code" => "tax_consent_evidence_kind_conflict",
      "invalid_fields" => [ "signature_evidence_document" ])

    # A consent that slips past the model check meets the database guard.
    allow_any_instance_of(TaxReturnConsent).to receive(:evidence_backs_other_kind?).and_return(false)
    record!(disclosure)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "tax_consent_evidence_kind_conflict")
    expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 422)
    expect(tax_audit_entries.last.metadata).to include("invalid_fields" => [ "signature_evidence_document_id" ])
    expect(stored_consents.map(&:consent_kind)).to eq(%w[use use])

    # Its own signed document records the Disclosure consent.
    record!(disclosure.merge(signature_evidence_document_id: clean_tax_document!(tax_return).id))
    expect(response).to have_http_status(:created)
  end

  it "lists and shows consents with status filters, audited, and hides other organizations' consents" do
    active = tax_consent!(client, evidence)
    expired = tax_consent!(client, evidence, purpose: "advisory_cross_service", granted_at: 2.years.ago, expires_at: 1.year.ago)
    revoked = tax_consent!(client, evidence, purpose: "advisory_cross_service")
    as_tax_staff(organization) { revoked.revoke!(actor: preparer, reason: "Taxpayer request") }

    get consents_path, headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("consents").pluck("id", "status")).to eq([ [ revoked.id, "revoked" ], [ expired.id, "expired" ],
      [ active.id, "active" ] ])
    { "active" => [ active.id ], "expired" => [ expired.id ], "revoked" => [ revoked.id ] }.each do |status, ids|
      get consents_path, headers: tax_sign_in(preparer), params: { status: status }
      expect(response.parsed_body.fetch("consents").pluck("id")).to eq(ids)
    end
    get consents_path, headers: tax_sign_in(preparer), params: { per_page: 1 }
    expect(response.parsed_body.dig("meta", "next_after_id")).to eq(revoked.id)
    get consents_path, headers: tax_sign_in(preparer), params: { status: "pending" }
    expect(response).to have_http_status(:unprocessable_content)

    get "#{consents_path}/#{active.id}", headers: tax_sign_in(preparer)
    expect(response.parsed_body.fetch("consent")).to include("id" => active.id, "esign_metadata_recorded" => false)
    expect(response.parsed_body.to_json).not_to include("signer_ip_hash", "signer_user_agent")
    expect(tax_audit_entries.last).to have_attributes(event_category: "read", outcome: "success", resource_id: active.id.to_s)

    other_staff = create(:user, organization: other_org, company: nil, role: :tax_only, clerk_id: "user_consent_other")
    tax_workspace_on!(other_org)
    tax_grant!(other_staff, other_org)
    get "#{consents_path}/#{active.id}", headers: tax_sign_in(other_staff)
    expect(response).to have_http_status(:not_found)
    get "#{consents_path}/#{2**63}", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:not_found)
    expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 404)
  end

  it "revokes once; a second or concurrent revoke is an audited 409, never a 500" do
    consent = tax_consent!(client, evidence)
    post "#{consents_path}/#{consent.id}/revoke", headers: tax_sign_in(preparer), params: { reason: "Taxpayer request" }, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("consent")).to include("status" => "revoked", "revoked_by_id" => preparer.id,
      "revocation_reason" => "Taxpayer request")
    expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "success")
    expect(tax_audit_entries.last.metadata).to include("revoked" => true)

    post "#{consents_path}/#{consent.id}/revoke", headers: tax_sign_in(preparer), as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "tax_consent_already_revoked")
    expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 409)

    # A revoke that commits between set_consent and lock! is the same 409.
    racing = tax_consent!(client, evidence, purpose: "advisory_cross_service")
    allow_any_instance_of(TaxReturnConsent).to receive(:lock!).and_wrap_original do |original, *args|
      TaxReturnConsent.where(id: racing.id).update_all(revoked_at: Time.current)
      original.call(*args)
    end
    post "#{consents_path}/#{racing.id}/revoke", headers: tax_sign_in(preparer), as: :json
    expect(response).to have_http_status(:conflict)
    expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 409)
    expect(tax_audit_entries.last.metadata).to include("code" => "tax_consent_already_revoked")
  end

  it "withholds the change (503) when its audit entry can't be written" do
    allow(TaxAuditLog).to receive(:append!).and_raise(ActiveRecord::StatementInvalid, "audit down")
    record!
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body).to include("code" => "tax_audit_unavailable")
    expect(stored_consents).to be_empty

    allow(TaxAuditLog).to receive(:append!).and_call_original
    consent = tax_consent!(client, evidence)
    allow(TaxAuditLog).to receive(:append!).and_raise(ActiveRecord::StatementInvalid, "audit down")
    post "#{consents_path}/#{consent.id}/revoke", headers: tax_sign_in(preparer), as: :json
    expect(response).to have_http_status(:service_unavailable)
    expect(stored_consents.sole.revoked_at).to be_nil
  end

  describe "a consent signed on paper (p2.57)" do
    def firm_form(version:, status: "active", **attributes)
      as_tax_staff(organization) do
        body = "#{TaxComplianceTemplate::DEFAULTS.fetch('payroll_entity_link').fetch(:body_text)}\nForm #{version}"
        TaxComplianceTemplate.create!({ organization: organization, template_key: "payroll_entity_link", version: version, status: status,
          title: "Sample form #{version}", change_note: "Spec form", consent_kind: "use", body_text: body,
          body_sha256: TaxComplianceTemplate.canonical_sha256(body), effective_at: (Time.current unless status == "draft") }.merge(attributes))
      end
    end

    # The start of a Guam day, as the page sends the day signed. "2 hours ago" is yesterday just after midnight.
    def day(offset) = (PayrollBusinessClock.today + offset).in_time_zone("Pacific/Guam")

    let(:own_form_consent) do
      valid_consent.except(:disclosure_version, :disclosure_text_sha256).merge(granted_at: day(0).iso8601, copy_delivered_at: day(0).iso8601)
    end

    it "takes the version and wording from the firm's own form, never from the request" do
      form = firm_form(version: "2027.1")
      draft = firm_form(version: "2027.2-draft", status: "draft")

      get consents_path, headers: tax_sign_in(preparer)
      options = response.parsed_body.fetch("firm_forms").select { |row| row["purpose_key"] == "payroll_entity_link" }
      expect(options.pluck("version")).to eq([ "2027.1", TaxComplianceTemplate::DEFAULT_VERSION ])
      expect(options.pluck("builtin")).to eq([ false, true ])

      record!(own_form_consent.merge(firm_form_id: form.id, firm_form_chosen: true, disclosure_text_sha256: "e" * 64,
        disclosure_version: "other"))
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.fetch("consent")).to include("disclosure_version" => "2027.1",
        "disclosure_text_sha256" => form.body_sha256, "paper_on_file" => false)

      record!(own_form_consent.merge(firm_form_id: draft.id))
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "tax_consent_form_unknown")
    end

    it "accepts the signed paper in the firm's file instead of a scan, says so on the record, and asks for one or the other" do
      paper = own_form_consent.except(:signature_evidence_document_id).merge(firm_form_id: "builtin")
      record!(paper)
      expect(response.parsed_body).to include("code" => "tax_consent_signature_evidence_required")

      record!(paper.merge(paper_on_file: true, signature_evidence_document_id: evidence.id))
      expect(response.parsed_body).to include("code" => "tax_consent_invalid")

      record!(paper.merge(paper_on_file: true))
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.fetch("consent")).to include("paper_on_file" => true, "signature_evidence_document_id" => nil,
        "status" => "active", "signer_name" => "Signer Sample")
      expect(tax_audit_entries.last.metadata).to include("paper_on_file" => true, "firm_form" => true)
      expect { as_tax_staff(organization) { TaxReturnConsent.where(paper_on_file: true).update_all(paper_on_file: false) } }
        .to raise_error(ActiveRecord::StatementInvalid)
    end

    it "keeps the built-in wording apart from a firm form with the same version, each used from its own day" do
      own = firm_form(version: TaxComplianceTemplate::DEFAULT_VERSION, effective_at: day(-10) + 9.hours)
      get consents_path, headers: tax_sign_in(preparer)
      options = response.parsed_body.fetch("firm_forms").select { |row| row["purpose_key"] == "payroll_entity_link" }
      expect(options.map { |row| row.values_at("id", "version", "builtin") }).to eq([
        [ own.id.to_s, TaxComplianceTemplate::DEFAULT_VERSION, false ], [ "builtin", TaxComplianceTemplate::DEFAULT_VERSION, true ] ])
      # The built-in wording was in use until the firm's own form took over.
      expect(options.last).to include("in_use_from" => nil, "in_use_until" => own.effective_at.iso8601)

      paper = own_form_consent.except(:signature_evidence_document_id).merge(paper_on_file: true)
      { "builtin" => TaxComplianceTemplate::DEFAULTS.fetch("payroll_entity_link").fetch(:body_sha256), own.id => own.body_sha256 }.each do |id, sha|
        record!(paper.merge(firm_form_id: id))
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.fetch("consent")).to include("disclosure_text_sha256" => sha)
      end

      before_it = { granted_at: day(-11).iso8601, copy_delivered_at: day(-11).iso8601 }
      record!(paper.merge(before_it, firm_form_id: own.id))
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "tax_consent_form_too_new",
        "error" => "Your firm started using that form after the day they signed. Choose the form they signed")
      # Signed earlier on the day it came into use is fine, and so is the earlier wording.
      record!(paper.merge(granted_at: day(-10).iso8601, copy_delivered_at: day(-10).iso8601, firm_form_id: own.id,
        firm_form_chosen: true))
      expect(response).to have_http_status(:created), response.body
      record!(paper.merge(before_it, firm_form_id: "builtin"))
      expect(response).to have_http_status(:created), response.body
    end

    it "asks which form was signed when more than one was in use that day, and never assumes" do
      first = firm_form(version: "2027.1", status: "superseded", effective_at: day(-10) + 9.hours, superseded_at: day(-5) + 14.hours)
      second = firm_form(version: "2027.2", effective_at: day(-5) + 14.hours)
      get consents_path, headers: tax_sign_in(preparer)
      options = response.parsed_body.fetch("firm_forms").select { |row| row["purpose_key"] == "payroll_entity_link" }
      # Enough to tell them apart: when each was used, and what it says.
      expect(options.pluck("in_use_from")).to eq([ second.effective_at.iso8601, first.effective_at.iso8601, nil ])
      expect(options.first.fetch("body_text")).to end_with("Form 2027.2")

      paper = own_form_consent.except(:signature_evidence_document_id).merge(paper_on_file: true)
      on = ->(offset) { { granted_at: day(offset).iso8601, copy_delivered_at: day(offset).iso8601 } }
      { -5 => first, -10 => first }.each do |offset, form|
        record!(paper.merge(on.call(offset), firm_form_id: form.id))
        expect(response).to have_http_status(:unprocessable_content), response.body
        expect(response.parsed_body).to include("code" => "tax_consent_form_not_chosen",
          "error" => "More than one version of your form was in use the day they signed. Choose the one they signed")
        record!(paper.merge(on.call(offset), firm_form_id: form.id, firm_form_chosen: true))
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.fetch("consent")).to include("disclosure_version" => form.version)
      end
      # One form that day needs no question.
      record!(paper.merge(on.call(-7), firm_form_id: first.id))
      expect(response).to have_http_status(:created), response.body
      record!(paper.merge(on.call(-4), firm_form_id: second.id))
      expect(response).to have_http_status(:created), response.body
      # Saying nothing at all on such a day gets the same question.
      record!(paper.merge(on.call(-5)))
      expect(response.parsed_body).to include("code" => "tax_consent_form_not_chosen")
    end

    # 13:55 and 14:05 UTC on December 31 are one UTC day, and two Guam days and years.
    { "just before" => [ Time.utc(2026, 12, 31, 13, 55), Date.new(2026, 12, 31) ],
      "just after" => [ Time.utc(2026, 12, 31, 14, 5), Date.new(2027, 1, 1) ] }.each do |label, (now, today)|
      it "counts the form's first day, the day signed and today in Guam, #{label} midnight there" do
        travel_to(now) do
          expect(PayrollBusinessClock.today).to eq(today)
          paper = own_form_consent.except(:signature_evidence_document_id).merge(paper_on_file: true)
          on = ->(date) { { granted_at: date.in_time_zone("Pacific/Guam").iso8601, copy_delivered_at: date.in_time_zone("Pacific/Guam").iso8601 } }
          form = firm_form(version: "midnight", effective_at: now)

          # First used today, so a paper signed today can be it, whatever day it still is in UTC.
          record!(paper.merge(on.call(today), firm_form_id: form.id, firm_form_chosen: true))
          expect(response).to have_http_status(:created), response.body
          # The built-in wording was used today too, so nothing is assumed.
          record!(paper.merge(on.call(today), firm_form_id: form.id))
          expect(response.parsed_body).to include("code" => "tax_consent_form_not_chosen")

          # Yesterday in Guam only the built-in wording was in use.
          record!(paper.merge(on.call(today - 1), firm_form_id: form.id, firm_form_chosen: true))
          expect(response.parsed_body).to include("code" => "tax_consent_form_too_new")
          record!(paper.merge(on.call(today - 1), firm_form_id: "builtin"))
          expect(response).to have_http_status(:created), response.body

          # Tomorrow hasn't come. (Its first minutes count, for a computer whose clock runs a little fast.)
          tomorrow = (day(1) + 12.hours).iso8601
          record!(paper.merge(granted_at: tomorrow, copy_delivered_at: tomorrow, firm_form_id: form.id))
          expect(response).to have_http_status(:unprocessable_content), response.body
        end
      end
    end

    it "still asks for the wording of a different form" do
      record!(own_form_consent)
      expect(response).to have_http_status(:unprocessable_content)
      expect(tax_audit_entries.last.metadata.fetch("invalid_fields")).to include("disclosure_version", "disclosure_text_sha256")
    end
  end
end
