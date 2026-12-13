# frozen_string_literal: true

# Spec helpers for staged Public Personal Tax Intake (#987): an organization
# entitled to org.tax_practice with a published organization site, the
# website publishing and public intake switches, and the site's origin under
# a synthetic TENANT_SITES_BASE_DOMAIN.
module TaxIntakeSpecHelpers
  INTAKE_BASE_DOMAIN = "sites-platform.example.test"

  def with_intake_base_domain
    original = ENV.fetch("TENANT_SITES_BASE_DOMAIN", nil)
    ENV["TENANT_SITES_BASE_DOMAIN"] = INTAKE_BASE_DOMAIN
    yield
  ensure
    original.nil? ? ENV.delete("TENANT_SITES_BASE_DOMAIN") : ENV["TENANT_SITES_BASE_DOMAIN"] = original
  end

  def intake_entitle!(organization)
    TenantScope.as_system(reason: "Spec Tax entitlement") do
      OrganizationEntitlement.create!(organization: organization, effective_on: PayrollBusinessClock.today, version: 1,
        enforcement_mode: "enforced", enabled_module_keys: %w[org.tax_practice], limits: {}, reason: "Spec intake entitlement")
    end
  end

  def intake_switch_on!(organization, key)
    TenantScope.as_system(reason: "Spec intake switch") do
      OrganizationModuleSwitch.create!(organization: organization, key: key, turned_on_at: Time.current, checks: {})
    end
  end

  # A published organization site offering public intake; returns its origin.
  def intake_site!(organization, label:, entitle: true)
    intake_entitle!(organization) if entitle
    intake_switch_on!(organization, OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY)
    intake_switch_on!(organization, OrganizationModuleSwitch::TAX_PRACTICE_PUBLIC_INTAKE_KEY)
    TenantScope.with_website_org(organization.id) do
      site = TenantSite.create!(organization: organization, site_host_label: label, template_key: "accounting_tax_firm",
        status: "draft")
      site.update!(status: "published", first_published_at: Time.current)
    end
    "https://#{label}.sites.#{INTAKE_BASE_DOMAIN}"
  end

  def intake_answers(**overrides)
    {
      first_name: "Sample", last_name: "Filer", email: "sample.filer@example.test", phone: "671-555-0100",
      date_of_birth: "1985-04-12", filing_status: "single", tax_year: Date.current.year - 1, notice_acknowledged: true,
      wants_direct_deposit: true, bank_routing_number: "123456780", bank_account_number: "000123456789",
      bank_account_type: "checking"
    }.merge(overrides)
  end

  def intake_pdf(bytes: "%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\ntrailer\n<< /Root 1 0 R >>\n%%EOF\n".b, name: "w2.pdf")
    file = Tempfile.new([ "intake", File.extname(name) ], binmode: true)
    file.write(bytes)
    file.flush
    Rack::Test::UploadedFile.new(file.path, "application/pdf", true, original_filename: name)
  end

  def intake_submission(organization, id)
    TenantScope.with_tax_staff(organization.id) { TaxIntakeSubmission.find(id) }
  end

  def intake_documents(organization, id)
    TenantScope.with_tax_staff(organization.id) { TaxReturnDocument.where(tax_intake_submission_id: id).order(:id).to_a }
  end
end

RSpec.configure do |config|
  config.include TaxIntakeSpecHelpers, type: :request
  config.include TaxIntakeSpecHelpers, type: :job
end
