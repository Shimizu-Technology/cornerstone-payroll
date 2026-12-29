# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

# A contractor's 1099-NEC Copy B in the employee app, posted the way W-2GU
# copies are: staff post the year's final copies once the 1099s are marked
# ready, each contractor gets their own frozen PDF and an email notice, and
# reads only their own through their link. Paper Copy B still goes out.
# Real Clerk token checks under the RLS guard in raise mode; only R2 is a
# double. Fictional people; every TIN uses the never-issued 000 area.
RSpec.describe "Contractor 1099-NEC copies in the employee app", type: :request do
  include EmployeeLinkHelpers
  include ActiveJob::TestHelper
  include PdfBoxText

  let(:organization) { create(:organization) }
  let!(:company) do
    create(:company, organization: organization, name: "Example Studio", ein: "98-7654321", address_line1: "1 Example Way",
      city: "Hagatna", state: "GU", zip: "96910", phone: "671-555-0100")
  end
  let!(:department) { create(:department, company: company) }
  let!(:contractor) do
    create(:employee, :contractor, company: company, department: department, first_name: "Casey", last_name: "Synthetic",
      ssn_encrypted: "000-11-4821", address_line1: "7 Sample Rd", city: "Maite", state: "GU", zip: "96910", w9_on_file: true,
      email: "casey.own@example.net", email_verified_at: 1.day.ago)
  end
  let!(:other_contractor) do
    create(:employee, :contractor, company: company, department: department, first_name: "Robin", last_name: "Fictional",
      ssn_encrypted: "000-22-7310", address_line1: "9 Sample Rd", city: "Dededo", state: "GU", zip: "96929", w9_on_file: true,
      email: "robin.own@example.net", email_verified_at: 1.day.ago)
  end
  let!(:employee) do
    create(:employee, company: company, department: department, first_name: "Jordan", last_name: "Placeholder",
      ssn_encrypted: "000-33-1357", email: "jordan.own@example.net", email_verified_at: 1.day.ago)
  end
  let!(:staff) { create(:user, role: :admin, company: company, organization: organization, clerk_id: "user_staff") }
  let(:casey_user) { create(:user, role: :portal_employee, company: company, clerk_id: "user_casey", email: "casey.own@example.net") }
  let(:robin_user) { create(:user, role: :portal_employee, company: company, clerk_id: "user_robin", email: "robin.own@example.net") }
  let(:jordan_user) { create(:user, role: :portal_employee, company: company, clerk_id: "user_jordan", email: "jordan.own@example.net") }
  let!(:casey_link) { EmployeeAccountLink.create!(user: casey_user, company: company, employee: contractor, status: "active", activated_at: 1.day.ago) }
  let!(:robin_link) { EmployeeAccountLink.create!(user: robin_user, company: company, employee: other_contractor, status: "active", activated_at: 1.day.ago) }
  let!(:jordan_link) { EmployeeAccountLink.create!(user: jordan_user, company: company, employee: employee, status: "active", activated_at: 1.day.ago) }
  let!(:threshold) { create(:information_return_threshold, tax_year: 2026, threshold_amount: 2_000) }
  let(:stored) { {} }
  let(:storage) { instance_double(R2StorageService) }
  let(:staff_headers) { bearer("user_staff").merge("X-Company-Id" => company.id.to_s) }

  around do |example|
    previous = ENV.to_h.slice("PORTAL_EMAIL_NOTIFICATIONS_ENABLED", "PORTAL_EMAIL_TRANSPORT")
    ENV["PORTAL_EMAIL_NOTIFICATIONS_ENABLED"] = "true"
    ENV["PORTAL_EMAIL_TRANSPORT"] = "capture"
    PortalNotifications::Transport.clear_captured!
    example.run
  ensure
    %w[PORTAL_EMAIL_NOTIFICATIONS_ENABLED PORTAL_EMAIL_TRANSPORT].each { |key| ENV[key] = previous[key] }
    PortalNotifications::Transport.clear_captured!
  end

  before do
    enable_tax_forms!(company)
    allow(R2StorageService).to receive(:new).and_return(storage)
    allow(storage).to receive(:upload) { |key, bytes, **| stored[key] = bytes.dup.b }
    allow(storage).to receive(:download) { |key| stored[key] }
    allow(storage).to receive(:delete) { |key| stored.delete(key) }
    pay_contractor(contractor, 3_000)
    pay_contractor(other_contractor, 2_500)
  end

  def enable_tax_forms!(target, tax_forms: true)
    target.client_operating_profiles.where(effective_on: PayrollBusinessClock.today).delete_all
    target.client_operating_profiles.create!(
      effective_on: PayrollBusinessClock.today, version: target.client_operating_profiles.count + 1,
      offering: "payroll_service", hours_source: "manual", employee_portal_enabled: true,
      options: { "employee_portal" => { "features" => { "stubs" => true, "tax_forms" => tax_forms } } }
    )
    activate_employee_app!(target)
  end

  def pay_contractor(worker, amount, pay_date: Date.new(2026, 5, 8))
    period = PayPeriod.find_by(company: worker.company, pay_date: pay_date) ||
      create(:pay_period, :committed, company: worker.company, start_date: pay_date - 17.days, end_date: pay_date - 3.days, pay_date: pay_date)
    create(:payroll_item, company: worker.company, employee: worker, pay_period: period, employment_type: "contractor",
      gross_pay: amount, net_pay: amount, withholding_tax: 0, social_security_tax: 0, medicare_tax: 0,
      employer_social_security_tax: 0, employer_medicare_tax: 0)
  end

  def decide!(form_1099: "cornerstone")
    { "w2_gu" => "client", "form_1099" => form_1099 }.each do |filing_type, party|
      put "/api/v1/admin/payroll_filing_responsibilities", headers: staff_headers, as: :json, params: {
        responsibility: { tax_year: 2026, filing_types: [ filing_type ], responsible_party: party, imported_payroll_inclusion: "included" }
      }
      expect(response).to have_http_status(:ok), response.body
    end
  end

  def mark_ready!
    get "/api/v1/admin/year_end/checklist", headers: staff_headers, params: { year: 2026 }
    expect(response).to have_http_status(:ok), response.body
    step = response.parsed_body.dig("data", "steps").find { |entry| entry["key"] == "form_1099_ready" }
    post "/api/v1/admin/year_end/form_1099_mark_ready", headers: staff_headers, as: :json,
      params: { form_1099: { tax_year: 2026, inputs_fingerprint: step.dig("data", "inputs_fingerprint"), notes: "Checked against the W-9s" } }
    expect(response).to have_http_status(:ok), response.body
  end

  def final!
    decide!
    mark_ready!
  end

  def post_copies!(form: "form_1099_nec")
    perform_enqueued_jobs(only: [ PostEmployeeForm1099NecCopiesJob, PostEmployeeW2GuCopiesJob, DispatchEmployeeTaxFormNoticesJob ]) do
      post "/api/v1/admin/employee_tax_forms/post_copies", headers: staff_headers, as: :json, params: { year: 2026, form: form }
    end
  end

  def staff_list(form: "form_1099_nec")
    get "/api/v1/admin/employee_tax_forms", headers: staff_headers, params: { year: 2026, form: form }
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def app_headers(link, subject)
    bearer(subject).merge("X-Employee-Link-Id" => link.id.to_s)
  end

  def casey_headers = app_headers(casey_link, "user_casey")
  def robin_headers = app_headers(robin_link, "user_robin")
  def jordan_headers = app_headers(jordan_link, "user_jordan")

  def forms(headers)
    get "/api/v1/employee/tax_forms", headers: headers
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("tax_forms")
  end

  def copy_of(person)
    EmployeeDocument.form_1099_nec_forms.find_by!(company_id: person.company_id, employee_id: person.id)
  end

  def pdf_text(bytes)
    PDF::Reader.new(StringIO.new(bytes)).pages.flat_map { |page| [ page.text, *pdf_rows(page) ] }.join("\n")
  end

  def expect_empty_not_found
    expect([ response.status, response.body ]).to eq([ 404, "" ])
  end

  def frozen_copy!(person, tax_form: "form_1099_nec")
    bytes = "%PDF-1.4 #{tax_form} #{person.id}"
    key = "employee_documents/test/#{tax_form}-#{person.id}.pdf"
    stored[key] = bytes.b
    EmployeeDocument.create!(company_id: person.company_id, employee: person, tax_year: 2026, tax_form: tax_form, revision: 1,
      status: "posted", storage_key: key, sha256: Digest::SHA256.hexdigest(bytes), posted_at: Time.current)
  end

  describe "publishing" do
    it "posts nothing until the 1099s are final, and says why" do
      post_copies!
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("blocker" => "not_filed")

      decide!
      post_copies!
      expect(response.parsed_body).to include("blocker" => "not_final")
      expect(staff_list).to include("can_post" => false, "blocker" => "not_final", "tax_form" => "form_1099_nec")

      # A ready mark that no longer matches the inputs isn't final either.
      mark_ready!
      pay_contractor(contractor, 400, pay_date: Date.new(2026, 6, 5))
      post_copies!
      expect(response.parsed_body).to include("blocker" => "not_final")

      # The job checks again on its own.
      expect(PostEmployeeForm1099NecCopiesJob.perform_now(company.id, 2026, staff.id).status).to eq(:not_final)
      expect(EmployeeDocument.count).to eq(0)
      expect(stored).to be_empty
    end

    it "is refused while the app's tax forms are off, and for an unknown form" do
      final!
      enable_tax_forms!(company, tax_forms: false)
      post_copies!
      expect(response.parsed_body).to include("blocker" => "feature_off")

      post "/api/v1/admin/employee_tax_forms/post_copies", headers: staff_headers, as: :json, params: { year: 2026, form: "w9" }
      expect(response).to have_http_status(:unprocessable_content)
      expect(EmployeeDocument.count).to eq(0)
    end

    it "freezes one final Copy B per contractor, notifies each by email, and a rerun posts nothing new" do
      final!
      expect(staff_list).to include("can_post" => true, "blocker" => nil, "available_through" => "2027-10-15")
      post_copies!
      expect(response).to have_http_status(:accepted)

      documents = EmployeeDocument.form_1099_nec_forms.order(:employee_id)
      expect(documents.map(&:employee_id)).to contain_exactly(contractor.id, other_contractor.id)
      documents.each do |document|
        expect(document).to have_attributes(company_id: company.id, tax_year: 2026, revision: 1, status: "posted", corrected: false)
        expect(document.storage_key).to include("employee_#{document.employee_id}/form_1099_nec_2026/1-#{document.sha256}")
        expect(Digest::SHA256.hexdigest(stored.fetch(document.storage_key))).to eq(document.sha256)
        expect(document.payroll_facts_sha256).to match(/\A\h{64}\z/)
      end
      # The W-2 employee gets no 1099.
      expect(EmployeeDocument.tax_forms.where(employee_id: employee.id)).to be_empty

      text = pdf_text(stored.fetch(copy_of(contractor).storage_key))
      expect(text).to include("Synthetic", "Example Studio", "***-**-4821", "3000.00")
      expect(text).not_to include("Fictional", "000-11-4821", "000114821", "7310", "DRAFT", "contractor 1 of")

      audit = AuditLog.where(action: "employee_tax_forms#posted").sole
      expect(audit).to have_attributes(user_id: staff.id, company_id: company.id, event_category: "employee_portal")
      expect(audit.metadata).to include("tax_year" => 2026, "tax_form" => "form_1099_nec", "posted_count" => 2)
      expect(audit.to_json).not_to include("4821", "7310")

      emails = PortalNotifications::Transport.captured
      expect(emails.map { |email| email[:to] }).to contain_exactly("casey.own@example.net", "robin.own@example.net")
      email = emails.find { |row| row[:to] == "casey.own@example.net" }
      expect(email[:subject]).to eq("IMPORTANT TAX RETURN DOCUMENT AVAILABLE")
      expect(email[:text]).to include("Your 2026 Form 1099-NEC from Example Studio is now available", "#{EmployeeLinkHelpers::APP_URL}/taxes",
        "paper copy")
      expect(email[:text]).not_to match(/\$|3,000|3000|4821|Synthetic|W-2GU/)
      notice = EmployeeDocumentNotice.find_by!(employee_document: copy_of(contractor))
      expect(notice).to have_attributes(kind: "form_1099_nec_available", status: "sent", recipient_email: "casey.own@example.net")

      expect(staff_list.fetch("documents").map { |row| row.values_at("tax_form", "inputs_changed_since_posting") })
        .to eq([ [ "form_1099_nec", false ] ] * 2)
      # The W-2 list stays apart.
      expect(staff_list(form: "w2gu").fetch("documents")).to be_empty

      expect { post_copies! }.not_to change(EmployeeDocument, :count)
      expect(response).to have_http_status(:accepted)
      expect(AuditLog.where(action: "employee_tax_forms#posted").count).to eq(1)
      expect { DispatchEmployeeTaxFormNoticesJob.perform_now(company.id) }.not_to(change { PortalNotifications::Transport.captured.size })
    end

    it "keeps committed copies' files when the notice job can't be queued, and the sweep sends the notices" do
      final!
      allow(DispatchEmployeeTaxFormNoticesJob).to receive(:perform_later).and_raise(RuntimeError, "queue unavailable")
      allow(Rails.error).to receive(:report).and_call_original

      result = EmployeeDocuments::PostForm1099NecCopies.new(company: company, year: 2026, user: staff).call

      expect(result.status).to eq(:posted)
      expect(Rails.error).to have_received(:report).with(an_instance_of(RuntimeError), hash_including(handled: true))
      documents = EmployeeDocument.form_1099_nec_forms.where(company_id: company.id)
      expect(documents.map(&:employee_id)).to contain_exactly(contractor.id, other_contractor.id)
      documents.each { |document| expect(Digest::SHA256.hexdigest(stored.fetch(document.storage_key))).to eq(document.sha256) }
      expect(stored.keys).to match_array(documents.map(&:storage_key))
      notices = EmployeeDocumentNotice.where(company_id: company.id)
      expect(notices.pluck(:kind, :status)).to eq([ %w[form_1099_nec_available pending] ] * 2)

      # The recurring sweep sends what is pending.
      allow(DispatchEmployeeTaxFormNoticesJob).to receive(:perform_later).and_call_original
      DispatchEmployeeTaxFormNoticesJob.perform_now
      expect(notices.reload.pluck(:status)).to eq(%w[sent sent])
      expect(PortalNotifications::Transport.captured.map { |email| email[:to] })
        .to contain_exactly("casey.own@example.net", "robin.own@example.net")
    end

    it "commits nothing when the app's tax forms are turned off while the copies are drawn" do
      final!
      allow_any_instance_of(Form1099NecOfficialCopies).to receive(:generate).and_wrap_original do |original, *args|
        bytes = original.call(*args)
        enable_tax_forms!(company, tax_forms: false)
        bytes
      end

      # As in a request: features and queries read once are cached.
      result = ActiveRecord::Base.cache do
        CompanyFeatures.with_cache { EmployeeDocuments::PostForm1099NecCopies.new(company: company, year: 2026, user: staff).call }
      end

      expect(result.status).to eq(:changed)
      expect(EmployeeDocument.count).to eq(0)
      expect(EmployeeDocumentNotice.count).to eq(0)
      expect(stored).to be_empty
      expect(AuditLog.where(action: "employee_tax_forms#posted")).to be_empty
    end

    it "keeps a worker's W-2GU and 1099-NEC for the same year apart" do
      w2 = frozen_copy!(contractor, tax_form: "w2gu")
      final!
      post_copies!

      nec = copy_of(contractor)
      expect(nec).to have_attributes(revision: 1, tax_form: "form_1099_nec")
      expect(forms(casey_headers).map { |form| form.values_at("id", "kind") })
        .to eq([ [ w2.id.to_s, "w2gu" ], [ nec.id.to_s, "form_1099_nec" ] ])
    end
  end

  describe "listing and downloading" do
    before do
      final!
      post_copies!
    end

    it "lists the contractor's own 1099-NEC and downloads the frozen file" do
      mine = copy_of(contractor)
      expect(forms(casey_headers)).to eq([ {
        "id" => mine.id.to_s, "tax_year" => 2026, "kind" => "form_1099_nec", "status" => "posted", "corrected" => false,
        "posted_at" => mine.posted_at.iso8601, "pdf_available" => true,
        # Read from the posted copy: Box 1 only, since nothing was withheld (Box 4 stays empty).
        "amounts" => { "box1" => "3000.00" },
        "available_through" => "2027-10-15"
      } ])

      get "/api/v1/employee/tax_forms/#{mine.id}/pdf", headers: casey_headers
      expect(response).to have_http_status(:ok)
      expect(response.headers["Content-Disposition"]).to include('filename="1099-nec-2026.pdf"')
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(response.body.b).to eq(stored.fetch(mine.storage_key))
      download = AuditLog.where(action: "employee_tax_form#pdf_downloaded").sole
      expect(download.metadata).to include("tax_year" => 2026, "tax_form" => "form_1099_nec", "employee_id" => contractor.id)
    end

    it "keeps another contractor's copy out with the same empty 404" do
      theirs = copy_of(other_contractor)
      expect(forms(casey_headers).map { |form| form["id"] }).to eq([ copy_of(contractor).id.to_s ])
      get "/api/v1/employee/tax_forms/#{theirs.id}", headers: casey_headers
      expect_empty_not_found
      get "/api/v1/employee/tax_forms/#{theirs.id}/pdf", headers: casey_headers
      expect_empty_not_found
      expect(forms(robin_headers).map { |form| form["id"] }).to eq([ theirs.id.to_s ])
    end

    it "shows an employee no 1099 and refuses theirs to them" do
      expect(forms(jordan_headers)).to eq([])
      get "/api/v1/employee/tax_forms/#{copy_of(contractor).id}/pdf", headers: jordan_headers
      expect_empty_not_found
    end

    it "keeps other companies' copies out, and each link sees only its own company" do
      other_company = create(:company, organization: organization, name: "Harbor Example")
      enable_tax_forms!(other_company)
      other_department = create(:department, company: other_company)
      second_job = create(:employee, :contractor, company: other_company, department: other_department, ssn_encrypted: "000-44-2468")
      other_link = EmployeeAccountLink.create!(user: casey_user, company: other_company, employee: second_job, status: "active",
        activated_at: 1.day.ago)
      outsider = create(:employee, :contractor, company: other_company, department: other_department, ssn_encrypted: "000-55-3579")
      theirs = frozen_copy!(second_job)
      foreign = frozen_copy!(outsider)

      expect(forms(casey_headers).map { |form| form["id"] }).to eq([ copy_of(contractor).id.to_s ])
      [ theirs, foreign ].each do |document|
        get "/api/v1/employee/tax_forms/#{document.id}/pdf", headers: casey_headers
        expect_empty_not_found
      end

      other_headers = app_headers(other_link, "user_casey")
      expect(forms(other_headers).map { |form| form["id"] }).to eq([ theirs.id.to_s ])
      get "/api/v1/employee/tax_forms/#{copy_of(contractor).id}/pdf", headers: other_headers
      expect_empty_not_found
      get "/api/v1/employee/tax_forms/#{foreign.id}", headers: other_headers
      expect_empty_not_found

      # Staff of this company can't withdraw the other company's copy.
      post "/api/v1/admin/employee_tax_forms/#{foreign.id}/withdraw", headers: staff_headers, as: :json, params: { reason: "Wrong amount" }
      expect(response).to have_http_status(:not_found)
      TenantScope.as_system(reason: "Spec reads another company's copy") { expect(foreign.reload.status).to eq("posted") }
    end
  end

  describe "a corrected 1099" do
    before do
      final!
      post_copies!
    end

    it "flags changed figures, and a withdrawn copy tells the contractor a corrected form is coming without reposting" do
      mine = copy_of(contractor)
      pay_contractor(contractor, 400, pay_date: Date.new(2026, 6, 5))
      flags = staff_list.fetch("documents").to_h { |row| [ row["employee_id"], row["inputs_changed_since_posting"] ] }
      expect(flags).to eq(contractor.id => true, other_contractor.id => true)

      post "/api/v1/admin/employee_tax_forms/#{mine.id}/withdraw", headers: staff_headers, as: :json, params: { reason: "Box 1a was low" }
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("document", "status")).to eq("withdrawn")
      audit = AuditLog.where(action: "employee_tax_forms#withdrawn").sole
      expect(audit.metadata).to include("tax_form" => "form_1099_nec", "employee_id" => contractor.id, "reason" => "Box 1a was low")

      expect(forms(casey_headers).sole).to include("id" => mine.id.to_s, "status" => "withdrawn", "pdf_available" => false)
      get "/api/v1/employee/tax_forms/#{mine.id}/pdf", headers: casey_headers
      expect_empty_not_found

      # Marked ready again on the new figures, a rerun leaves the withdrawn copy as it is.
      mark_ready!
      expect { post_copies! }.not_to change(EmployeeDocument, :count)
      expect(mine.reload).to be_withdrawn
      expect(forms(casey_headers).sole).to include("status" => "withdrawn")
    end
  end

  describe "a contractor with no 1099 yet" do
    it "gets an empty list, not an error" do
      expect(forms(casey_headers)).to eq([])
    end
  end
end
