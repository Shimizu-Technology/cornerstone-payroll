# frozen_string_literal: true

require "rails_helper"

# Books step 1, part C: QuickBooks file export endpoints, edition memory,
# live payroll re-check, duplicate guard, partial failure retry, imported
# withdrawal warning, and full access boundary tests. Synthetic data only.
RSpec.describe "Books QuickBooks exports", type: :request do
  include EmployeeLinkHelpers
  include BooksPayrollHelpers

  let(:company) { create(:company, demo: true, auto_create_fit_check: false) }
  let(:actor) { create(:user, company: company, role: "accountant", clerk_id: "user_books_exp_staff", name: "Sample Signer") }
  let(:second_staff) { create(:user, company: company, role: "accountant", clerk_id: "user_books_exp_second", name: "Second Signer") }
  let(:base) { "/api/v1/admin/books" }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "client-mgr@books-demo.example,client-view@books-demo.example,employee@books-demo.example,supervisor@books-demo.example,web-ed@books-demo.example"
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  def headers(user = actor, target = company, **extra)
    bearer(user.clerk_id, **extra).merge("X-Company-Id" => target.id.to_s)
  end

  def api_call(method, path, user: actor, target: company, auth: {}, **params)
    if method == :get
      get("#{base}/#{path}", params: params, headers: headers(user, target, **auth))
    else
      public_send(method, "#{base}/#{path}", params: params, headers: headers(user, target, **auth), as: :json)
    end
  end

  it "downloads QBO CSV and QBD IIF, remembers edition, prevents accidental repeats, retries refused entries, and warns on withdraw" do
    open_books_switch!
    match_simple_accounts!
    period1 = simple_books_run(0)
    period2 = simple_books_run(7)
    copy1 = sign_books_entry!(period1)
    copy2 = sign_books_entry!(period2)

    # Defaults to QuickBooks Online and lists both signed entries as not_exported.
    api_call(:get, "exports")
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("edition" => "quickbooks_online", "can_export" => true, "batches" => [])
    expect(response.parsed_body["signed_entries"].map { |row| [ row["id"], row["export_status"], row["journal_number"] ] })
      .to contain_exactly([ copy1.id, "not_exported", nil ], [ copy2.id, "not_exported", nil ])

    # Remember QuickBooks Desktop for this client.
    api_call(:patch, "exports/settings", edition: "quickbooks_desktop")
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to eq("edition" => "quickbooks_desktop")
    api_call(:get, "exports")
    expect(response.parsed_body["edition"]).to eq("quickbooks_desktop")

    # Download both entries as QuickBooks Online CSV (remembers Online again).
    api_call(:post, "exports", edition: "quickbooks_online", signed_entry_ids: [ copy1.id, copy2.id ])
    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("text/csv")
    expect(response.headers["Content-Disposition"]).to include(".csv")
    batch1_id = response.headers["X-Books-Export-Batch-Id"].to_i
    fingerprint1 = response.headers["X-Books-Export-Fingerprint"]
    expect(fingerprint1).to eq(Digest::SHA256.hexdigest(response.body))

    parsed_csv = QuickbooksFileParsers.parse_qbo_csv(response.body)
    expect(parsed_csv.map(&:journal_number)).to eq(%w[PR-0001 PR-0002])
    expect(parsed_csv.map(&:debit_cents)).to eq([ 10_000, 10_000 ])

    # Accidental second download is refused with 409 already_exported.
    api_call(:post, "exports", edition: "quickbooks_online", signed_entry_ids: [ copy1.id ])
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "already_exported")
    expect(response.parsed_body["error"]).to include("PR-0001", "Sample Signer")

    # Partial failure: mark PR-0001 imported and PR-0002 refused.
    api_call(:post, "exports/#{batch1_id}/import_status", entries: [
      { signed_entry_id: copy1.id, status: "imported" },
      { signed_entry_id: copy2.id, status: "refused", note: "Account name typo" }
    ])
    expect(response).to have_http_status(:ok)
    batch1 = response.parsed_body["batch"]
    expect(batch1["entries"].map { |row| [ row["journal_number"], row["import_status"], row["can_retry"], row["import_note"] ] }).to eq([
      [ "PR-0001", "imported", false, nil ],
      [ "PR-0002", "refused", true, "Account name typo" ]
    ])

    # Retrying ONLY the refused entry produces a new file with the SAME journal number PR-0002.
    api_call(:post, "exports", edition: "quickbooks_desktop", signed_entry_ids: [ copy2.id ], retry_batch_id: batch1_id)
    expect(response).to have_http_status(:ok)
    expect(response.headers["Content-Disposition"]).to include(".iif")
    parsed_iif = QuickbooksFileParsers.parse_qbd_iif(response.body)
    expect(parsed_iif.map(&:journal_number)).to eq([ "PR-0002" ])
    expect(parsed_iif.sole.debit_cents).to eq(10_000)

    # Deliberately re-exporting an already-imported entry keeps PR-0001 so QuickBooks Online spots a repeat.
    api_call(:post, "exports", edition: "quickbooks_online", signed_entry_ids: [ copy1.id ], confirmed_repeat_entry_ids: [ copy1.id ])
    expect(response).to have_http_status(:ok)
    expect(QuickbooksFileParsers.parse_qbo_csv(response.body).sole.journal_number).to eq("PR-0001")

    # Payday detail exposes journal_number and export_status on signed entries.
    api_call(:get, "entries/#{period1.id}")
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["entries"].sole["signed"]).to include("journal_number" => "PR-0001", "export_status" => "imported")
    expect(response.parsed_body["summaries"].sole).to include("journal_number" => "PR-0001", "export_status" => "imported")

    # Withdrawing an already-imported entry warns and requires acknowledge_imported: true.
    api_call(:post, "signed_entries/#{copy1.id}/withdraw", reason: "Correcting account")
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "imported_in_quickbooks", "journal_number" => "PR-0001")
    expect(response.parsed_body["error"]).to include("QuickBooks still has journal PR-0001")

    api_call(:post, "signed_entries/#{copy1.id}/withdraw", reason: "Correcting account", acknowledge_imported: true)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("signed", "event", "type")).to eq("withdrawn")

    # Audit logs recorded every step with no employee names.
    actions = AuditLog.where(company: company).where("action LIKE 'books_export%'").group(:action).count
    expect(actions).to eq("books_export_setting#update" => 4, "books_export_batch#create" => 3, "books_export_batch#import_status" => 1)
  end

  it "re-reads payroll before exporting and refuses changed payroll with the page's own words" do
    open_books_switch!
    match_simple_accounts!
    period = simple_books_run
    copy = sign_books_entry!(period)

    # Payroll changes after signing.
    period.payroll_items.sole.payroll_item_earnings.sole.update_columns(category: "overtime")

    expect do
      api_call(:post, "exports", edition: "quickbooks_online", signed_entry_ids: [ copy.id ])
    end.not_to change(BooksExportBatch, :count)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "payroll_changed")
    expect(response.parsed_body["error"]).to include("Payroll changed after this was signed. Withdraw it and sign the new one.")
  end

  it "refuses another company, another firm, client logins, employees, view-only/non-payroll staff, and switched-off clients" do
    open_books_switch!
    match_simple_accounts!
    period = simple_books_run
    copy = sign_books_entry!(period)
    download = Books::Exports.export!(user: actor, company: company, edition: "quickbooks_online", signed_entry_ids: [ copy.id ])
    batch = download.batch

    endpoints = [
      [ :get, "exports", {} ],
      [ :patch, "exports/settings", { edition: "quickbooks_desktop" } ],
      [ :post, "exports", { edition: "quickbooks_online", signed_entry_ids: [ copy.id ], confirmed_repeat_entry_ids: [ copy.id ] } ],
      [ :post, "exports/#{batch.id}/import_status", { entries: [ { signed_entry_id: copy.id, status: "imported" } ] } ]
    ]

    sibling = create(:company, organization: company.organization)
    strangers = {
      other_company: create(:user, company: sibling, role: "accountant", clerk_id: "user_books_exp_sibling"),
      other_firm: create(:user, role: "admin", clerk_id: "user_books_exp_other_firm"),
      other_firm_super: create(:user, role: "super_admin", clerk_id: "user_books_exp_other_super"),
      client_manager: books_login("client", client_access_level: "manager", email: "client-mgr@books-demo.example", clerk_id: "user_books_exp_cm"),
      client_viewer: books_login("client", client_access_level: "viewer", email: "client-view@books-demo.example", clerk_id: "user_books_exp_cv"),
      employee: books_login("employee", email: "employee@books-demo.example", clerk_id: "user_books_exp_emp"),
      tax_only_staff: create(:user, organization: company.organization, company: nil, role: "tax_only", clerk_id: "user_books_exp_tax"),
      time_supervisor: books_login("time_supervisor", email: "supervisor@books-demo.example", clerk_id: "user_books_exp_sup"),
      website_editor: books_login("website_editor", email: "web-ed@books-demo.example", clerk_id: "user_books_exp_web")
    }

    endpoints.product(strangers.to_a).each do |(method, path, params), (who, user)|
      api_call(method, path, user: user, **params)
      expect(response.status).to eq(403), "#{who} got #{response.status} from #{method} #{path}"
      expect(response.body).not_to include("PR-0001")
    end

    # Signed-out user gets 401.
    get "#{base}/exports"
    expect(response).to have_http_status(:unauthorized)

    # Support sessions: Sign in as can read & update edition setting, but cannot download or mark import status.
    api_call(:get, "exports", auth: { act: { "sub" => "user_books_support" } })
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["can_export"]).to be(false)

    api_call(:patch, "exports/settings", auth: { act: { "sub" => "user_books_support" } }, edition: "quickbooks_desktop")
    expect(response).to have_http_status(:ok)

    api_call(:post, "exports", auth: { act: { "sub" => "user_books_support" } },
      edition: "quickbooks_online", signed_entry_ids: [ copy.id ], confirmed_repeat_entry_ids: [ copy.id ])
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("impersonated")

    api_call(:post, "exports/#{batch.id}/import_status", auth: { act: { "sub" => "user_books_support" } },
      entries: [ { signed_entry_id: copy.id, status: "imported" } ])
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("impersonated")

    # View as gets 404 view_as_unavailable.
    reviewer = create(:user, company: company, role: "super_admin", clerk_id: "user_books_exp_reviewer", view_as_allowed: true)
    client = strangers[:client_manager]
    support_headers = bearer(reviewer.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
    post "/api/v1/auth/view_as", headers: support_headers, as: :json, params: { target_type: "client", target_id: client.id, reason: "Practice review." }
    expect(response).to have_http_status(:created)
    support_headers[ViewAsGrant::HEADER] = response.parsed_body.fetch("token")
    get "#{base}/exports", headers: support_headers
    expect([ response.status, response.parsed_body["code"] ]).to eq([ 404, "view_as_unavailable" ])

    # Switched-off client gets 403 module_off on every export endpoint.
    admin = create(:user, company: company, role: "admin")
    ModuleSwitch.turn_off!(company, ModuleSwitch::ACCOUNTING_ENTRIES_KEY, actor: admin, expected_id: CompanyModuleSwitch.sole.id, reason: "Practice")
    endpoints.each do |method, path, params|
      api_call(method, path, **params)
      expect([ response.status, response.parsed_body["code"] ]).to eq([ 403, "module_off" ]), "#{method} #{path}"
    end
  end

  it "never reaches another client's signed entries or batches through an accessible client" do
    open_books_switch!
    match_simple_accounts!
    copy = sign_books_entry!(simple_books_run)
    batch = Books::Exports.export!(user: actor, company: company, edition: "quickbooks_online", signed_entry_ids: [ copy.id ]).batch

    own = create(:company, organization: company.organization, demo: true)
    own_staff = create(:user, company: own, role: "accountant", clerk_id: "user_books_exp_own")
    open_books_switch!(own, by: own_staff)

    api_call(:post, "exports", user: own_staff, target: own, edition: "quickbooks_online", signed_entry_ids: [ copy.id ])
    expect(response).to have_http_status(:not_found)

    api_call(:post, "exports/#{batch.id}/import_status", user: own_staff, target: own,
      entries: [ { signed_entry_id: copy.id, status: "imported" } ])
    expect(response).to have_http_status(:not_found)
  end

  describe "review fixes: never twice, never missing" do
    before do
      open_books_switch!
      match_simple_accounts!
    end

    it "warns when withdrawing an unmarked downloaded entry and refuses exporting a re-signed revision without entry confirmation" do
      period = simple_books_run(0)
      copy1 = sign_books_entry!(period)

      # Download without marking imported.
      api_call(:post, "exports", edition: "quickbooks_online", signed_entry_ids: [ copy1.id ])
      expect(response).to have_http_status(:ok)

      # Withdrawing warns with unmarked-download wording (distinct from marked-imported).
      api_call(:post, "signed_entries/#{copy1.id}/withdraw", reason: "Revising account")
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "exported_in_quickbooks", "journal_number" => "PR-0001")
      expect(response.parsed_body["error"]).to match(/downloaded.*nobody|whether it was imported/i)

      api_call(:post, "signed_entries/#{copy1.id}/withdraw", reason: "Revising account", acknowledge_exported: true)
      expect(response).to have_http_status(:ok)

      # Sign the same payday again -> revision 2.
      copy2 = sign_books_entry!(period)
      expect(copy2.id).not_to eq(copy1.id)

      # Index exposes prior exported revision so the page does not treat copy2 as brand new.
      api_call(:get, "exports")
      expect(response).to have_http_status(:ok)
      row = response.parsed_body["signed_entries"].find { |item| item["id"] == copy2.id }
      expect(row["prior_revision_exports"]).to contain_exactly(
        include("journal_number" => "PR-0001", "import_status" => "downloaded")
      )

      # Server refuses exporting copy2 without confirming copy2 specifically, naming PR-0001.
      api_call(:post, "exports", edition: "quickbooks_online", signed_entry_ids: [ copy2.id ])
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("already_exported")
      expect(response.parsed_body["error"]).to include("PR-0001")
      expect(response.parsed_body["error"]).to match(/delete or reverse/i)

      # Confirming copy2 specifically allows export and records replaces_exported_revision.
      api_call(:post, "exports", edition: "quickbooks_online", signed_entry_ids: [ copy2.id ], confirmed_repeat_entry_ids: [ copy2.id ])
      expect(response).to have_http_status(:ok)
      expect(BooksExportBatchEntry.where(signed_entry_id: copy2.id).sole).to have_attributes(
        re_export: true,
        re_export_reason: "replaces_exported_revision"
      )
    end

    it "warns with imported wording on withdraw and refuses exporting a re-signed revision of an imported entry without confirmation" do
      period = simple_books_run(0)
      copy1 = sign_books_entry!(period)

      api_call(:post, "exports", edition: "quickbooks_online", signed_entry_ids: [ copy1.id ])
      batch_id = response.headers["X-Books-Export-Batch-Id"].to_i
      api_call(:post, "exports/#{batch_id}/import_status", entries: [ { signed_entry_id: copy1.id, status: "imported" } ])
      expect(response).to have_http_status(:ok)

      # Withdraw warns with imported wording (distinct from unmarked).
      api_call(:post, "signed_entries/#{copy1.id}/withdraw", reason: "Fixing entry")
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "imported_in_quickbooks", "journal_number" => "PR-0001")
      expect(response.parsed_body["error"]).to include("QuickBooks still has journal PR-0001")

      api_call(:post, "signed_entries/#{copy1.id}/withdraw", reason: "Fixing entry", acknowledge_imported: true)
      expect(response).to have_http_status(:ok)

      copy2 = sign_books_entry!(period)
      api_call(:get, "exports")
      row = response.parsed_body["signed_entries"].find { |item| item["id"] == copy2.id }
      expect(row["prior_revision_exports"]).to contain_exactly(
        include("journal_number" => "PR-0001", "import_status" => "imported")
      )

      api_call(:post, "exports", edition: "quickbooks_online", signed_entry_ids: [ copy2.id ])
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to include("PR-0001")
      expect(response.parsed_body["error"]).to match(/delete or reverse/i)

      api_call(:post, "exports", edition: "quickbooks_online", signed_entry_ids: [ copy2.id ], confirmed_repeat_entry_ids: [ copy2.id ])
      expect(response).to have_http_status(:ok)
    end

    it "marks only waiting entries on 'I imported this' in a mixed batch and requires per-entry confirmation to change a refusal" do
      copy1 = sign_books_entry!(simple_books_run(0))
      copy2 = sign_books_entry!(simple_books_run(7))

      api_call(:post, "exports", edition: "quickbooks_online", signed_entry_ids: [ copy1.id, copy2.id ])
      batch_id = response.headers["X-Books-Export-Batch-Id"].to_i

      # Mark only copy2 refused, leaving copy1 waiting (downloaded).
      api_call(:post, "exports/#{batch_id}/import_status", entries: [
        { signed_entry_id: copy2.id, status: "refused", note: "Account missing" }
      ])
      expect(response).to have_http_status(:ok)

      # Bulk 'I imported this' touches ONLY waiting entries (copy1); copy2 stays refused.
      api_call(:post, "exports/#{batch_id}/import_status", mark_waiting_imported: true)
      expect(response).to have_http_status(:ok)
      statuses = response.parsed_body.dig("batch", "entries").to_h { |e| [ e["signed_entry_id"], e["import_status"] ] }
      expect(statuses).to eq(copy1.id => "imported", copy2.id => "refused")

      # Calling mark_waiting_imported again when none are waiting is refused.
      api_call(:post, "exports/#{batch_id}/import_status", mark_waiting_imported: true)
      expect(response).to have_http_status(:unprocessable_content)

      # Trying to overwrite a refused entry without change_refused: true is refused.
      api_call(:post, "exports/#{batch_id}/import_status", entries: [
        { signed_entry_id: copy2.id, status: "imported" }
      ])
      expect(response).to have_http_status(:unprocessable_content)

      # Changing a refused entry via the per-entry dialog (change_refused: true) works, including back to Not imported yet.
      api_call(:post, "exports/#{batch_id}/import_status", change_refused: true, entries: [
        { signed_entry_id: copy2.id, status: "downloaded" }
      ])
      expect(response).to have_http_status(:ok)
      entry2 = response.parsed_body.dig("batch", "entries").find { |e| e["signed_entry_id"] == copy2.id }
      expect(entry2).to include("import_status" => "downloaded", "import_note" => nil, "import_status_updated_at" => nil)
    end

    it "confirms repeats by entry id and refuses any unconfirmed repeat, naming it" do
      copy1 = sign_books_entry!(simple_books_run(0))
      copy2 = sign_books_entry!(simple_books_run(7))

      api_call(:post, "exports", edition: "quickbooks_online", signed_entry_ids: [ copy1.id, copy2.id ])
      expect(response).to have_http_status(:ok)

      # Confirming only copy1 refuses copy2 and names PR-0002.
      api_call(:post, "exports", edition: "quickbooks_online",
        signed_entry_ids: [ copy1.id, copy2.id ], confirmed_repeat_entry_ids: [ copy1.id ])
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("already_exported")
      expect(response.parsed_body["error"]).to include("PR-0002")
      expect(response.parsed_body["error"]).not_to include("PR-0001")

      # Blanket include_already_exported without confirmed_repeat_entry_ids is refused.
      api_call(:post, "exports", edition: "quickbooks_online",
        signed_entry_ids: [ copy1.id ], include_already_exported: true)
      expect(response).to have_http_status(:conflict)
    end

    it "refuses retrying an entry that is marked imported in any earlier file" do
      copy = sign_books_entry!(simple_books_run(0))

      api_call(:post, "exports", edition: "quickbooks_online", signed_entry_ids: [ copy.id ])
      batch1_id = response.headers["X-Books-Export-Batch-Id"].to_i
      api_call(:post, "exports/#{batch1_id}/import_status", entries: [ { signed_entry_id: copy.id, status: "imported" } ])

      api_call(:post, "exports", edition: "quickbooks_online", signed_entry_ids: [ copy.id ], confirmed_repeat_entry_ids: [ copy.id ])
      batch2_id = response.headers["X-Books-Export-Batch-Id"].to_i
      api_call(:post, "exports/#{batch2_id}/import_status", entries: [ { signed_entry_id: copy.id, status: "refused", note: "Duplicate" } ])

      api_call(:get, "exports")
      batch2 = response.parsed_body["batches"].find { |b| b["id"] == batch2_id }
      expect(batch2["entries"].sole["can_retry"]).to be(false)

      api_call(:post, "exports", edition: "quickbooks_online", signed_entry_ids: [ copy.id ], retry_batch_id: batch2_id)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to include("PR-0001", "imported")
    end

    it "marks payroll_changed per payday on GET /exports and names the payday when refusing export" do
      period = simple_books_run(0) # pay_date 2026-01-08
      copy = sign_books_entry!(period)
      period.payroll_items.sole.payroll_item_earnings.sole.update_columns(category: "overtime")

      api_call(:get, "exports")
      expect(response).to have_http_status(:ok)
      row = response.parsed_body["signed_entries"].sole
      expect(row["payroll_changed"]).to be(true)

      api_call(:post, "exports", edition: "quickbooks_online", signed_entry_ids: [ copy.id ])
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("payroll_changed")
      expect(response.parsed_body["error"]).to include("Jan 8, 2026 payday")
    end

    it "paginates older downloads with before_batch_id and exposes missing_name_warnings and desktop_blockers" do
      stub_const("Books::Exports::RECENT_BATCHES_LIMIT", 2)
      c1 = sign_books_entry!(simple_books_run(0))
      c2 = sign_books_entry!(simple_books_run(7))
      c3 = sign_books_entry!(simple_books_run(14))

      [ c1, c2, c3 ].each do |copy|
        api_call(:post, "exports", edition: "quickbooks_online", signed_entry_ids: [ copy.id ])
        expect(response).to have_http_status(:ok)
      end

      api_call(:get, "exports")
      expect(response.parsed_body["batches"].size).to eq(2)
      expect(response.parsed_body["has_more_batches"]).to be(true)
      oldest_seen_id = response.parsed_body["batches"].last["id"]

      api_call(:get, "exports", before_batch_id: oldest_seen_id)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["batches"].size).to eq(1)
      expect(response.parsed_body["has_more_batches"]).to be(false)
    end

    it "reports desktop_blockers on GET /exports before download when an entry has multiple A/R or A/P accounts" do
      ap1 = books_account("Accounts Payable", "liability")
      ar1 = books_account("Accounts Receivable", "asset")
      choose_books_account("category:guam_income_tax_withheld", ap1)
      choose_books_account("category:net_pay", ar1)

      period = simple_books_run(21)
      copy = sign_books_entry!(period)

      api_call(:get, "exports")
      expect(response).to have_http_status(:ok)
      row = response.parsed_body["signed_entries"].find { |item| item["id"] == copy.id }
      expect(row["desktop_blockers"]).not_to be_empty
      expect(row["desktop_blockers"].first).to include("Accounts Payable", "Accounts Receivable")

      api_call(:post, "exports", edition: "quickbooks_desktop", signed_entry_ids: [ copy.id ])
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("Accounts Payable", "Accounts Receivable")
    end

    it "reports missing_name_warnings on GET /exports when a payable liability account has a blank Name" do
      payable = books_account("Payroll Taxes Payable", "liability")
      choose_books_account("category:guam_income_tax_withheld", payable)

      period = simple_books_run(28)
      copy = sign_books_entry!(period)

      api_call(:get, "exports")
      expect(response).to have_http_status(:ok)
      row = response.parsed_body["signed_entries"].find { |item| item["id"] == copy.id }
      expect(row["missing_name_warnings"]).to include(a_string_including("Payroll Taxes Payable"))
    end
  end
end
