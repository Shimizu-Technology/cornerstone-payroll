# frozen_string_literal: true

require "rails_helper"

RSpec.describe TaxComplianceTemplate do
  let(:organization) { create(:organization) }
  let(:admin) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_tct_model_admin") }

  describe "DEFAULTS and Rev. Proc. 2013-14 linter" do
    it "ships verified 2026.12.1 defaults for all 6 template keys that pass the linter cleanly" do
      expect(described_class::DEFAULTS.keys).to match_array(%w[
        payroll_entity_link advisory_cross_service third_party_disclosure
        portal_third_party_access public_intake_notice auxiliary_contractor_notice
      ])

      described_class::TEMPLATE_KEYS.each do |key|
        template = described_class.builtin_default_for(organization: organization, template_key: key)
        expect(template.version).to eq("2026.12.1")
        expect(template.source).to eq("builtin_default")
        expect(template.body_sha256).to eq(described_class.canonical_sha256(template.body_text))
        expect(TaxComplianceTemplateLinter.validate(template)).to eq([]), "Expected default #{key} to pass linter"
      end

      contractor_text = described_class::DEFAULTS.fetch("auxiliary_contractor_notice")[:body_text]
      expect(contractor_text).to include("301.7216-2(d)(2)", "7216", "6713", "$100,000", "$50,000")
    end

    it "rejects Use consent templates missing mandatory §5.04(1)(c) or TIGTA statements, or mixing Disclosure wording" do
      base = described_class::DEFAULTS.fetch("payroll_entity_link")[:body_text]
      missing_tigta = described_class.new(
        organization: organization,
        template_key: "payroll_entity_link",
        consent_kind: "use",
        body_text: base.sub(/If you believe your tax return information.*$/m, "")
      )
      expect(TaxComplianceTemplateLinter.validate(missing_tigta)).to include(a_string_matching(/TIGTA/))

      mixed_disclosure = described_class.new(
        organization: organization,
        template_key: "payroll_entity_link",
        consent_kind: "use",
        body_text: "#{base}\nWe may disclose your tax return information to third parties."
      )
      expect(TaxComplianceTemplateLinter.validate(mixed_disclosure)).to include(a_string_matching(/Disclosure-specific/))
    end

    it "rejects Disclosure consent templates missing §5.04(1)(a)/(b), TIGTA, or {{recipient_name}}" do
      base = described_class::DEFAULTS.fetch("third_party_disclosure")[:body_text]
      missing_recipient = described_class.new(
        organization: organization,
        template_key: "third_party_disclosure",
        consent_kind: "disclosure",
        body_text: base.gsub("{{recipient_name}}", "Someone")
      )
      expect(TaxComplianceTemplateLinter.validate(missing_recipient)).to include(a_string_matching(/\{\{recipient_name\}\}/))

      missing_non_protection = described_class.new(
        organization: organization,
        template_key: "third_party_disclosure",
        consent_kind: "disclosure",
        body_text: base.sub(/Federal law may not protect[^.]+\./, "")
      )
      expect(TaxComplianceTemplateLinter.validate(missing_non_protection)).to include(a_string_matching(/5\.04\(1\)\(a\)/))
    end

    it "rejects bundling §7216 consent form boilerplate into public_intake_notice" do
      bundled = described_class.new(
        organization: organization,
        template_key: "public_intake_notice",
        consent_kind: nil,
        body_text: "Federal law requires this consent form be provided to you. Welcome to intake."
      )
      expect(TaxComplianceTemplateLinter.validate(bundled)).to include(a_string_matching(/5\.01/))
    end
  end

  describe ".effective_for and #publish!" do
    it "falls back to builtin_default, then publishes atomically, supersedes prior active, and writes tax_audit_logs" do
      TenantScope.with_tax_staff(organization.id) do
        effective = described_class.effective_for(organization: organization, template_key: "advisory_cross_service")
        expect(effective.source).to eq("builtin_default")
        expect(effective.version).to eq("2026.12.1")

        default_body = described_class::DEFAULTS.fetch("advisory_cross_service")[:body_text]
        v1 = described_class.create!(
          organization: organization,
          template_key: "advisory_cross_service",
          version: "2026.12.2",
          title: "Advisory Consent v2",
          body_text: "#{default_body}\r\n\r\nFirm addendum.",
          created_by: admin
        )
        expect(v1.body_sha256).to eq(described_class.canonical_sha256(v1.body_text))
        expect(v1.default_expiry_days).to eq(365)

        v1.publish!(actor: admin, change_note: "Firm advisory addendum")
        expect(v1.reload).to have_attributes(status: "active", published_by_id: admin.id, change_note: "Firm advisory addendum")
        expect(described_class.effective_for(organization: organization, template_key: "advisory_cross_service").id).to eq(v1.id)
        expect(TaxAuditLog.where(organization_id: organization.id).last).to have_attributes(
          event_category: "mutation",
          resource_type: "TaxComplianceTemplate",
          resource_id: v1.id.to_s
        )

        v2 = described_class.create!(
          organization: organization,
          template_key: "advisory_cross_service",
          version: "2026.12.3",
          title: "Advisory Consent v3",
          body_text: "#{default_body}\nUpdated advisory addendum.",
          created_by: admin
        )
        v2.publish!(actor: admin, change_note: "Clarified scope")

        expect(v1.reload.status).to eq("superseded")
        expect(v1.superseded_at).to be_present
        expect(v2.reload).to have_attributes(status: "active", supersedes_id: v1.id)
      end
    end

    it "refuses publishing without a change_note or when linter fails" do
      TenantScope.with_tax_staff(organization.id) do
        bad_draft = described_class.create!(
          organization: organization,
          template_key: "payroll_entity_link",
          version: "2026.12.2",
          title: "Incomplete Use Consent",
          body_text: "Short invalid consent text.",
          created_by: admin
        )

        expect {
          bad_draft.publish!(actor: admin, change_note: "")
        }.to raise_error(ActiveRecord::RecordInvalid)
        expect(bad_draft.errors[:change_note]).to be_present

        expect {
          bad_draft.publish!(actor: admin, change_note: "Attempted publish")
        }.to raise_error(ActiveRecord::RecordInvalid)
        expect(bad_draft.errors[:body_text]).to include(a_string_matching(/5\.04\(1\)\(c\)/))
        expect(bad_draft.reload.status).to eq("draft")
      end
    end

    it "requires statutory IRC §7216 and §6713 references, not incidental numeric substrings, on auxiliary_contractor_notice" do
      invalid = described_class.new(
        organization: organization,
        template_key: "auxiliary_contractor_notice",
        body_text: "Ticket 172160 and batch 167130 were processed."
      )
      expect(TaxComplianceTemplateLinter.validate(invalid)).to include(a_string_matching(/7216.*6713/))

      valid = described_class.new(
        organization: organization,
        template_key: "auxiliary_contractor_notice",
        body_text: "Work is subject to IRC §7216 and IRC §6713 restrictions."
      )
      expect(TaxComplianceTemplateLinter.validate(valid)).to be_empty
    end
  end
end
