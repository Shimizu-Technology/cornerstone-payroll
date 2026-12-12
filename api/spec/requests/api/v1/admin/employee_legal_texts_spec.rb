# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::EmployeeLegalTexts", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:user) { create(:user, company: company, organization: company.organization, role: :super_admin) }
  let(:path) { "/api/v1/admin/employee_legal_texts" }
  let(:guam_today) { Time.current.in_time_zone(PayrollBusinessClock::TIME_ZONE).to_date }

  before do
    allow_any_instance_of(Api::V1::Admin::EmployeeLegalTextsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::EmployeeLegalTextsController).to receive(:current_user).and_return(user)
  end

  def create_draft(kind, **attrs)
    post path, params: { kind: kind }, as: :json
    expect(response).to have_http_status(:created)
    id = response.parsed_body.dig("text", "id")
    if attrs.any?
      patch "#{path}/#{id}", params: attrs, as: :json
      expect(response).to have_http_status(:ok)
    end
    EmployeeLegalText.find(id)
  end

  def publish(text, effective_on: guam_today.iso8601, review_status: "pending", review_notes: nil)
    post "#{path}/#{text.id}/publish", params: { effective_on: effective_on, review_status: review_status, review_notes: review_notes }, as: :json
  end

  describe "permissions" do
    it "lets an organization admin read but not change the wording" do
      user.update!(role: :org_admin)
      get path
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("can_manage")).to be(false)

      post path, params: { kind: "terms" }, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(EmployeeLegalText.count).to eq(0)
    end

    it "refuses staff who aren't administrators, for reading and writing" do
      %i[admin manager accountant].each do |role|
        user.update!(role: role)
        get path
        expect(response).to have_http_status(:forbidden)
        post path, params: { kind: "terms" }, as: :json
        expect(response).to have_http_status(:forbidden)
      end
    end

    it "is registered as platform-only for writes and admin-only for reads" do
      expect(StaffRolePolicy.capability_for(controller_path: "api/v1/admin/employee_legal_texts", action_name: "index"))
        .to eq(:view_employee_legal_text)
      %w[create update destroy publish].each do |action|
        expect(StaffRolePolicy.capability_for(controller_path: "api/v1/admin/employee_legal_texts", action_name: action)).to eq(:manage_platform)
        expect(TestWorkspaceSafetyPolicy::BLOCKED_ACTIONS.fetch("api/v1/admin/employee_legal_texts")).to include(action)
      end
    end

    it "refuses a Clerk act session or a support view, for reading and writing" do
      # RecentVerification#impersonated_session? covers both: a Clerk "act"
      # token and a view-as grant.
      allow_any_instance_of(Api::V1::Admin::EmployeeLegalTextsController).to receive(:forbid_view_as!).and_wrap_original do |original|
        original.receiver.instance_variable_set(:@clerk_token_payload, { "sub" => "user_staff", "act" => { "sub" => "user_support" } })
        original.call
      end
      get path
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("error")).to include("viewing as another user")
      post path, params: { kind: "terms" }, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(EmployeeLegalText.count).to eq(0)
    end

    it "refuses writes from a practice company (test workspace) even for a platform administrator" do
      text = create_draft("terms")
      source = create(:company, organization: company.organization)
      company.update!(payroll_environment: "migration_rehearsal", test_workspace_purpose: "training_replay",
        migration_source_company: source, migration_rehearsal_status: "ready")
      get path
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("can_manage")).to be(false)
      patch "#{path}/#{text.id}", params: { body: "Changed" }, as: :json
      expect(response).to have_http_status(:forbidden)
      publish(text)
      expect(response).to have_http_status(:forbidden)
      expect(text.reload).to be_draft
    end

    it "refuses writes during write maintenance" do
      text = create_draft("terms")
      allow(WriteMaintenance).to receive(:enabled?).and_return(true)
      publish(text)
      expect(response).to have_http_status(:service_unavailable)
      post path, params: { kind: "privacy" }, as: :json
      expect(response).to have_http_status(:service_unavailable)
      expect(text.reload).to be_draft
    end

    it "refuses a draft change or a publish from anyone but a platform administrator" do
      text = create_draft("terms")
      user.update!(role: :org_admin)
      patch "#{path}/#{text.id}", params: { body: "Changed" }, as: :json
      expect(response).to have_http_status(:forbidden)
      publish(text)
      expect(response).to have_http_status(:forbidden)
      delete "#{path}/#{text.id}"
      expect(response).to have_http_status(:forbidden)
      expect(text.reload).to have_attributes(status: "draft", body: start_with("## Employee App Terms"))
    end
  end

  describe "drafts" do
    it "starts an e-delivery draft from the disclosure in effect and audits each change" do
      DeliveryDisclosures::DraftSeeds.seed!
      text = create_draft("pay_statements", body: "## Paper copies\n\nYou can ask for paper.", review_notes: "Sent to counsel Dec 11")
      expect(AuditLog.where(record_type: "EmployeeLegalText", record_id: text.id).pluck(:action))
        .to contain_exactly("employee_legal_texts#create", "employee_legal_texts#update")
      expect(text).to have_attributes(title: DeliveryDisclosures::DraftSeeds::PAY_STATEMENTS_TITLE, version_number: nil,
        review_notes: "Sent to counsel Dec 11")

      get path
      document = response.parsed_body.fetch("documents").find { |doc| doc["kind"] == "pay_statements" }
      expect(document.dig("fallback", "version")).to eq(DeliveryDisclosures::DraftSeeds::DRAFT_VERSION)
      expect(document.fetch("versions").pluck("id")).to eq([ text.id ])
    end

    it "refuses HTML so the stored wording stays plain" do
      text = create_draft("terms")
      patch "#{path}/#{text.id}", params: { body: "Hello <script>alert(1)</script>" }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("HTML")
      patch "#{path}/#{text.id}", params: { body: "Refunds within < 30 days & more" }, as: :json
      expect(response).to have_http_status(:ok)
    end

    it "refuses a body over the limit or with characters that can't be shown" do
      text = create_draft("terms")
      patch "#{path}/#{text.id}", params: { body: "a" * (EmployeeLegalText::BODY_MAX + 1) }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      patch "#{path}/#{text.id}", params: { body: "Bell \u0007 here" }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("characters that can't be shown")
    end

    it "keeps one draft per document" do
      create_draft("terms")
      post path, params: { kind: "terms" }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(EmployeeLegalText.for_kind("terms").count).to eq(1)
      expect do
        EmployeeLegalText.transaction(requires_new: true) do
          EmployeeLegalText.create!(kind: "terms", title: "Second", body: "Second draft")
        end
      end.to raise_error(ActiveRecord::RecordNotUnique)
    end

    it "deletes a draft" do
      text = create_draft("privacy")
      delete "#{path}/#{text.id}"
      expect(response).to have_http_status(:no_content)
      expect(EmployeeLegalText.where(id: text.id)).not_to exist
    end
  end

  describe "publishing" do
    it "numbers the version, records the review, and becomes the e-delivery disclosure employees are asked about" do
      DeliveryDisclosures::DraftSeeds.seed!
      text = create_draft("w2gu", body: "## Paper copy\n\nYou get paper unless you agree.")
      publish(text, review_status: "approved", review_notes: "Reviewed by outside counsel on 2026-12-10")
      expect(response).to have_http_status(:ok)
      expect(text.reload).to have_attributes(status: "published", version_number: 1, review_status: "approved",
        review_notes: "Reviewed by outside counsel on 2026-12-10", published_by: user)

      disclosure = DeliveryDisclosure.current_for("w2gu")
      expect(disclosure).to have_attributes(text: text.body, status: "approved", version: "#{guam_today.iso8601}-v1")
      log = AuditLog.find_by!(action: "employee_legal_texts#publish", record_id: text.id)
      expect(log.metadata).to include("acceptance_record_type" => "DeliveryDisclosure", "acceptance_record_id" => disclosure.id,
        "review_notes" => "Reviewed by outside counsel on 2026-12-10", "digest" => text.digest)
    end

    it "keeps a published version unchanged, in the API and in the database" do
      text = create_draft("terms", body: "## Terms\n\nOriginal wording.")
      publish(text)
      expect(response).to have_http_status(:ok)

      patch "#{path}/#{text.id}", params: { body: "Rewritten" }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      delete "#{path}/#{text.id}"
      expect(response).to have_http_status(:unprocessable_content)
      publish(text)
      expect(response).to have_http_status(:unprocessable_content)

      expect { text.reload.update!(body: "Rewritten") }.to raise_error(ActiveRecord::ReadOnlyRecord)
      [ -> { EmployeeLegalText.where(id: text.id).update_all(body: "Rewritten") },
        -> { EmployeeLegalText.where(id: text.id).delete_all } ].each do |write|
        expect { EmployeeLegalText.transaction(requires_new: true) { write.call } }
          .to raise_error(ActiveRecord::StatementInvalid, /immutable/)
      end
      expect(text.reload.body).to eq("## Terms\n\nOriginal wording.")
    end

    it "starts the next draft from the published wording and numbers it on publish" do
      first = create_draft("privacy", body: "## Privacy\n\nVersion one.")
      publish(first)
      second = create_draft("privacy")
      expect(second.body).to eq("## Privacy\n\nVersion one.")
      patch "#{path}/#{second.id}", params: { body: "## Privacy\n\nVersion two." }, as: :json
      publish(second)
      expect(second.reload.version_number).to eq(2)
      expect(EmployeeLegalText.current_for("privacy")).to eq(second)
    end

    it "pairs Terms with the Privacy Notice in effect, falling back to the static page" do
      EmployeeTermsVersion.create!(version: "2026-12-01-draft", status: "draft", terms_url: "/legal/employee-terms-2026-12-01-draft.html",
        privacy_url: "/legal/employee-privacy-2026-12-01-draft.html", published_at: 2.days.ago, text_digest: "a" * 64)
      terms = create_draft("terms", body: "## Terms\n\nNew terms.")
      publish(terms, review_status: "approved")
      current = EmployeeTermsVersion.current
      expect(current).to have_attributes(version: "#{guam_today.iso8601}.terms-v1.privacy-static", status: "draft",
        terms_url: "/legal/terms/1", privacy_url: "/legal/employee-privacy-2026-12-01-draft.html")

      privacy = create_draft("privacy", body: "## Privacy\n\nNew notice.")
      publish(privacy, review_status: "approved")
      expect(EmployeeTermsVersion.current).to have_attributes(version: "#{guam_today.iso8601}.terms-v1.privacy-v1",
        status: "approved", terms_url: "/legal/terms/1", privacy_url: "/legal/privacy/1")
    end

    it "approves Terms against the approved static Privacy Notice after a pending publish" do
      EmployeeTermsVersion.create!(version: "2026-12-01", status: "approved", terms_url: "/legal/employee-terms.html",
        privacy_url: "/legal/employee-privacy.html", published_at: 2.days.ago, text_digest: "a" * 64)
      pending = create_draft("terms", body: "## Terms\n\nWhile counsel reviews.")
      publish(pending, review_status: "pending")
      expect(EmployeeTermsVersion.current).to have_attributes(status: "draft", privacy_url: "/legal/employee-privacy.html")

      reviewed = create_draft("terms", body: "## Terms\n\nAs counsel approved.")
      publish(reviewed, review_status: "approved")
      expect(EmployeeTermsVersion.current).to have_attributes(status: "approved", terms_url: "/legal/terms/2",
        privacy_url: "/legal/employee-privacy.html")
      expect(EmployeeAppSwitch::Readiness.new(company: company).send(:terms_check).status).to eq("passed")
    end

    it "rolls the whole publish back when the acceptance record can't be written" do
      DeliveryDisclosures::DraftSeeds.seed!
      text = create_draft("pay_statements", body: "## New wording")
      allow(DeliveryDisclosure).to receive(:create!).and_raise(ActiveRecord::RecordInvalid.new(DeliveryDisclosure.new))
      publish(text)
      expect(response).to have_http_status(:unprocessable_content)
      expect(text.reload).to have_attributes(status: "draft", version_number: nil, published_at: nil)
      expect(AuditLog.where(action: "employee_legal_texts#publish")).not_to exist
      expect(DeliveryDisclosure.current_for("pay_statements").version).to eq(DeliveryDisclosures::DraftSeeds::DRAFT_VERSION)
    end

    it "asks employees who consented to earlier wording to consent again" do
      DeliveryDisclosures::DraftSeeds.seed!
      employee = create(:employee, company: company)
      worker = create(:user, company: company, role: "portal_employee")
      link = EmployeeAccountLink.create!(company: company, employee: employee, user: worker, status: "active", activated_at: 1.day.ago)
      earlier = DeliveryDisclosure.current_for("pay_statements")
      consent = DeliveryConsent.create!(company: company, user: worker, employee: employee, employee_account_link: link,
        delivery_disclosure: earlier, kind: "pay_statements", disclosure_version: earlier.version,
        disclosure_digest: earlier.digest, given_at: 1.hour.ago, method: "employee_portal_checkbox")
      expect(consent.matches_disclosure?(earlier)).to be(true)

      publish(create_draft("pay_statements", body: "## Paper copies\n\nNew wording."))
      current = DeliveryDisclosure.current_for("pay_statements")
      expect(current).not_to eq(earlier)
      expect(consent.reload.matches_disclosure?(current)).to be(false)
      item = TenantScope.with_company(company.id) do
        DeliveryConsents::StatusPresenter.new(employee: employee, company: company, user: worker).as_json[:consents]
          .find { |entry| entry[:kind] == "pay_statements" }
      end
      expect(item).to include(paper_continues: true)
      expect(item.dig(:active_consent, :matches_current_disclosure)).to be(false)
    end

    it "refuses a TRUNCATE once any version is published" do
      create_draft("terms")
      expect { EmployeeLegalText.transaction(requires_new: true) { EmployeeLegalText.connection.execute("TRUNCATE employee_legal_texts") } }
        .not_to raise_error
      publish(create_draft("terms"))
      expect { EmployeeLegalText.transaction(requires_new: true) { EmployeeLegalText.connection.execute("TRUNCATE employee_legal_texts") } }
        .to raise_error(ActiveRecord::StatementInvalid, /cannot be truncated/)
      expect(EmployeeLegalText.published.count).to eq(1)
    end

    it "waits for a future effective date and refuses dates that go backwards" do
      text = create_draft("terms", body: "## Terms\n\nLater terms.")
      publish(text, effective_on: (guam_today + 3).iso8601)
      expect(response).to have_http_status(:ok)
      expect(EmployeeTermsVersion.current).to be_nil
      expect(EmployeeLegalText.current_for("terms")).to be_nil

      privacy = create_draft("privacy")
      publish(privacy, effective_on: (guam_today + 1).iso8601)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include((guam_today + 3).iso8601)
      publish(privacy, effective_on: (guam_today - 1).iso8601)
      expect(response).to have_http_status(:unprocessable_content)
      expect(privacy.reload).to be_draft

      travel_to((guam_today + 3).in_time_zone(PayrollBusinessClock::TIME_ZONE).beginning_of_day + 1.minute) do
        expect(EmployeeTermsVersion.current&.terms_url).to eq("/legal/terms/1")
      end
    end
  end

  describe "public wording, more" do
    it "doesn't serve a version before it takes effect, or any e-delivery kind" do
      publish(create_draft("terms", body: "## Later"), effective_on: (guam_today + 2).iso8601)
      get "/api/v1/public/employee_terms/terms/1"
      expect(response).to have_http_status(:not_found)
      DeliveryDisclosures::DraftSeeds.seed!
      publish(create_draft("pay_statements", body: "## Consent"))
      get "/api/v1/public/employee_terms/pay_statements/1"
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "public wording" do
    it "serves a published Terms or Privacy version once it takes effect, never a draft" do
      text = create_draft("terms", body: "## Terms\n\nPublic wording.")
      get "/api/v1/public/employee_terms/terms/1"
      expect(response).to have_http_status(:not_found)

      publish(text)
      get "/api/v1/public/employee_terms/terms/1"
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to eq("no-store")
      expect(response.parsed_body).to include("kind" => "terms", "version" => "v1", "body" => "## Terms\n\nPublic wording.",
        "effective_date" => guam_today.iso8601)
    end
  end
end
