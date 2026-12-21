# frozen_string_literal: true

require "rails_helper"

# p3.07 (#988): public Contact, Interest, and Business Tax Inquiry forms for a
# published Universal Website, resolved from the browser Origin, redacted on
# ingest, rate limited, and stored INSERT-only. These run as the test owner;
# spec/security/website_public_forms_rls_spec.rb proves the same writes under
# the enforced payroll_app role.
RSpec.describe "Public Website forms", type: :request do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  let(:base_domain) { "sites-platform.example.test" }
  let(:path) { "/api/v1/public/website_forms" }
  let!(:organization) { create(:organization, name: "Harbor Tax Office", slug: "harbor-tax-#{SecureRandom.hex(3)}") }
  let!(:primary) { create(:company, organization: organization, name: "Harbor Primary") }
  let!(:client_company) { create(:company, organization: organization, name: "Reef Bakery Synthetic") }
  let!(:admin) { create(:user, organization: organization, company: primary, role: :super_admin) }
  let(:org_origin) { "https://harbor-tax.sites.#{base_domain}" }
  let(:company_origin) { "https://reef-bakery.sites.#{base_domain}" }

  around do |example|
    previous = ENV.fetch("TENANT_SITES_BASE_DOMAIN", nil)
    ENV["TENANT_SITES_BASE_DOMAIN"] = base_domain
    example.run
  ensure
    previous.nil? ? ENV.delete("TENANT_SITES_BASE_DOMAIN") : ENV["TENANT_SITES_BASE_DOMAIN"] = previous
  end

  before do
    organization.update!(primary_company: primary)
    RlsDatabase.reset_isolated_runtime_cache!
    TenantScope.as_system(reason: "Turn on Website publishing for the spec") do
      OrganizationModuleSwitch.create!(
        organization: organization, key: OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY,
        turned_on_at: Time.current, checks: {}
      )
      CompanyModuleSwitch.create!(
        company: client_company, key: ModuleSwitch::WEBSITE_PUBLISHING_KEY,
        turned_on_at: Time.current, turned_on_by: admin, checks: []
      )
    end
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  let!(:org_site) do
    TenantScope.with_website_org(organization.id) do
      TenantSite.create!(
        organization: organization, site_host_label: "harbor-tax", template_key: "accounting_tax_firm",
        status: "published", first_published_at: Time.current,
        branding: { "display_name" => "Harbor Tax Office", "contact_email" => "office@harbor-tax.example.test" }
      )
    end
  end

  let!(:company_site) do
    TenantScope.with_website_company(organization.id, client_company.id) do
      TenantSite.create!(
        organization: organization, company: client_company, site_host_label: "reef-bakery",
        template_key: "employer_business", status: "published", first_published_at: Time.current,
        branding: { "display_name" => "Reef Bakery", "contact_email" => "hello@reef-bakery.example.test" }
      )
    end
  end

  def org_submissions
    TenantScope.with_website_org(organization.id) { org_site.form_submissions.newest_first.to_a }
  end

  def company_submissions
    TenantScope.with_website_company(organization.id, client_company.id) { company_site.form_submissions.newest_first.to_a }
  end

  def org_audit_actions
    TenantScope.with_website_org(organization.id) do
      WebsiteAuditLog.where(company_id: nil).newest_first.pluck(:action, :actor_type, :metadata)
    end
  end

  def submit(params, origin: org_origin, env: {})
    headers = { "CONTENT_TYPE" => "application/json" }
    headers["Origin"] = origin if origin
    post path, params: params.to_json, headers: headers, env: env
  end

  let(:contact) do
    {
      form_kind: "contact", name: "Dana Synthetic", email: "Dana@Example.test", phone: "671-555-0142",
      subject: "Quarterly filing", message: "Can you help with my quarterly filing?", source_path: "/contact"
    }
  end

  it "stores a contact message for the published org site, records an audit entry, and queues a staff alert" do
    expect { submit(contact) }.to have_enqueued_job(WebsiteFormSubmissionAlertJob)
      .with(organization.id, nil, org_site.id, kind_of(String))

    expect(response).to have_http_status(:created)
    expect(response.headers["Cache-Control"]).to eq("no-store")
    body = response.parsed_body
    expect(body).to include("status" => "received", "sensitive_data_removed" => false)

    submission = org_submissions.sole
    expect(submission).to have_attributes(
      reference_uuid: body.fetch("reference"), form_kind: "contact", status: "new",
      submitter_name: "Dana Synthetic", submitter_email: "dana@example.test", submitter_phone: "671-555-0142",
      redacted_sensitive_patterns: false, source_hostname: "harbor-tax.sites.#{base_domain}", company_id: nil
    )
    expect(submission.payload).to eq(
      "subject" => "Quarterly filing", "message" => "Can you help with my quarterly filing?", "source_path" => "/contact"
    )
    expect(company_submissions).to be_empty

    action, actor_type, metadata = org_audit_actions.first
    expect([ action, actor_type ]).to eq([ "website_form_submission#create", "public" ])
    expect(metadata).to include("form_kind" => "contact", "redacted_sensitive_patterns" => false)
    expect(metadata.to_json).not_to include("Dana")
  end

  it "redacts SSN, EIN, routing, account, and card numbers before saving and flags the submission" do
    submit(contact.merge(
      name: "Dana 123-45-6789",
      message: "My SSN is 123-45-6789 or 123456789, EIN 98-7654321, routing # 021000021, " \
        "account number 4455667788, card 4111 1111 1111 1111. Call 671-555-0142.",
      phone: "123-45-6789"
    ))

    expect(response).to have_http_status(:created)
    expect(response.parsed_body).to include("sensitive_data_removed" => true)

    submission = org_submissions.sole
    expect(submission.redacted_sensitive_patterns).to be(true)
    expect(submission.submitter_name).to eq("Dana [REDACTED]")
    expect(submission.submitter_phone).to eq("[REDACTED]")
    message = submission.payload.fetch("message")
    %w[123-45-6789 123456789 98-7654321 021000021 4455667788 4111].each { |digits| expect(message).not_to include(digits) }
    expect(message).to include("Call 671-555-0142.")
    expect(submission.payload.fetch("redacted_fields")).to contain_exactly("name", "message", "phone")
    expect(submission.payload).to include("source_path" => "/contact")
    expect(org_audit_actions.first.last).to include("redacted_sensitive_patterns" => true)
  end

  it "drops a page path that carries a sensitive number instead of storing it" do
    submit(contact.merge(source_path: "/contact/123456789"))

    expect(response).to have_http_status(:created)
    submission = org_submissions.sole
    expect(submission.payload).not_to have_key("source_path")
    expect(submission.payload.fetch("redacted_fields")).to eq([ "source_path" ])
    expect(submission.redacted_sensitive_patterns).to be(true)
  end

  it "stores an interest request and a business tax inquiry for the tax firm site" do
    submit({ form_kind: "interest", name: "Lee Synthetic", email: "lee@example.test", business_name: "Lee Trading" })
    expect(response).to have_http_status(:created)

    submit({
      form_kind: "business_tax_inquiry", name: "Kai Synthetic", email: "kai@example.test", business_name: "Kai Charters LLC",
      entity_type: "llc", services: %w[business_tax_return payroll], tax_year: "2026", preferred_contact: "phone",
      phone: "+1 (671) 555-0199", message: "We need help with our first business return.", source_path: "/intake/business"
    })
    expect(response).to have_http_status(:created)

    inquiry, interest = org_submissions
    expect(interest).to have_attributes(form_kind: "interest", submitter_name: "Lee Synthetic")
    expect(inquiry).to have_attributes(form_kind: "business_tax_inquiry", submitter_phone: "+1 (671) 555-0199")
    expect(inquiry.payload).to include(
      "business_name" => "Kai Charters LLC", "entity_type" => "llc", "services" => %w[business_tax_return payroll],
      "tax_year" => "2026", "preferred_contact" => "phone", "source_path" => "/intake/business"
    )
  end

  it "stores a company site's message in that company's inbox and refuses business tax inquiries there" do
    submit(contact.merge(message: "Do you cater events?"), origin: company_origin)
    expect(response).to have_http_status(:created)
    expect(company_submissions.sole).to have_attributes(company_id: client_company.id, form_kind: "contact")
    expect(org_submissions).to be_empty

    submit({ form_kind: "business_tax_inquiry", name: "Kai", email: "kai@example.test", business_name: "Kai Co" }, origin: company_origin)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.dig("errors", "form_kind")).to match(/doesn't take business tax inquiries/)
  end

  it "answers with field errors in plain words and stores nothing for an invalid form" do
    submit({ form_kind: "contact", name: "", email: "not-an-email", phone: "call me", message: "x" * 5_001, services: %w[yachts] })

    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "website_form_invalid")
    expect(response.parsed_body.fetch("errors")).to include(
      "name" => "This field is required.", "email" => /name@example.com/, "phone" => /digits/,
      "message" => /under 5000 characters/, "services" => /from the list/
    )

    submit({ form_kind: "newsletter", name: "A", email: "a@example.test" })
    expect(response.parsed_body.dig("errors", "form_kind")).to eq("Choose a form.")
    expect(org_submissions).to be_empty
  end

  it "answers a filled honeypot as received without storing or alerting" do
    expect { submit(contact.merge(website_url: "https://spam.example.test")) }.not_to have_enqueued_job(WebsiteFormSubmissionAlertJob)

    expect(response).to have_http_status(:created)
    expect(response.parsed_body).to include("status" => "received")
    expect(org_submissions).to be_empty
  end

  it "files a link-stuffed message as spam without alerting the office, counting each link once" do
    two_links = "Our sites are https://www.alpha.example.test and https://www.beta.example.test"
    expect { submit(contact.merge(message: two_links)) }.to have_enqueued_job(WebsiteFormSubmissionAlertJob)
    expect(org_submissions.sole.status).to eq("new")

    links = %w[https://www.promo-a.example.test http://promo-b.example.test www.promo-c.example.test https://promo-d.example.test].join(" ")
    expect { submit(contact.merge(message: "Cheap offers #{links}")) }.not_to have_enqueued_job(WebsiteFormSubmissionAlertJob)

    expect(response).to have_http_status(:created)
    expect(org_submissions.first.status).to eq("spam")
  end

  it "refuses an oversized body with 413 before Rails parses it, and keeps the answer readable on the site" do
    expect(WebsitePublicFormIntake).not_to receive(:new)
    submit(contact.merge(message: "a" * 17_000))

    expect(response).to have_http_status(:content_too_large)
    expect(response.parsed_body.fetch("code")).to eq("website_form_too_large")
    expect(response.headers["Access-Control-Allow-Origin"]).to eq(org_origin)
    expect(response.headers["Access-Control-Allow-Credentials"]).to be_nil
    expect(org_submissions).to be_empty
  end

  it "caps a chunked body that declares no length before Rails reads past the limit" do
    downstream = ->(_env) { raise "the app must not see an oversized body" }
    input = StringIO.new({ form_kind: "contact", message: "a" * 20_000 }.to_json)
    env = Rack::MockRequest.env_for(path, method: "POST", input: input, "CONTENT_TYPE" => "application/json",
      "HTTP_TRANSFER_ENCODING" => "chunked")
    env.delete("CONTENT_LENGTH")

    status, headers, body = WebsiteFormBodyLimit.new(downstream).call(env)

    expect(status).to eq(413)
    expect(headers["content-type"]).to eq("application/json")
    expect(JSON.parse(body.join)).to include("code" => "website_form_too_large")
    expect(input.pos).to eq(WebsiteFormBodyLimit::MAX_BODY_BYTES + 1)

    small = { form_kind: "contact" }.to_json
    seen = nil
    env = Rack::MockRequest.env_for("/api//v1/public/website_forms", method: "POST", input: StringIO.new(small),
      "HTTP_TRANSFER_ENCODING" => "chunked")
    env.delete("CONTENT_LENGTH")
    WebsiteFormBodyLimit.new(->(inner) { seen = inner["rack.input"].read; [ 204, {}, [] ] }).call(env)
    expect(seen).to eq(small)
    expect(env["CONTENT_LENGTH"]).to eq(small.bytesize.to_s)
    expect(env).not_to have_key("HTTP_TRANSFER_ENCODING")
  end

  it "reads the form only from the body and ignores query-string values" do
    post "#{path}?name=Smuggled&email=smuggled@example.test&message=Smuggled", params: contact.merge(name: "Dana Synthetic").to_json,
      headers: { "CONTENT_TYPE" => "application/json", "Origin" => org_origin }
    expect(response).to have_http_status(:created)
    expect(org_submissions.sole).to have_attributes(submitter_name: "Dana Synthetic", submitter_email: "dana@example.test")

    post "#{path}?form_kind=contact&name=Smuggled&email=smuggled@example.test&message=Smuggled", params: {}.to_json,
      headers: { "CONTENT_TYPE" => "application/json", "Origin" => org_origin }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.dig("errors", "form_kind")).to eq("Choose a form.")
  end

  it "masks every visitor value on the form endpoint in request logs, body and query string" do
    body = {
      form_kind: "contact", subject: "Refund", message: "EIN 98-7654321, routing 021000021, account 4455667788, card 4111 1111 1111 1111",
      submission: { name: "Dana Synthetic", email: "dana@example.test" }
    }
    env = Rack::MockRequest.env_for("#{path}?message=EIN+98-7654321&submission%5Bname%5D=Dana", method: "POST",
      input: body.to_json, "CONTENT_TYPE" => "application/json")
    WebsiteFormLogPrivacy.new(->(_env) { [ 204, {}, [] ] }).call(env)
    request = ActionDispatch::Request.new(env)

    filtered = request.filtered_parameters
    expect(filtered.values_at("form_kind", "subject", "message")).to all(eq("[FILTERED]"))
    expect(filtered.fetch("submission").values).to all(eq("[FILTERED]"))
    expect(request.filtered_path).not_to include("98-7654321", "Dana")
    [ "98-7654321", "021000021", "4455667788", "4111", "Refund", "Dana" ].each do |value|
      expect(filtered.to_s).not_to include(value)
    end

    other = Rack::MockRequest.env_for("/api/v1/public/tenant_branding?slug=harbor")
    WebsiteFormLogPrivacy.new(->(_env) { [ 204, {}, [] ] }).call(other)
    expect(ActionDispatch::Request.new(other).filtered_path).to include("harbor")
  end

  it "fails closed with 404 for unknown, insecure, unpublished, or switched-off site hosts" do
    submit(contact, origin: "https://unknown.sites.#{base_domain}")
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body.fetch("code")).to eq("website_not_found")

    submit(contact, origin: "http://harbor-tax.sites.#{base_domain}")
    expect(response).to have_http_status(:not_found)

    submit(contact, origin: "https://harbor-tax.sites.attacker.example.test")
    expect(response).to have_http_status(:not_found)

    submit(contact, origin: nil)
    expect(response).to have_http_status(:not_found)

    TenantScope.with_website_org(organization.id) { org_site.update!(status: "unpublished") }
    submit(contact)
    expect(response).to have_http_status(:not_found)

    TenantScope.as_system(reason: "Turn off company Website publishing") do
      CompanyModuleSwitch.find_by!(company: client_company, key: ModuleSwitch::WEBSITE_PUBLISHING_KEY)
        .update!(turned_off_at: Time.current, turned_off_by: admin, off_reason: "Paused for the spec")
    end
    submit(contact, origin: company_origin)
    expect(response).to have_http_status(:not_found)

    expect(org_submissions).to be_empty
    expect(company_submissions).to be_empty
  end

  it "accepts the request host when the site proxies the API on its own domain" do
    host! "harbor-tax.sites.#{base_domain}"
    submit(contact, origin: nil)

    expect(response).to have_http_status(:created)
    expect(org_submissions.sole.source_hostname).to eq("harbor-tax.sites.#{base_domain}")
  end

  it "fails closed with 503 when the isolated Website runtime isn't ready" do
    allow(RlsDatabase).to receive(:verify_isolated_runtime!).and_raise(RlsDatabase::IsolatedRuntimeNotReadyError, "not ready")
    expect(WebsitePublicFormIntake).not_to receive(:new)

    submit(contact)

    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body.fetch("code")).to eq("website_forms_unavailable")
  end

  it "fails closed with 503 and Retry-After during write maintenance" do
    allow(WriteMaintenance).to receive(:enabled?).and_return(true)

    submit(contact)

    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Retry-After"]).to eq(WriteMaintenance::RETRY_AFTER.to_s)
    expect(org_submissions).to be_empty
  end

  it "allows credential-free CORS only for published site origins on the form endpoint" do
    options path, headers: { "Origin" => org_origin, "Access-Control-Request-Method" => "POST",
                             "Access-Control-Request-Headers" => "content-type" }
    expect(response.headers["Access-Control-Allow-Origin"]).to eq(org_origin)
    expect(response.headers["Access-Control-Allow-Credentials"]).to be_nil

    options path, headers: { "Origin" => "https://unknown.sites.#{base_domain}", "Access-Control-Request-Method" => "POST" }
    expect(response.headers["Access-Control-Allow-Origin"]).to be_nil

    options "/api/v1/auth/me", headers: { "Origin" => org_origin, "Access-Control-Request-Method" => "GET" }
    expect(response.headers["Access-Control-Allow-Origin"]).to be_nil
  end

  it "answers CORS from a cached host snapshot, drops a site as soon as it unpublishes, and fails closed on database errors" do
    preflight = ->(origin) do
      options path, headers: { "Origin" => origin, "Access-Control-Request-Method" => "POST" }
      response.headers["Access-Control-Allow-Origin"]
    end

    expect(preflight.call(org_origin)).to eq(org_origin)
    expect(WebsiteHostRegistry).not_to receive(:resolve)
    expect(preflight.call(org_origin)).to eq(org_origin)
    expect(preflight.call(company_origin)).to eq(company_origin)
    expect(preflight.call("https://attacker-#{SecureRandom.hex(4)}.example.test")).to be_nil
    RSpec::Mocks.space.proxy_for(WebsiteHostRegistry).reset

    TenantScope.with_website_org(organization.id) { org_site.update!(status: "unpublished") }
    expect(preflight.call(org_origin)).to be_nil

    allow(WebsiteHostRegistry).to receive(:public_form_origin?).and_raise(ActiveRecord::ConnectionNotEstablished)
    expect(preflight.call(company_origin)).to be_nil
    expect(response).to have_http_status(:ok)
  end

  it "rate limits form posts per IP and keeps the 429 readable on the site" do
    previously_enabled = Rack::Attack.enabled
    Rack::Attack.enabled = true
    Rack::Attack.cache.store.clear if Rack::Attack.cache.store.respond_to?(:clear)
    limit = Rack::Attack.throttles.fetch("website_forms/ip").limit
    address = { "REMOTE_ADDR" => "203.0.113.88" }

    freeze_time do
      limit.times do
        submit(contact, env: address)
        expect(response).to have_http_status(:created)
      end
      submit(contact, env: address)
    end

    expect(response).to have_http_status(:too_many_requests)
    expect(response.headers["Access-Control-Allow-Origin"]).to eq(org_origin)
    expect(response.headers["Access-Control-Allow-Credentials"]).to be_nil
    expect(org_submissions.size).to eq(limit)
  ensure
    Rack::Attack.enabled = previously_enabled
    Rack::Attack.reset!
  end

  describe WebsiteFormSubmissionAlertJob do
    around do |example|
      saved = ENV.to_h.slice("PORTAL_EMAIL_NOTIFICATIONS_ENABLED", "PORTAL_EMAIL_TRANSPORT")
      ENV["PORTAL_EMAIL_NOTIFICATIONS_ENABLED"] = "true"
      ENV["PORTAL_EMAIL_TRANSPORT"] = "capture"
      PortalNotifications::Transport.clear_captured!
      example.run
    ensure
      %w[PORTAL_EMAIL_NOTIFICATIONS_ENABLED PORTAL_EMAIL_TRANSPORT].each { |key| saved.key?(key) ? ENV[key] = saved[key] : ENV.delete(key) }
      PortalNotifications::Transport.clear_captured!
    end

    it "requires unique valid recipients and a boolean opt-in" do
      TenantScope.with_website_company(organization.id, client_company.id) do
        [ { alert_emails: %w[a@example.test A@example.test] }, { alert_emails: [ "invalid" ] },
          { alert_emails: 6.times.map { |n| "office#{n}@example.test" } },
          { include_details_in_email: "true" }, { unknown: true } ].each do |settings|
          expect(company_site.update(notification_settings: settings)).to be(false)
        end
      end
    end

    it "sends escaped redacted details separately to permitted business recipients" do
      TenantScope.with_website_company(organization.id, client_company.id) do
        company_site.update!(notification_settings: { alert_emails: %w[first@example.test second@example.test third@example.test], include_details_in_email: true })
      end
      allow(DemoOutbound).to receive(:permit?).and_call_original
      allow(DemoOutbound).to receive(:permit?).with(hash_including(email: "first@example.test")).and_return(false)
      perform_enqueued_jobs { submit(contact.merge(topic: "Events 123-45-6789", message: "A & B"), origin: company_origin) }
      emails = PortalNotifications::Transport.captured
      expect(emails.pluck(:to)).to contain_exactly("second@example.test", "third@example.test")
      emails.each do |email|
        expect(email[:text]).to include("A & B")
        expect(email[:html]).to include("A &amp; B")
        [ email[:text], email[:html] ].each do |content|
          expect(content).to include("Dana", "Events [REDACTED]", "removed what looked like")
          expect(content).not_to include("123-45-6789")
        end
      end
    end

    it "includes a redacted business name for opted-in interest alerts" do
      TenantScope.with_website_company(organization.id, client_company.id) do
        company_site.update!(notification_settings: { include_details_in_email: true })
      end
      perform_enqueued_jobs do
        submit(contact.merge(form_kind: "interest", business_name: "A & B 123-45-6789"), origin: company_origin)
      end
      email = PortalNotifications::Transport.captured.sole
      expect(email[:text]).to include("Business name: A & B [REDACTED]")
      expect(email[:html]).to include("Business name: A &amp; B [REDACTED]")
    end

    it "attempts later recipients before raising the first failure for retry without logging recipient details" do
      TenantScope.with_website_company(organization.id, client_company.id) do
        company_site.update!(notification_settings: { alert_emails: %w[first@example.test second@example.test] })
      end
      submit(contact, origin: company_origin)
      reference = response.parsed_body.fetch("reference")
      allow(PayrollTelemetry).to receive(:log)
      attempts = []
      allow(PortalNotifications::Transport).to receive(:deliver) do |payload, idempotency_key:|
        attempts << [ payload[:to], idempotency_key ]
        raise Timeout::Error, "first@example.test" if payload[:to] == "first@example.test"

        {}
      end
      expect { described_class.new.perform(organization.id, client_company.id, company_site.id, reference) }.to raise_error(Timeout::Error)
      expect(attempts).to eq(%w[first@example.test second@example.test].map do |address|
        [ address, "website-form-alert-#{reference}-#{Digest::SHA256.hexdigest(address)[0, 12]}" ]
      end)
      expect(PayrollTelemetry).to have_received(:log).with(:warn, "website_form_alert_delivery_failed", error_class: "Timeout::Error")
    end

    it "rejects tax opt-in and suppresses details even for invalid stored settings" do
      TenantScope.with_website_org(organization.id) do
        expect(org_site.update(notification_settings: { include_details_in_email: true })).to be(false)
        org_site.update_column(:notification_settings, { include_details_in_email: true })
      end
      perform_enqueued_jobs { submit(contact) }
      expect(PortalNotifications::Transport.captured.sole[:text]).not_to include("Dana")
    end

    it "emails the site's contact address without the visitor's details and records a Website system audit entry" do
      perform_enqueued_jobs do
        submit(contact.merge(message: "Private note 123-45-6789"))
      end

      email = PortalNotifications::Transport.captured.sole
      expect(email).to include(to: "office@harbor-tax.example.test", subject: "New contact request from your website")
      expect(email[:text]).to include("Harbor Tax Office", "removed what looked like")
      [ email[:text], email[:html] ].each do |content|
        expect(content).not_to include("Dana", "dana@example.test", "671-555-0142", "Private note", "123-45-6789")
      end
      expect(org_audit_actions.map(&:first)).to include("website_form_submission#alert")
    end

    it "fails closed before reading the site or sending mail when the isolated runtime isn't ready" do
      submit(contact)
      reference = response.parsed_body.fetch("reference")
      allow(RlsDatabase).to receive(:verify_isolated_runtime!).and_raise(RlsDatabase::IsolatedRuntimeNotReadyError, "not ready")
      expect(TenantScope).not_to receive(:as_website_system)
      expect(TenantSite).not_to receive(:find_by)

      expect {
        WebsiteNotifications::SubmissionAlert.deliver(
          organization_id: organization.id, company_id: nil, tenant_site_id: org_site.id, reference_uuid: reference
        )
      }.to raise_error(RlsDatabase::IsolatedRuntimeNotReadyError)
      expect(PortalNotifications::Transport.captured).to be_empty
    end

    it "retries transient mail errors and an unready runtime a bounded number of times" do
      handlers = WebsiteFormSubmissionAlertJob.rescue_handlers.map(&:first)
      expect(handlers).to include("RlsDatabase::IsolatedRuntimeNotReadyError", "Resend::Error", "Timeout::Error", "SocketError")
      expect(handlers).not_to include("StandardError")
    end

    it "skips a submission that staff already purged" do
      submit(contact)
      reference = response.parsed_body.fetch("reference")
      TenantScope.with_website_org(organization.id) { WebsiteFormSubmission.find_by!(reference_uuid: reference).purge! }

      result = WebsiteNotifications::SubmissionAlert.deliver(
        organization_id: organization.id, company_id: nil, tenant_site_id: org_site.id, reference_uuid: reference
      )

      expect(result).to eq(:skipped)
      expect(PortalNotifications::Transport.captured).to be_empty
    end
  end
end
