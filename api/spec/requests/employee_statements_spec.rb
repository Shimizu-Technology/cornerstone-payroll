# frozen_string_literal: true

require "rails_helper"

# The employee app's pay stubs (M4-4c), with real Clerk token verification and
# the RLS guard in raise mode (spec/rails_helper.rb). Only R2 is a double.
RSpec.describe "Employee statements", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, name: "Alpha Grill") }
  let(:employee) { create(:employee, company: company, first_name: "Jordan", last_name: "Reyes", email: nil) }
  let(:worker) { create(:user, role: :portal_employee, company: company, clerk_id: "user_jordan") }
  let!(:link) { EmployeeAccountLink.create!(user: worker, company: company, employee: employee, status: "active") }
  let(:stored) { {} }
  let(:storage) { instance_double(R2StorageService) }

  before do
    enable_stubs!(company)
    allow(R2StorageService).to receive(:new).and_return(storage)
    allow(storage).to receive(:upload) { |key, bytes, **| stored[key] = bytes.dup.b }
    allow(storage).to receive(:download) { |key| stored[key] }
    allow(storage).to receive(:delete) { |key| stored.delete(key) }
  end

  def enable_stubs!(target, stubs: true)
    target.client_operating_profiles.create!(
      effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service", hours_source: "manual",
      employee_portal_enabled: true, options: { "employee_portal" => { "features" => { "stubs" => stubs } } }
    )
    activate_employee_app!(target)
  end

  def headers_for(target_link = link, subject: "user_jordan")
    bearer(subject).merge("X-Employee-Link-Id" => target_link.id.to_s)
  end

  def period_on(pay_date, target = company, **attributes)
    create(:pay_period, :committed, company: target, start_date: pay_date - 13, end_date: pay_date - 6, pay_date: pay_date,
      committed_at: pay_date.to_time - 2.days, **attributes)
  end

  def item_for(period, person = employee, net: 900, **attributes)
    create(:payroll_item, pay_period: period, employee: person, gross_pay: net + 100, net_pay: net, hours_worked: 80,
      payment_delivery_method: "direct_deposit", **attributes)
  end

  def post_stub!(item, revision: 1, status: "posted", replaces: nil, payment_line: "Direct deposit")
    bytes = "%PDF-1.4 stub #{item.id} revision #{revision}"
    key = "employee_documents/test/#{item.id}-#{revision}.pdf"
    stored[key] = bytes.b
    EmployeeDocument.create!(company_id: item.company_id, payroll_item: item, revision: revision, status: status,
      storage_key: key, sha256: Digest::SHA256.hexdigest(bytes), posted_at: Time.current, payment_line: payment_line,
      corrected: replaces.present?, replaces_document: replaces)
  end

  def stub_on(pay_date, **attributes)
    post_stub!(item_for(period_on(pay_date), **attributes))
  end

  def list(params = nil, headers: headers_for)
    get "/api/v1/employee/statements", params: params, headers: headers
    response.parsed_body
  end

  def listed_ids(params = nil)
    body = list(params)
    expect(response).to have_http_status(:ok)
    body.fetch("statements").map { |row| row.fetch("id") }
  end

  def quickbooks_check!(person = employee, pay_date:, **attributes)
    create(:historical_paycheck, employee: person, company: person.company, pay_date: pay_date,
      period_start: pay_date - 13, period_end: pay_date - 6, **attributes)
  end

  describe "GET /api/v1/employee/statements" do
    it "lists only this employee's posted stubs in this company, newest first, without caching" do
      older = stub_on(Date.new(2026, 9, 24))
      newer = stub_on(Date.new(2026, 10, 8))
      coworker = create(:employee, company: company)
      post_stub!(item_for(period_on(Date.new(2026, 10, 22)), coworker))
      other_company = create(:company, organization: organization)
      enable_stubs!(other_company)
      outsider = create(:employee, company: other_company)
      post_stub!(item_for(period_on(Date.new(2026, 10, 22), other_company), outsider))

      body = list
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to eq("no-store")
      expect(body.fetch("statements").map { |row| row.fetch("id") }).to eq([ newer.id.to_s, older.id.to_s ])
      expect(body.fetch("years")).to eq([ 2026 ])
      expect(body.fetch("next_page")).to be_nil

      row = body.fetch("statements").first
      expect(row).to include("source" => "payroll", "pdf_available" => true, "corrected" => false, "net_pay" => "900.00",
        "total_hours" => "80.00", "source_label" => nil)
      expect(row.dig("pay_period", "pay_date")).to eq("2026-10-08")
      expect(row.fetch("payment")).to include("method" => "direct_deposit", "status" => "pending")
      expect(row).not_to have_key("has_source_entries")
    end

    it "shows financial withdrawals and paper voids while keeping drafts and unposted items out" do
      shown = stub_on(Date.new(2026, 9, 10))
      draft = post_stub!(item_for(period_on(Date.new(2026, 9, 24))))
      draft.payroll_item.pay_period.update_columns(status: "draft", correction_status: "voided")
      voided_run = post_stub!(item_for(period_on(Date.new(2026, 10, 8))))
      voided_run.payroll_item.pay_period.update_columns(correction_status: "voided")
      reversed = post_stub!(item_for(period_on(Date.new(2026, 10, 22))))
      reversed.payroll_item.update_columns(payroll_reversed_at: Time.current, payroll_reversal_reason: "Reversed in a spec",
        payroll_reversed_by_id: create(:user, role: :admin, company: company).id)
      voided_check = post_stub!(item_for(period_on(Date.new(2026, 11, 5))))
      voided_check.payroll_item.update_columns(voided: true)
      withdrawn = post_stub!(item_for(period_on(Date.new(2026, 11, 12))), status: "withdrawn")
      item_for(period_on(Date.new(2026, 11, 19)))

      expect(listed_ids).to eq([ voided_check.id, reversed.id, voided_run.id, shown.id ].map(&:to_s))
      [ voided_run, reversed ].each do |document|
        get "/api/v1/employee/statements/#{document.id}", headers: headers_for
        expect(response.parsed_body).to include("status" => "withdrawn", "pdf_available" => false,
          "notice" => "This pay stub was withdrawn. A corrected one will follow.")
        expect(response.parsed_body).not_to have_key("net_pay")
      end
      [ voided_run, reversed, voided_check ].each do |document|
        get "/api/v1/employee/statements/#{document.id}/pdf", headers: headers_for
        expect(response).to have_http_status(:not_found)
      end
      [ draft, withdrawn ].each do |document|
        get "/api/v1/employee/statements/#{document.id}", headers: headers_for
        expect([ response.status, response.body ]).to eq([ 404, "" ])
        get "/api/v1/employee/statements/#{document.id}/pdf", headers: headers_for
        expect([ response.status, response.body ]).to eq([ 404, "" ])
      end
    end

    it "pages in SQL with a year filter and lists the years" do
      dates = (0...23).map { |n| Date.new(2026, 1, 8) + (n * 14) }
      documents = dates.map { |date| stub_on(date) }
      last_year = stub_on(Date.new(2025, 12, 24))

      first = list
      expect(first.fetch("statements").size).to eq(20)
      expect(first.fetch("next_page")).to eq(2)
      expect(first.fetch("years")).to eq([ 2026, 2025 ])
      second = list({ page: 2 })
      expect(second.fetch("statements").map { |row| row["id"] }).to eq(
        documents.first(3).reverse.map { |doc| doc.id.to_s } + [ last_year.id.to_s ]
      )
      expect(second.fetch("next_page")).to be_nil
      expect(listed_ids({ year: 2025 })).to eq([ last_year.id.to_s ])
      expect(listed_ids({ year: 2024 })).to eq([])

      [ { year: "26" }, { year: "2026x" }, { page: "0" }, { page: "-1" }, { page: "abc" } ].each do |params|
        list(params)
        expect(response).to have_http_status(:bad_request), params.inspect
      end
    end

    it "compares each regular check with the regular check before it, across pages and years" do
      dates = (0...21).map { |n| Date.new(2025, 12, 18) + (n * 14) }
      documents = dates.each_with_index.map { |date, n| stub_on(date, net: 900 + n, hours_worked: 80 - n) }
      bonus = post_stub!(item_for(period_on(Date.new(2026, 9, 17), run_purpose: "bonus"), net: 500))

      rows = list.fetch("statements")
      expect(rows.first.fetch("id")).to eq(documents.last.id.to_s)
      expect(rows.first.fetch("previous")).to include("id" => documents[-2].id.to_s, "net_pay" => "919.00",
        "pay_date" => dates[-2].iso8601)
      expect(rows.find { |row| row["id"] == bonus.id.to_s }.fetch("previous")).to be_nil
      # The page's last regular check finds its previous one on the next page.
      expect(rows.size).to eq(20)
      expect(rows.last.fetch("id")).to eq(documents[2].id.to_s)
      expect(rows.last.fetch("previous")).to include("id" => documents[1].id.to_s)

      january = list({ year: 2026, page: 2 }).fetch("statements").sole
      expect(january.fetch("id")).to eq(documents[1].id.to_s)
      expect(january.fetch("previous")).to include("id" => documents.first.id.to_s, "pay_date" => "2025-12-18")
      expect(list({ year: 2025 }).fetch("statements").sole.fetch("previous")).to be_nil
    end

    it "is a bare 404 when the stubs switch or the app is off" do
      stub_on(Date.new(2026, 10, 8))
      company.client_operating_profiles.sole.update_columns(options: { "employee_portal" => { "features" => { "stubs" => false } } })
      list
      expect([ response.status, response.body ]).to eq([ 404, "" ])
      expect(AuditLog.where(action: "employee_statement#listed")).to be_empty

      company.client_operating_profiles.sole.update_columns(employee_portal_enabled: false,
        options: { "employee_portal" => { "features" => { "stubs" => true } } })
      list
      expect([ response.status, response.body ]).to eq([ 404, "" ])
    end

    it "audits each list, view and download under employee_portal" do
      document = stub_on(Date.new(2026, 10, 8))
      list({ year: 2026 })
      get "/api/v1/employee/statements/#{document.id}", headers: headers_for
      get "/api/v1/employee/statements/#{document.id}/pdf", headers: headers_for

      logs = AuditLog.where(company_id: company.id, event_category: "employee_portal").order(:id)
      expect(logs.map { |log| [ log.action, log.record_type, log.record_id ] }).to eq([
        [ "employee_statement#listed", "EmployeeAccountLink", link.id ],
        [ "employee_statement#viewed", "EmployeeDocument", document.id ],
        [ "employee_statement#pdf_downloaded", "EmployeeDocument", document.id ]
      ])
      expect(logs.map(&:user_id).uniq).to eq([ worker.id ])
      expect(logs.map { |log| [ log.actor_type, log.ip_address ] }.uniq).to eq([ [ "employee", "127.0.0.1" ] ])
      expect(logs.first.metadata).to include("year" => 2026, "page" => 1, "count" => 1, "employee_id" => employee.id)
      expect(logs.last.metadata).to include("sha256" => document.sha256, "revision" => 1)
      expect(AuditLog.where(action: [ "employee_portal/statements#index", "employee_portal/statements#show",
        "employee_portal/statements#pdf" ])).to be_empty
    end
  end

  describe "isolation" do
    it "never opens another employee's, company's or link's statement" do
      mine = stub_on(Date.new(2026, 10, 8))
      coworker = create(:employee, company: company)
      theirs = post_stub!(item_for(period_on(Date.new(2026, 10, 8)), coworker))
      second_company = create(:company, organization: organization)
      enable_stubs!(second_company)
      second_employee = create(:employee, company: second_company, first_name: "Jordan", last_name: "Reyes")
      second_link = EmployeeAccountLink.create!(user: worker, company: second_company, employee: second_employee, status: "active")
      elsewhere = post_stub!(item_for(period_on(Date.new(2026, 10, 8), second_company), second_employee))
      other_user = create(:user, role: :portal_employee, company: company, clerk_id: "user_other")
      other_link = EmployeeAccountLink.create!(user: other_user, company: company, employee: coworker, status: "active")
      coworker_check = quickbooks_check!(coworker, pay_date: Date.new(2026, 1, 20))

      [ theirs, elsewhere ].each do |document|
        [ "", "/pdf" ].each do |suffix|
          get "/api/v1/employee/statements/#{document.id}#{suffix}", headers: headers_for
          expect([ response.status, response.body ]).to eq([ 404, "" ])
        end
      end
      get "/api/v1/employee/statements/qb-#{coworker_check.id}", headers: headers_for
      expect([ response.status, response.body ]).to eq([ 404, "" ])

      # The same login sees each company's stub only through that company's link.
      expect(list(headers: headers_for(second_link)).fetch("statements").map { |row| row["id"] }).to eq([ elsewhere.id.to_s ])
      get "/api/v1/employee/statements/#{mine.id}", headers: headers_for(second_link)
      expect(response).to have_http_status(:not_found)
      # Another person's link isn't usable with this login.
      get "/api/v1/employee/statements", headers: headers_for(other_link)
      expect([ response.status, response.body ]).to eq([ 404, "" ])
      get "/api/v1/employee/statements/#{theirs.id}", headers: headers_for(other_link, subject: "user_other")
      expect(response).to have_http_status(:ok)

      [ "0", "-1", "abc", "1e3", "qb-0", "qb-x" ].each do |id|
        get "/api/v1/employee/statements/#{id}", headers: headers_for
        expect([ response.status, response.body ]).to eq([ 404, "" ]), id
      end
      # No route matches a dotted id; it's the router's 404, which carries no data.
      get "/api/v1/employee/statements/#{mine.id}.pdf", headers: headers_for
      expect(response).to have_http_status(:not_found)
    end

    it "shows a former link only statements dated through its access end" do
      today = PayrollBusinessClock.today
      inside = stub_on(today - 20)
      last_day = stub_on(today + 5)
      # A run committed ahead of its pay date, after the access end.
      after = stub_on(today + 6)
      link.update!(status: "former", former_at: Time.current,
        former_access_until: (today + 5).in_time_zone(PayrollBusinessClock::TIME_ZONE).end_of_day)

      expect(listed_ids).to eq([ last_day.id.to_s, inside.id.to_s ])
      get "/api/v1/employee/statements/#{after.id}", headers: headers_for
      expect([ response.status, response.body ]).to eq([ 404, "" ])
      get "/api/v1/employee/statements/#{after.id}/pdf", headers: headers_for
      expect([ response.status, response.body ]).to eq([ 404, "" ])
      get "/api/v1/employee/statements/#{inside.id}/pdf", headers: headers_for
      expect(response).to have_http_status(:ok)
    end

    it "reports the link's latest_pay_date on GET /api/v1/employee/links when stubs are on, and nil when off" do
      stub_on(Date.new(2026, 11, 6))
      stub_on(Date.new(2026, 11, 20))

      get "/api/v1/employee/links", headers: bearer("user_jordan")
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("links").sole["latest_pay_date"]).to eq("2026-11-20")

      company.client_operating_profiles.update_all(options: { "employee_portal" => { "features" => { "stubs" => false } } })
      get "/api/v1/employee/links", headers: bearer("user_jordan")
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("links").sole["latest_pay_date"]).to be_nil
    end
  end

  # The examples post at hard-coded August 2026 instants, so the whole group,
  # setup included, runs at noon Guam on Aug 29, after the last of them.
  describe "corrected revisions", frozen_at: Time.utc(2026, 8, 29, 2) do
    let(:period) { period_on(Date.new(2026, 8, 20)) }
    let(:item) { item_for(period, payment_delivery_method: "paper_check", check_number: "4012") }

    def post!(at)
      travel_to(at) { EmployeeDocuments::PostPayStub.new(item.reload).call }
    end

    it "preserves the current correction label and distinguishes money, YTD and details in history" do
      original = post_stub!(item, status: "replaced")
      correction = post_stub!(item, revision: 2, status: "replaced", replaces: original)
      correction.update!(money_changed: true, correction_label: true)
      details = post_stub!(item, revision: 3, status: "replaced", replaces: correction)
      details.update!(money_changed: false, correction_label: true)
      current = post_stub!(item, revision: 4, replaces: details)
      current.update!(money_changed: false, correction_label: true, ytd_changed: true)

      get "/api/v1/employee/statements/#{current.id}", headers: headers_for

      expect(response.parsed_body).to include("corrected" => true, "ytd_changed" => true)
      expect(response.parsed_body.fetch("earlier_versions").map { |row| row.values_at("id", "corrected") })
        .to eq([ [ details.id.to_s, false ], [ correction.id.to_s, true ], [ original.id.to_s, false ] ])
    end

    it "labels a paper void until its corrected replacement posts" do
      post!(Time.utc(2026, 8, 20))
      original = EmployeeDocument.where(payroll_item: item).sole
      expect(listed_ids).to eq([ original.id.to_s ])

      item.update_columns(voided: true, updated_at: Time.utc(2026, 8, 21))
      post!(Time.utc(2026, 8, 21, 1))
      expect(original.reload).to be_withdrawn
      expect(listed_ids).to eq([ original.id.to_s ])
      get "/api/v1/employee/statements/#{original.id}", headers: headers_for
      expect(response.parsed_body).to include("notice" => "Check voided. A replacement is coming. This pay still counts toward your year.")
      get "/api/v1/employee/statements/#{original.id}/pdf", headers: headers_for
      expect(response).to have_http_status(:not_found)

      item.update_columns(voided: false, check_number: "4013", updated_at: Time.utc(2026, 8, 22))
      post!(Time.utc(2026, 8, 22, 1))
      replacement = EmployeeDocument.where(payroll_item: item).order(:revision).last
      expect(replacement).to have_attributes(corrected: true, replaces_document_id: original.id, status: "posted")

      rows = list.fetch("statements")
      expect(rows.map { |row| [ row["id"], row["corrected"] ] }).to eq([ [ replacement.id.to_s, true ] ])

      get "/api/v1/employee/statements/#{replacement.id}", headers: headers_for
      expect(response.parsed_body.fetch("earlier_versions")).to eq([
        { "id" => original.id.to_s, "status" => "replaced", "posted_at" => original.posted_at.iso8601, "payment_line" => "Check #4012", "corrected" => false, "ytd_changed" => false }
      ])
      # The original's id opens the current version, and its PDF is the original as issued.
      get "/api/v1/employee/statements/#{original.id}", headers: headers_for
      expect(response.parsed_body.fetch("id")).to eq(replacement.id.to_s)
      get "/api/v1/employee/statements/#{original.id}/pdf", headers: headers_for
      expect(response).to have_http_status(:ok)
      expect(Digest::SHA256.hexdigest(response.body)).to eq(original.sha256)
      expect(response.headers["Content-Disposition"]).to include("pay-stub-2026-08-20.pdf")
      get "/api/v1/employee/statements/#{replacement.id}/pdf", headers: headers_for
      expect(Digest::SHA256.hexdigest(response.body)).to eq(replacement.sha256)
      expect(response.headers["Content-Disposition"]).to include("pay-stub-2026-08-20-corrected.pdf")
    end

    it "never treats a delta check as the replacement for the check it corrects" do
      post!(Time.utc(2026, 8, 20))
      original = EmployeeDocument.where(payroll_item: item).sole
      delta_item = item_for(period_on(Date.new(2026, 8, 27)), net: 80, correction_for_payroll_item: item)
      travel_to(Time.utc(2026, 8, 27, 1)) { EmployeeDocuments::PostPayStub.new(delta_item.reload).call }
      delta = EmployeeDocument.where(payroll_item: delta_item).sole
      expect(delta).to have_attributes(status: "posted", replaces_document_id: original.id)
      expect(original.reload).to be_posted
      expect(listed_ids).to eq([ delta.id.to_s, original.id.to_s ])

      # Void and redo the original run: the redo replaces the original.
      period.update_columns(correction_status: "voided")
      post!(Time.utc(2026, 8, 28))
      redo_period = period_on(Date.new(2026, 8, 20), correction_status: "correction", source_pay_period_id: period.id)
      redo_item = item_for(redo_period, net: 950, financial_correction_origin_item: item)
      travel_to(Time.utc(2026, 8, 28, 1)) { EmployeeDocuments::PostPayStub.new(redo_item.reload).call }
      redo_document = EmployeeDocument.where(payroll_item: redo_item).sole
      expect(redo_document).to have_attributes(status: "posted", replaces_document_id: original.id)
      expect(original.reload).to be_replaced
      expect(listed_ids).to eq([ delta.id.to_s, redo_document.id.to_s ])

      # The delta's link to the original isn't an earlier version of the delta.
      get "/api/v1/employee/statements/#{delta.id}", headers: headers_for
      expect(response.parsed_body.fetch("earlier_versions")).to eq([])
      get "/api/v1/employee/statements/#{redo_document.id}", headers: headers_for
      expect(response.parsed_body.fetch("earlier_versions").map { |row| row["id"] }).to eq([ original.id.to_s ])
      get "/api/v1/employee/statements/#{original.id}", headers: headers_for
      expect(response.parsed_body.fetch("id")).to eq(redo_document.id.to_s)

      # Withdraw the redo: the original has no active replacement, so it's
      # gone again, and the delta doesn't stand in for it.
      redo_period.update_columns(correction_status: "voided")
      travel_to(Time.utc(2026, 8, 29)) { EmployeeDocuments::PostPayStub.new(redo_item.reload).call }
      expect(redo_document.reload).to be_withdrawn
      expect(listed_ids).to eq([ delta.id.to_s, redo_document.id.to_s ])
      [ "", "/pdf" ].each do |suffix|
        get "/api/v1/employee/statements/#{original.id}#{suffix}", headers: headers_for
        expect([ response.status, response.body ]).to eq([ 404, "" ]), suffix
      end
      get "/api/v1/employee/statements/#{delta.id}", headers: headers_for
      expect(response.parsed_body.fetch("earlier_versions")).to eq([])
    end

    it "resolves an original to its void+redo replacement even when a delta revision on it is newer" do
      original = post_stub!(item, status: "replaced")
      redo_period = period_on(Date.new(2026, 8, 20), correction_status: "correction", source_pay_period_id: period.id)
      redo_document = post_stub!(item_for(redo_period, financial_correction_origin_item: item), replaces: original)
      delta_item = item_for(period_on(Date.new(2026, 8, 27)), net: 80, correction_for_payroll_item: item)
      # A repaired legacy delta copy: revision 2, linked straight to the original.
      post_stub!(delta_item, status: "replaced")
      delta = post_stub!(delta_item, revision: 2, replaces: original)
      period.update_columns(correction_status: "voided")

      get "/api/v1/employee/statements/#{original.id}", headers: headers_for
      expect(response.parsed_body.fetch("id")).to eq(redo_document.id.to_s)
      get "/api/v1/employee/statements/#{delta.id}", headers: headers_for
      expect(response.parsed_body.fetch("earlier_versions")).to eq([])
    end

    it "hides a replaced original again when its replacement is withdrawn" do
      original = post_stub!(item, status: "replaced")
      replacement = post_stub!(item, revision: 2, replaces: original)
      replacement.update!(status: "withdrawn", withdrawal_reason: "void")

      expect(listed_ids).to eq([])
      get "/api/v1/employee/statements/#{original.id}/pdf", headers: headers_for
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "GET /api/v1/employee/statements/:id" do
    it "returns hours, units times rate, plain Guam tax labels, YTD and live payment status" do
      period = period_on(Date.new(2026, 10, 8))
      item = item_for(period, payment_delivery_method: "paper_check", check_number: "40125", withholding_tax: 50,
        social_security_tax: 62, medicare_tax: 14.5)
      document = post_stub!(item, payment_line: "Check #40125")

      get "/api/v1/employee/statements/#{document.id}", headers: headers_for
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body).to include("id" => document.id.to_s, "source" => "payroll", "earlier_versions" => [], "note" => nil)
      expect(body.fetch("payment")).to include("method" => "paper_check", "status" => "pending", "check_number_last4" => "0125")
      expect(body.fetch("earnings")).to all(include("label", "hours", "rate", "amount", "ytd"))
      expect(body.fetch("taxes").map { |row| row.values_at("kind", "display_label") }).to start_with(
        [ "guam_income_tax", "Guam income tax" ], [ "social_security", "Social Security" ], [ "medicare", "Medicare" ]
      )
      expect(body.fetch("taxes").first.fetch("label")).to eq("Guam income tax")
      expect(body.fetch("ytd")).to include("gross", "net")
      expect(body).not_to have_key("source_entries")

      travel_to(Time.current + 1.minute) do
        item.update_columns(check_printed_at: Time.current, updated_at: Time.current)
        item.mark_delivered!(expected_fingerprint: item.issue_fingerprint, expected_check_number: item.check_number, expected_net_pay: item.net_pay, user: create(:user, role: :admin, company: company), delivered_on: period.pay_date,
          delivery_method: CheckEvent::DELIVERY_EVIDENCE_TYPES.first, attestation: true)
      end
      get "/api/v1/employee/statements/#{document.id}", headers: headers_for
      expect(response.parsed_body.fetch("payment")).to include("status" => "issued")
      expect(document.reload.payment_line).to eq("Check #40125")
    end

    it "adds up the year-to-date tax lines the stub shows" do
      taxes = { withholding_tax: 50, additional_withholding: 10, social_security_tax: 62, medicare_tax: 14.5 }
      item_for(period_on(Date.new(2026, 10, 8)), **taxes)
      document = post_stub!(item_for(period_on(Date.new(2026, 10, 22)), **taxes))

      get "/api/v1/employee/statements/#{document.id}", headers: headers_for
      body = response.parsed_body
      expect(body.fetch("taxes").map { |row| row.fetch("ytd") }).to contain_exactly("100.00", "20.00", "124.00", "29.00")
      expect(body.dig("ytd", "taxes")).to eq("273.00")
    end

    it "gives no year-to-date tax total when any tax line has no year amount" do
      item = item_for(period_on(Date.new(2026, 10, 8)), withholding_tax: 50, social_security_tax: 62, medicare_tax: 20,
        additional_medicare_tax: 5.5)
      document = post_stub!(item)
      # An opening balance holds only combined Medicare, so this line's year amount isn't known.
      allow_any_instance_of(PayrollStatementYtdSources).to receive(:additional_medicare_ytd).and_return(nil)

      get "/api/v1/employee/statements/#{document.id}", headers: headers_for
      body = response.parsed_body
      expect(body.fetch("taxes").map { |row| row.fetch("ytd") }).to include(nil, "50.00")
      expect(body.fetch("ytd")).to include("gross" => "1000.00", "taxes" => nil)
    end

    it "names this person's later payday in the same year that the stub's year totals leave out" do
      # Next year's dates, so the former link's access dates below are still ahead.
      year = PayrollBusinessClock.today.year + 1
      day = ->(month, mday, plus = 0) { Date.new(year + plus, month, mday) }
      earlier = stub_on(day.call(12, 17))
      # Paid, with no stub posted yet: the W-2GU counts it, the Dec 17 stub can't.
      item_for(period_on(day.call(12, 31)))
      latest_of_year = stub_on(day.call(12, 24))
      next_year = stub_on(day.call(1, 7, 1))
      # Not counted: reversed pay, a run that isn't committed, and other people's pay.
      reversed = item_for(period_on(day.call(12, 29)))
      reversal = { payroll_reversed_at: Time.current, payroll_reversal_reason: "Paid in error",
        payroll_reversed_by_id: create(:user, role: :admin, company: company).id }
      reversed.update_columns(**reversal)
      item_for(create(:pay_period, company: company, start_date: day.call(12, 14), end_date: day.call(12, 20),
        pay_date: day.call(12, 30), status: "calculated"))
      coworker = create(:employee, company: company)
      coworker_stub = post_stub!(item_for(period_on(day.call(11, 5)), coworker))
      other_company = create(:company, organization: organization)
      enable_stubs!(other_company)
      elsewhere = create(:employee, company: other_company, first_name: "Jordan", last_name: "Reyes")
      elsewhere_link = EmployeeAccountLink.create!(user: worker, company: other_company, employee: elsewhere, status: "active")
      elsewhere_stub = post_stub!(item_for(period_on(day.call(11, 5), other_company), elsewhere))

      later = lambda do |document, headers: headers_for|
        get "/api/v1/employee/statements/#{document.id}", headers: headers
        expect(response).to have_http_status(:ok), response.body
        response.parsed_body.fetch("later_payday_on")
      end
      expect(later.call(earlier)).to eq(day.call(12, 31).iso8601)
      expect(later.call(latest_of_year)).to eq(day.call(12, 31).iso8601)
      expect(later.call(next_year)).to be_nil
      # Neither a coworker's later pay nor this person's pay at another company counts.
      coworker_login = create(:user, role: :portal_employee, company: company, clerk_id: "user_coworker")
      coworker_link = EmployeeAccountLink.create!(user: coworker_login, company: company, employee: coworker, status: "active")
      expect(later.call(coworker_stub, headers: headers_for(coworker_link, subject: "user_coworker"))).to be_nil
      expect(later.call(elsewhere_stub, headers: headers_for(elsewhere_link))).to be_nil
      # The list never carries it.
      expect(list.fetch("statements")).to all(satisfy { |row| !row.key?("later_payday_on") })

      # A former (view-only) link reads the same answer for a stub it can
      # still open, and never hears of a payday past its access window.
      link.update!(status: "former", former_at: Time.current, former_access_until: day.call(2, 1, 1).in_time_zone(PayrollBusinessClock::TIME_ZONE))
      expect(later.call(earlier)).to eq(day.call(12, 31).iso8601)
      link.update!(former_access_until: day.call(12, 28).in_time_zone(PayrollBusinessClock::TIME_ZONE).end_of_day)
      expect(later.call(earlier)).to eq(day.call(12, 24).iso8601)
    end

    it "counts later pay the way the year's totals do: a voided check and a second run that day, not reversed pay" do
      year = PayrollBusinessClock.today.year + 1
      stub = stub_on(Date.new(year, 12, 17))
      later = lambda do |document|
        get "/api/v1/employee/statements/#{document.id}", headers: headers_for
        response.parsed_body.fetch("later_payday_on")
      end
      expect(later.call(stub)).to be_nil

      bonus = item_for(period_on(Date.new(year, 12, 17)))
      expect(later.call(stub)).to eq("#{year}-12-17")
      expect(later.call(post_stub!(bonus))).to be_nil

      last = item_for(period_on(Date.new(year, 12, 31)))
      last.update_columns(voided: true)
      expect(later.call(stub)).to eq("#{year}-12-31")
      last.update_columns(payroll_reversed_at: Time.current, payroll_reversal_reason: "Paid in error",
        payroll_reversed_by_id: create(:user, role: :admin, company: company).id)
      expect(later.call(stub)).to eq("#{year}-12-17")
    end

    it "serves the frozen PDF with no-store, and refuses a file that changed in storage" do
      document = stub_on(Date.new(2026, 10, 8))
      get "/api/v1/employee/statements/#{document.id}/pdf", headers: headers_for
      expect(response).to have_http_status(:ok)
      expect(response.headers).to include("Cache-Control" => "no-store", "Content-Type" => "application/pdf",
        "X-Content-Type-Options" => "nosniff")
      expect(response.body).to eq(stored.fetch(document.storage_key))

      stored[document.storage_key] = "%PDF-1.4 tampered".b
      get "/api/v1/employee/statements/#{document.id}/pdf", headers: headers_for
      expect(response).to have_http_status(:service_unavailable)
    end

    it "is a bare 503 when storage can't be read" do
      document = stub_on(Date.new(2026, 10, 8))
      allow(storage).to receive(:download).and_raise(R2StorageService::DownloadError, "storage unavailable")
      allow(Rails.error).to receive(:report)

      get "/api/v1/employee/statements/#{document.id}/pdf", headers: headers_for
      expect([ response.status, response.body ]).to eq([ 503, "" ])
      expect(Rails.error).to have_received(:report).with(an_instance_of(R2StorageService::DownloadError), handled: true)
      expect(AuditLog.where(action: "employee_statement#pdf_downloaded")).to be_empty
    end

    it "loads a statement's detail rows without a query per row" do
      period = period_on(Date.new(2026, 10, 8))
      item = item_for(period)
      2.times do |n|
        deduction_type = company.deduction_types.create!(name: "Plan #{n}", category: "post_tax")
        item.payroll_item_deductions.create!(deduction_type: deduction_type, label: "Plan #{n}", amount: 10 + n, category: "post_tax")
      end
      document = post_stub!(item)
      get "/api/v1/employee/statements/#{document.id}", headers: headers_for
      expect(response).to have_http_status(:ok)

      queries = []
      callback = ->(*, payload) { queries << payload[:sql] if payload[:sql].include?("deduction_types") }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        get "/api/v1/employee/statements/#{document.id}", headers: headers_for
      end
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("deductions").size).to be >= 2
      expect(queries.size).to eq(1)
    end

    # The whole example, setup included, runs at noon Guam on Oct 9, 2026, after the posting run below.
    it "keeps the pinned historical department label for old unitemized paychecks after a department rename, matching the posted PDF",
      frozen_at: Time.utc(2026, 10, 9, 2) do
      department = create(:department, company: company, name: "Kitchen")
      employee.update!(department: department, legacy_stub_regular_wage_label: "Kitchen")
      prior = period_on(Date.new(2026, 9, 24))
      current = period_on(Date.new(2026, 10, 8))
      # Older paycheck with no stored PayrollItemEarning rows (unitemized).
      prior_item = create(:payroll_item, pay_period: prior, employee: employee, pay_rate: 20, hours_worked: 40,
        gross_pay: 800, net_pay: 640, payment_delivery_method: "direct_deposit")
      # Newer paycheck with a stored earning row under the original department name.
      current_item = create(:payroll_item, pay_period: current, employee: employee, pay_rate: 20, hours_worked: 40,
        gross_pay: 800, net_pay: 640, payment_delivery_method: "direct_deposit")
      PayrollItemEarning.create!(payroll_item: current_item, category: "regular", label: "Kitchen", hours: 40, rate: 20, amount: 800)

      company.client_operating_profiles.update_all(effective_on: Date.new(2026, 9, 1))
      travel_to(Time.utc(2026, 10, 9, 0)) { PostEmployeePayStubsJob.perform_now }
      posted_prior = EmployeeDocument.where(payroll_item: prior_item).sole
      posted_current = EmployeeDocument.where(payroll_item: current_item).sole
      prior_before = {
        fingerprint: posted_prior.payroll_facts_sha256,
        sha256: posted_prior.sha256,
        bytes: stored.fetch(posted_prior.storage_key).dup
      }
      current_before = {
        fingerprint: posted_current.payroll_facts_sha256,
        sha256: posted_current.sha256,
        bytes: stored.fetch(posted_current.storage_key).dup
      }

      department.update!(name: "Production")

      # Force a real fingerprint recheck on both posted paychecks after renaming the live department.
      EmployeeDocument.where(id: [ posted_prior.id, posted_current.id ]).update_all(payroll_facts_checked_at: nil)
      expect do
        TenantScope.as_system(reason: "Recheck posted pay stubs after department rename") do
          EmployeeDocuments::PostPayStub.new(prior_item.reload, now: Time.utc(2026, 10, 9, 1)).call
          EmployeeDocuments::PostPayStub.new(current_item.reload, now: Time.utc(2026, 10, 9, 1)).call
        end
      end.not_to change(EmployeeDocument, :count)

      [ [ posted_prior, prior_before ], [ posted_current, current_before ] ].each do |doc, before|
        doc.reload
        expect(doc).to be_posted
        expect(doc.revision).to eq(1)
        expect(doc.payroll_facts_checked_at).to be_present
        expect(doc.payroll_facts_sha256).to eq(before.fetch(:fingerprint))
        expect(doc.sha256).to eq(before.fetch(:sha256))
        expect(stored.fetch(doc.storage_key)).to eq(before.fetch(:bytes))
      end

      # Employee app detail on the newer paycheck matches the frozen PDF: Kitchen $800 / YTD $1,600, with no Production row.
      pdf_text = PDF::Reader.new(StringIO.new(stored.fetch(posted_current.storage_key))).pages.map(&:text).join("\n")
      expect(pdf_text).to include("Kitchen", "$800.00", "$1,600.00")
      expect(pdf_text).not_to include("Production")

      get "/api/v1/employee/statements/#{posted_current.id}", headers: headers_for
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("earnings")).to eq([
        { "label" => "Kitchen", "hours" => "40.00", "rate" => "20.00", "pay_basis" => nil, "amount" => "800.00", "ytd" => "1600.00", "kind" => "regular" }
      ])

      # Employee app detail on the older unitemized paycheck also matches the frozen PDF's pinned label.
      get "/api/v1/employee/statements/#{posted_prior.id}", headers: headers_for
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("earnings").map { |row| row.slice("label", "amount", "ytd") }).to eq([
        { "label" => "Regular", "amount" => "800.00", "ytd" => "800.00" }
      ])
    end
  end

  describe "earlier 2026 QuickBooks checks" do
    let!(:first_payroll) { stub_on(Date.new(2026, 9, 10)) }

    it "lists only locked, matched, regular checks before the first Payroll run, with original PDFs where posted" do
      shown = quickbooks_check!(pay_date: Date.new(2026, 8, 27), payment_method: "Direct Deposit", hours_total: 75.5)
      with_pdf = quickbooks_check!(pay_date: Date.new(2026, 8, 13), payment_method: "Check", check_number: "1088")
      quickbooks_check!(pay_date: Date.new(2026, 7, 30), reconciliation_status: "opening_summary")
      quickbooks_check!(pay_date: Date.new(2026, 7, 16), reconciliation_status: "unmatched")
      quickbooks_check!(pay_date: Date.new(2026, 7, 2), batch_status: "applied")
      quickbooks_check!(pay_date: Date.new(2026, 6, 18), period_type: "opening_summary")
      quickbooks_check!(pay_date: Date.new(2026, 9, 24))
      quickbooks_check!(create(:employee, company: company), pay_date: Date.new(2026, 8, 27))
      bytes = "%PDF-1.4 original quickbooks stub"
      stored["qb/original.pdf"] = bytes.b
      original = EmployeeDocument.create!(company_id: company.id, historical_paycheck: with_pdf, revision: 1,
        storage_key: "qb/original.pdf", sha256: Digest::SHA256.hexdigest(bytes), posted_at: Time.current)

      rows = list.fetch("statements")
      expect(rows.map { |row| row["id"] }).to eq([ first_payroll.id.to_s, "qb-#{shown.id}", "qb-#{with_pdf.id}" ])
      expect(rows.second).to include("source" => "quickbooks", "source_label" => "From QuickBooks records",
        "pdf_available" => false, "original_pdf" => false, "total_hours" => "75.50", "previous" => nil)
      expect(rows.second.fetch("payment")).to include("method" => "direct_deposit", "status" => nil)
      expect(rows.third).to include("pdf_available" => true, "original_pdf" => true)
      expect(rows.third.fetch("payment")).to include("method" => "paper_check", "check_number_last4" => "1088")

      get "/api/v1/employee/statements/qb-#{shown.id}/pdf", headers: headers_for
      expect([ response.status, response.body ]).to eq([ 404, "" ])
      get "/api/v1/employee/statements/qb-#{with_pdf.id}/pdf", headers: headers_for
      expect(response.body).to eq(bytes)
      expect(AuditLog.where(action: "employee_statement#pdf_downloaded").sole).to have_attributes(
        record_type: "EmployeeDocument", record_id: original.id
      )

      get "/api/v1/employee/statements/qb-#{with_pdf.id}", headers: headers_for
      expect(response.parsed_body).to include("source" => "quickbooks", "note" => nil, "earlier_versions" => [])
      expect(response.parsed_body.fetch("taxes").first).to include("kind" => "guam_income_tax", "display_label" => "Guam income tax")
      expect(AuditLog.where(action: "employee_statement#viewed").sole).to have_attributes(
        record_type: "HistoricalPaycheck", record_id: with_pdf.id
      )
    end

    it "shows adjusted totals with a note instead of the unadjusted breakdown" do
      check = quickbooks_check!(pay_date: Date.new(2026, 8, 27), gross_pay: 1_000, adjusted_gross: 1_000, net_pay: 900,
        earnings_breakdown: [ { "label" => "Hourly", "amount" => "1000.00" } ])
      HistoricalPaycheckAdjustment.insert_all!([ {
        company_id: company.id, historical_paycheck_id: check.id, kind: "correction", effective_pay_date: check.pay_date,
        filing_year: 2026, filing_quarter: 3, reason: "Recorded correction", idempotency_key: "spec-adjustment",
        created_by_id: create(:user, role: :admin, company: company).id, gross_pay: 50, net_pay: 40,
        created_at: Time.current, updated_at: Time.current
      } ])

      get "/api/v1/employee/statements/qb-#{check.id}", headers: headers_for
      body = response.parsed_body
      expect(body).to include("gross_pay" => "1050.00", "net_pay" => "940.00", "note" => "Includes recorded payroll adjustments.")
      expect(body.fetch("earnings")).to eq([ { "label" => "Gross pay", "hours" => "40.00", "rate" => nil, "pay_basis" => nil,
        "amount" => "1050.00", "ytd" => nil, "kind" => nil } ])
    end

    it "shows adjusted hours on a voided or partly adjusted check" do
      admin = create(:user, role: :admin, company: company)
      adjust = lambda do |check, kind, key, **amounts|
        HistoricalPaycheckAdjustment.insert_all!([ {
          company_id: company.id, historical_paycheck_id: check.id, kind: kind, effective_pay_date: check.pay_date,
          filing_year: 2026, filing_quarter: 3, reason: "Recorded #{kind}", idempotency_key: key,
          created_by_id: admin.id, created_at: Time.current, updated_at: Time.current, **amounts
        } ])
      end
      voided = quickbooks_check!(pay_date: Date.new(2026, 8, 27), gross_pay: 1_000, net_pay: 900, hours_total: 40)
      adjust.call(voided, "void", "spec-void", gross_pay: -1_000, net_pay: -900, hours_total: -40)
      partial = quickbooks_check!(pay_date: Date.new(2026, 8, 13), gross_pay: 1_000, net_pay: 900, hours_total: 40)
      adjust.call(partial, "correction", "spec-partial", gross_pay: 100, net_pay: 80, hours_total: 4.5)

      rows = list.fetch("statements").index_by { |row| row["id"] }
      expect(rows.fetch("qb-#{voided.id}")).to include("total_hours" => "0.00", "gross_pay" => "0.00")
      expect(rows.fetch("qb-#{partial.id}")).to include("total_hours" => "44.50", "gross_pay" => "1100.00")

      get "/api/v1/employee/statements/qb-#{voided.id}", headers: headers_for
      expect(response.parsed_body).to include("total_hours" => "0.00")
      expect(response.parsed_body.fetch("earnings").sole).to include("hours" => "0.00", "amount" => "0.00")
      get "/api/v1/employee/statements/qb-#{partial.id}", headers: headers_for
      expect(response.parsed_body).to include("total_hours" => "44.50")
      expect(response.parsed_body.fetch("earnings").sole).to include("hours" => "44.50", "amount" => "1100.00")
    end

    it "reads the QuickBooks cutover once per list" do
      quickbooks_check!(pay_date: Date.new(2026, 8, 27))
      cutovers = 0
      callback = ->(*, payload) { cutovers += 1 if payload[:sql].match?(/MIN\("pay_periods"\."pay_date"\)/) }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { list }
      expect(response).to have_http_status(:ok)
      expect(cutovers).to eq(1)
    end
  end
end
