# frozen_string_literal: true

require "rails_helper"

# Every way a client portal user can learn a document's title, notes or file.
RSpec.describe "Client document privacy", type: :request do
  include EmployeeLinkHelpers

  let(:company) { create(:company, name: "Example Cafe LLC") }
  let(:other_company) { create(:company, name: "Other Cafe LLC") }
  let(:staff) { create(:user, company: company, role: "super_admin", view_as_allowed: true, clerk_id: "user_priv_staff") }
  let(:manager) { create(:user, :with_client_assignment, company: company, role: "client", clerk_id: "user_priv_manager") }
  let(:viewer) do
    create(:user, :with_client_assignment, company: company, role: "client", client_access_level: "viewer", clerk_id: "user_priv_viewer")
  end
  let(:colleague) { create(:user, :with_client_assignment, company: company, role: "client", clerk_id: "user_priv_colleague") }
  let(:outsider) { create(:user, :with_client_assignment, company: other_company, role: "client", clerk_id: "user_priv_outsider") }
  let(:worker) { create(:employee, company: company, first_name: "Casey", last_name: "Flores") }

  let!(:files) do
    %w[identity employee_onboarding direct_deposit misc].index_with do |category|
      create(:client_document, company: company, employee: worker, uploaded_by: staff, shared_by_staff: true,
        category: category, title: "Zed #{category} W-4 title", notes: "Zed #{category} note", file_name: "zed-#{category}.csv")
    end
  end

  def headers(user, company_id: company.id)
    bearer(user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true).merge("X-Company-Id" => company_id.to_s)
  end

  def show_sensitive!
    company.client_operating_profiles.create!(
      effective_on: PayrollBusinessClock.today - 1, version: 1, offering: "payroll_portals", hours_source: "manual",
      client_portal_enabled: true, options: { client_portal: { sensitive_documents_visible: true } }
    )
  end

  def viewing_as(user)
    post "/api/v1/auth/view_as", headers: headers(staff), as: :json,
      params: { target_type: "client", target_id: user.id, reason: "Check document privacy" }
    expect(response).to have_http_status(:created), response.body
    headers(staff).merge(ViewAsGrant::HEADER => response.parsed_body.fetch("token"))
  end

  def expect_hidden_text(hidden)
    hidden.each do |category|
      expect(response.body).not_to include(files[category].title), "#{category} title"
      expect(response.body).not_to include(files[category].notes), "#{category} notes"
      expect(response.body).not_to include(files[category].file_name), "#{category} file name"
    end
  end

  def expect_not_found_like_a_missing_file(method, suffix, record, request_headers)
    public_send(method, "/api/v1/client/documents/0#{suffix}", headers: request_headers)
    missing = [ response.status, response.body ]
    public_send(method, "/api/v1/client/documents/#{record.id}#{suffix}", headers: request_headers)
    expect([ response.status, response.body ]).to eq(missing)
    expect(response).to have_http_status(:not_found)
  end

  def enable_client_checklists!(*extra)
    [ "hr.checklists", *extra ].each { |key| ModuleSwitch.turn_on!(company, key, actor: staff, expected_id: nil) }
    ModuleSwitch.turn_on!(company, "hr.checklists.client_view", actor: staff, expected_id: nil, checks: { "staff_script" => "Passed" })
  end

  before do
    FileUtils.rm_rf(R2StorageService::LOCAL_STORAGE_ROOT)
    files.each_value { |file| R2StorageService.new.upload(file.file_key, StringIO.new("name,hours\n"), content_type: "text/csv") }
  end

  {
    "off" => %w[identity employee_onboarding direct_deposit],
    "on" => %w[identity]
  }.each do |setting, hidden|
    context "with sensitive documents #{setting}" do
      before { show_sensitive! if setting == "on" }

      let(:shown) { files.keys - hidden }

      %w[manager viewer view-as].each do |who|
        context "for a #{who}" do
          let(:client_headers) do
            case who
            when "manager" then headers(manager)
            when "viewer" then headers(viewer)
            else viewing_as(viewer)
            end
          end

          it "hides files from the list, search, category filter, counts and file picker" do
            [ {}, { search: "Zed" }, { employee_id: worker.id }, { attachable: true } ].each do |params|
              get "/api/v1/client/documents", params: params, headers: client_headers
              expect(response).to have_http_status(:ok), response.body
              expect(response.parsed_body.fetch("data").pluck("category")).to match_array(shown)
              expect(response.parsed_body.fetch("meta")).to include("total_count" => shown.size, "employee_linked_count" => shown.size)
              expect_hidden_text(hidden)
            end
            hidden.each do |category|
              get "/api/v1/client/documents", params: { category: category }, headers: client_headers
              expect(response.parsed_body.fetch("data")).to eq([])
              expect(response.parsed_body.dig("meta", "total_count")).to eq(0)
            end
          end

          it "answers for a hidden file exactly as for a missing one" do
            hidden.each do |category|
              [ "/download", "/preview", "/activity" ].each do |suffix|
                expect_not_found_like_a_missing_file(:get, suffix, files[category], client_headers)
              end
              next if who == "view-as"

              expect_not_found_like_a_missing_file(:post, "/opened", files[category], client_headers)
              expect(files[category].read_receipts).to be_empty
            end
            shown.each do |category|
              get "/api/v1/client/documents/#{files[category].id}/download", headers: client_headers
              expect(response).to have_http_status(:ok), response.body
            end
          end

          it "leaves files out of conversations, including ones attached before the rule" do
            thread = create(:client_portal_thread, company: company, created_by: staff)
            attached = create(:client_document, company: company, uploaded_by: staff, shared_by_staff: true, category: "misc")
            message = ClientPortalMessage.create!(client_portal_thread: thread, company: company, author: staff, body: "See attached",
              attach_documents: [ attached, files["misc"] ])
            hidden.each do |category|
              attached.update_columns(category: category, title: "Old #{category} title", notes: "Old #{category} note")

              get "/api/v1/client/portal_threads/#{thread.id}", headers: client_headers
              expect(response).to have_http_status(:ok), response.body
              row = response.parsed_body.dig("data", "messages").sole
              expect(row.fetch("documents").pluck("id")).to eq([ files["misc"].id ])
              expect(row.dig("document", "id")).to eq(files["misc"].id)
              expect(response.body).not_to include("Old #{category}")

              get "/api/v1/client/portal_threads", headers: client_headers
              expect(response.body).not_to include("Old #{category}")
              get "/api/v1/client/portal_threads/#{thread.id}/activity", headers: client_headers
              expect(response.body).not_to include("Old #{category}")
            end
            expect(message.reload.attachment_ids).to eq([ attached.id, files["misc"].id ])
          end

          it "keeps the checklist status but not the file's title or id" do
            hidden.each do |category|
              requirement = create(:employee_document_requirement, company: company, employee: worker, client_document: files[category],
                status: "received", received_at: Time.current)
              get "/api/v1/client/employees/#{worker.id}/document_requirements", headers: client_headers
              expect(response).to have_http_status(:ok), response.body
              expect(response.parsed_body.fetch("data").sole).to include("status" => "received", "document_attached" => true,
                "client_document_id" => nil, "document_title" => nil)
              expect_hidden_text([ category ])
              requirement.destroy!
            end
          end

          it "leaves files out of credentials" do
            ModuleSwitch.turn_on!(company, "hr.checklists", actor: staff, expected_id: nil)
            type = EmployeeCredentials::Manager.create_type!(company: company, actor: staff,
              attrs: { name: "Health Certificate", owner_party: "client" })
            ModuleSwitch.turn_on!(company, "hr.credentials", actor: staff, expected_id: nil)
            ModuleSwitch.turn_on!(company, "hr.checklists.client_view", actor: staff, expected_id: nil, checks: { "staff_script" => "Passed" })
            EmployeeCredentials::Manager.record!(employee: worker, actor: staff,
              attrs: { company_credential_type_id: type.id, issued_on: "2026-01-01", client_document_id: files["identity"].id })

            get "/api/v1/client/employees/#{worker.id}/credentials", headers: client_headers
            expect(response).to have_http_status(:ok), response.body
            expect(response.parsed_body.fetch("linkable_documents").pluck("category")).to match_array(shown)
            expect(response.parsed_body.fetch("credentials").sole).not_to have_key("client_document")
            expect_hidden_text(hidden)
          end

          it "leaves files out of the W-4 summary" do
            enable_client_checklists!("hr.w4_summary")
            get "/api/v1/client/employees/#{worker.id}/w4_summary", headers: client_headers
            expect(response).to have_http_status(:ok), response.body
            expect(response.parsed_body.dig("data", "linked_documents").pluck("id"))
              .to eq(setting == "on" ? [ files["employee_onboarding"].id ] : [])
            expect_hidden_text(hidden)
          end

          it "hides an archived file's title and notes too" do
            hidden.each { |category| files[category].update_columns(archived_at: Time.current) }
            get "/api/v1/client/documents", headers: client_headers
            expect(response.parsed_body.fetch("data").pluck("category")).to match_array(shown)
            expect_hidden_text(hidden)
          end
        end
      end

      it "refuses to let a client manager use a hidden file's id" do
        thread = create(:client_portal_thread, company: company, created_by: staff)
        request = PortalFileRequest.create!(company: company, client_portal_thread: thread, requested_by: staff,
          requested_by_name_snapshot: staff.name, title: "Send it", category: "misc", status: "requested",
          request_fingerprint: "f" * 64)
        hidden.each do |category|
          post "/api/v1/client/portal_threads/#{thread.id}/messages", headers: headers(manager),
            params: { body: "Hi", document_ids: [ files[category].id ] }
          expect(response).to have_http_status(:unprocessable_entity)
          refused = response.body
          post "/api/v1/client/portal_threads/#{thread.id}/messages", headers: headers(manager), params: { body: "Hi", document_ids: [ 0 ] }
          expect(response.body).to eq(refused)

          post "/api/v1/client/portal_threads", headers: headers(manager), params: { subject: "Hi", document_ids: [ files[category].id ] }
          expect(response).to have_http_status(:unprocessable_entity)
          post "/api/v1/client/portal_file_requests/#{request.id}/respond", headers: headers(manager), params: { document_ids: [ files[category].id ] }
          expect(response).to have_http_status(:unprocessable_entity)
          delete "/api/v1/client/documents/#{files[category].id}", headers: headers(manager)
          expect(response).to have_http_status(:not_found)
        end
        expect(ClientPortalMessage.count).to eq(0)
      end

      it "gives another company's user nothing" do
        files.each_value do |file|
          %w[download preview activity].each do |action|
            get "/api/v1/client/documents/#{file.id}/#{action}", headers: headers(outsider, company_id: other_company.id)
            expect(response).to have_http_status(:not_found)
            get "/api/v1/client/documents/#{file.id}/#{action}", headers: headers(outsider)
            expect(response.status).to be_in([ 403, 404 ])
          end
        end
        get "/api/v1/client/documents", headers: headers(outsider, company_id: other_company.id)
        expect(response.parsed_body.fetch("data")).to eq([])
      end
    end
  end

  it "lets a client user keep using their own private upload, which colleagues can't see" do
    post "/api/v1/client/documents", headers: headers(manager), params: { title: "My worker's passport", category: "identity",
      employee_id: worker.id, file: portal_upload("passport.csv", "a,b\n", "text/csv") }
    expect(response).to have_http_status(:created), response.body
    own = ClientDocument.find(response.parsed_body.fetch("data").sole.fetch("id"))

    get "/api/v1/client/documents/#{own.id}/download", headers: headers(manager)
    expect(response).to have_http_status(:ok)
    [ headers(colleague), headers(viewer), viewing_as(colleague) ].each do |other|
      expect_not_found_like_a_missing_file(:get, "/download", own, other)
    end
    get "/api/v1/client/documents/#{own.id}/download", headers: viewing_as(manager)
    expect(response).to have_http_status(:ok)

    thread = create(:client_portal_thread, company: company, created_by: staff)
    post "/api/v1/client/portal_threads/#{thread.id}/messages", headers: headers(manager), params: { body: "Here", document_ids: [ own.id ] }
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.dig("data", "documents").pluck("id")).to eq([ own.id ])
    get "/api/v1/client/portal_threads/#{thread.id}", headers: headers(colleague)
    expect(response.parsed_body.dig("data", "messages").sole).to include("body" => "Here", "documents" => [], "document" => nil)
    expect(response.body).not_to include("passport")
    get "/api/v1/admin/portal_threads/#{thread.id}", headers: headers(staff)
    expect(response.parsed_body.dig("data", "messages").sole.fetch("documents").pluck("id")).to eq([ own.id ])
  end

  it "leaves a hidden file and its saved file name out of payroll submissions" do
    period = PayrollSubmissionPeriod.create!(company: company, start_date: Date.new(2026, 11, 2), end_date: Date.new(2026, 11, 15),
      status: "submitted", source: "schedule")
    submission = period.submissions.create!(company: company, revision: 1, submitted_by: staff, submitted_by_name_snapshot: staff.name,
      submitted_at: Time.current, content_fingerprint: "a" * 64, request_fingerprint: "b" * 64)
    files.values_at("identity", "misc").each.with_index(1) do |file, position|
      submission.submission_documents.create!(company: company, client_document: file, role: "attachment", position: position,
        sha256: "c" * 64, file_name_snapshot: file.file_name, file_size_snapshot: 10)
    end

    get "/api/v1/client/payroll_submission_periods/#{period.id}", headers: headers(manager)
    expect(response).to have_http_status(:ok), response.body
    documents = response.parsed_body.dig("data", "submissions").sole.fetch("documents")
    expect(documents.map { |row| row.dig("document", "id") }).to eq([ files["misc"].id ])
    expect_hidden_text(%w[identity])
  end

  it "answers a kept file they can't see exactly like a missing one" do
    period = PayrollSubmissionPeriod.create!(company: company, start_date: Date.new(2026, 11, 2), end_date: Date.new(2026, 11, 15),
      status: "submitted", source: "schedule")
    submission = period.submissions.create!(company: company, revision: 1, submitted_by: staff, submitted_by_name_snapshot: staff.name,
      submitted_at: Time.current, content_fingerprint: "a" * 64, request_fingerprint: "b" * 64)
    files.values_at("identity", "misc").each.with_index(1) do |file, position|
      submission.submission_documents.create!(company: company, client_document: file, role: "attachment", position: position,
        sha256: "c" * 64, file_name_snapshot: file.file_name, file_size_snapshot: 10)
    end
    company.update!(payroll_intake_source_types: %w[mosa_revel])
    answer = lambda do |id|
      post "/api/v1/client/payroll_submission_periods/#{period.id}/submissions", headers: headers(manager),
        params: { revel_payroll: synthetic_pdf, no_changes: true, workbook_choice: "none", based_on_revision: 1, keep_document_ids: [ id ] }
      [ response.status, response.body ]
    end

    missing = answer.call(ClientDocument.maximum(:id) + 100)
    expect(missing.first).to eq(422)
    expect(answer.call(files["identity"].id)).to eq(missing)
    expect(period.submissions.count).to eq(1)
    # A file they can see still carries forward.
    expect(answer.call(files["misc"].id).first).to eq(201)
    expect(period.submissions.reload.first.submission_documents.map(&:client_document_id)).to include(files["misc"].id)
  end

  it "doesn't let a credential reveal or replace an attached file they can't see" do
    ModuleSwitch.turn_on!(company, "hr.checklists", actor: staff, expected_id: nil)
    types = %w[Health Food].map do |name|
      EmployeeCredentials::Manager.create_type!(company: company, actor: staff, attrs: { name: "#{name} Certificate", owner_party: "client" })
    end
    ModuleSwitch.turn_on!(company, "hr.credentials", actor: staff, expected_id: nil)
    ModuleSwitch.turn_on!(company, "hr.checklists.client_view", actor: staff, expected_id: nil, checks: { "staff_script" => "Passed" })
    hidden, empty = types.zip([ files["identity"].id, nil ]).map do |type, document_id|
      EmployeeCredentials::Manager.record!(employee: worker, actor: staff,
        attrs: { company_credential_type_id: type.id, issued_on: "2026-01-01", client_document_id: document_id })
    end
    answer = lambda do |credential, document_id|
      patch "/api/v1/client/employees/#{worker.id}/credentials/#{credential.id}", headers: headers(manager),
        params: { client_document_id: document_id }, as: :json
      [ response.status, response.parsed_body["error"] ]
    end

    missing = ClientDocument.maximum(:id) + 100
    [ nil, 0, missing, files["identity"].id, files["employee_onboarding"].id ].each do |document_id|
      expect(answer.call(hidden, document_id)).to eq(answer.call(empty, document_id)), document_id.inspect
    end
    expect(answer.call(hidden, files["identity"].id)).to eq([ 422, "Linked document was not found for this company" ])
    expect(answer.call(hidden, files["misc"].id)).to eq([ 422, "This credential's file can't be changed here. Ask Cornerstone to update it." ])
    expect(hidden.reload.client_document_id).to eq(files["identity"].id)
    expect(answer.call(empty, files["misc"].id).first).to eq(200)
  end

  it "doesn't alert the client about a file they can't see" do
    available = lambda do |category|
      event = PortalNotificationEvent.new(company: company, subject: files[category], event_type: "client_upload")
      allow(event).to receive(:audience).and_return("client")
      PortalNotifications::Recipients.subject_available?(event)
    end
    expect(available.call("misc")).to be(true)
    expect(available.call("identity")).to be(false)
    expect(available.call("employee_onboarding")).to be(false)
  end

  describe "staff uploads" do
    def staff_upload(**params)
      post "/api/v1/admin/client_documents", headers: headers(staff),
        params: { employee_id: worker.id, file: portal_upload("scan.csv", "a,b\n", "text/csv") }.merge(params)
    end

    it "never shares an Identity file, even if the form asks" do
      show_sensitive!
      expect { staff_upload(category: "identity", visible_to_client: true) }.not_to change(ClientDocument, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to start_with("Identity files can't be shared with client users.")

      staff_upload(category: "identity")
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.fetch("data").sole).to include("visible_to_client" => false, "client_visibility" => "staff_only")
    end

    %w[employee_onboarding direct_deposit].each do |category|
      it "shares a #{category} file only when asked and the setting allows it" do
        expect { staff_upload(category: category, visible_to_client: true) }.not_to change(ClientDocument, :count)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.fetch("error")).to include("operating profile hides")

        show_sensitive!
        staff_upload(category: category)
        expect(response.parsed_body.fetch("data").sole).to include("visible_to_client" => false)
        staff_upload(category: category, visible_to_client: true)
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.fetch("data").sole).to include("visible_to_client" => true, "client_visibility" => "shared")
      end
    end

    it "returns a saved keyed upload after the setting is turned off, and refuses a new one" do
      attrs = { category: "direct_deposit", visible_to_client: true }
      show_sensitive!
      staff_upload(**attrs, upload_key: "first")
      expect(response).to have_http_status(:created), response.body
      saved = response.parsed_body.fetch("data").pluck("id")

      company.client_operating_profiles.find_each { |profile| profile.update_columns(options: profile.options.except("client_portal")) }
      expect(CompanyFeatures.for(company).sensitive_documents_visible?).to be(false)
      expect_any_instance_of(R2StorageService).not_to receive(:upload)
      expect { staff_upload(**attrs, upload_key: "first") }.not_to change(ClientDocument, :count)
      expect(response).to be_successful, response.body
      expect(response.parsed_body.fetch("data").pluck("id")).to eq(saved)

      [ { upload_key: "second" }, {} ].each do |key|
        expect { staff_upload(**attrs, **key) }.not_to change(ClientDocument, :count)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.fetch("error")).to include("operating profile hides")
      end
    end

    it "still shares other categories by default" do
      staff_upload(category: "misc")
      expect(response.parsed_body).to include("message" => "Document shared successfully")
      expect(response.parsed_body.fetch("data").sole).to include("visible_to_client" => true, "client_visibility" => "shared")
    end

    it "tells staff who can see each file, and only offers files the client can see as attachments" do
      create(:client_document, company: company, uploaded_by: manager, category: "identity", title: "Client passport")
      get "/api/v1/admin/client_documents", headers: headers(staff)
      expect(response.parsed_body.dig("meta", "sensitive_documents_visible")).to be(false)
      access = response.parsed_body.fetch("data").to_h { |row| [ row["title"], row["client_visibility"] ] }
      expect(access).to include(files["misc"].title => "shared", files["identity"].title => "staff_only",
        files["employee_onboarding"].title => "staff_only", "Client passport" => "uploader_only")

      get "/api/v1/admin/client_documents", params: { attachable: true }, headers: headers(staff)
      expect(response.parsed_body.fetch("data").pluck("title")).to eq([ files["misc"].title ])
    end

    it "refuses to attach a hidden file to a message to the client" do
      thread = create(:client_portal_thread, company: company, created_by: staff)
      post "/api/v1/admin/portal_threads/#{thread.id}/messages", headers: headers(staff),
        params: { body: "See this", document_ids: [ files["identity"].id ] }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(ClientPortalMessage.count).to eq(0)
    end
  end
end
