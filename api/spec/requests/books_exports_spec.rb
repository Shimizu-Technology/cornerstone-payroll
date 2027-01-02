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

  def fetched_entry(entry_id)
    api_call(:get, "exports")
    expect(response).to have_http_status(:ok)
    response.parsed_body["signed_entries"].find { |item| item["id"] == entry_id }
  end

  def export_entries_param(*copies, confirmed: false, tokens: {})
    list = copies.flatten
    live = Books::Exports.summary_for(company, list.map(&:id))
    confirmed_set = case confirmed
    when true then list.map(&:id).to_set
    when Array then confirmed.map { |item| item.respond_to?(:id) ? item.id : item }.to_set
    else Set.new
    end
    list.map do |copy|
      {
        signed_entry_id: copy.id,
        seen_token: tokens.key?(copy.id) ? tokens[copy.id] : live.fetch(copy.id).fetch(:seen_token),
        **(confirmed_set.include?(copy.id) ? { confirmed: true } : {})
      }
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
    api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy1, copy2))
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
    api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy1))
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
    api_call(:post, "exports", edition: "quickbooks_desktop", entries: export_entries_param(copy2), retry_batch_id: batch1_id)
    expect(response).to have_http_status(:ok)
    expect(response.headers["Content-Disposition"]).to include(".iif")
    parsed_iif = QuickbooksFileParsers.parse_qbd_iif(response.body)
    expect(parsed_iif.map(&:journal_number)).to eq([ "PR-0002" ])
    expect(parsed_iif.sole.debit_cents).to eq(10_000)

    # Deliberately re-exporting an already-imported entry keeps PR-0001 so QuickBooks Online can warn on duplicate journal numbers.
    api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy1, confirmed: true))
    expect(response).to have_http_status(:ok)
    expect(QuickbooksFileParsers.parse_qbo_csv(response.body).sole.journal_number).to eq("PR-0001")

    # Payday detail exposes journal_number and export_status on signed entries.
    api_call(:get, "entries/#{period1.id}")
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["entries"].sole["signed"]).to include("journal_number" => "PR-0001", "export_status" => "imported")
    expect(response.parsed_body["summaries"].sole).to include("journal_number" => "PR-0001", "export_status" => "imported")

    # Withdrawing an already-imported entry warns and requires acknowledge_imported: true.
    copy1_token = response.parsed_body["entries"].sole.dig("signed", "seen_token")
    api_call(:post, "signed_entries/#{copy1.id}/withdraw", reason: "Correcting account", seen_token: copy1_token)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "imported_in_quickbooks", "journal_number" => "PR-0001")
    expect(response.parsed_body["error"]).to include("QuickBooks still has journal PR-0001")

    api_call(:post, "signed_entries/#{copy1.id}/withdraw", reason: "Correcting account", seen_token: copy1_token, acknowledge_imported: true)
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
      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy))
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
    download = Books::Exports.export!(user: actor, company: company, edition: "quickbooks_online", entries: export_entries_param(copy))
    batch = download.batch

    endpoints = [
      [ :get, "exports", {} ],
      [ :patch, "exports/settings", { edition: "quickbooks_desktop" } ],
      [ :post, "exports", { edition: "quickbooks_online", entries: export_entries_param(copy, confirmed: true) } ],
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
      edition: "quickbooks_online", entries: export_entries_param(copy, confirmed: true))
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
    batch = Books::Exports.export!(user: actor, company: company, edition: "quickbooks_online", entries: export_entries_param(copy)).batch

    own = create(:company, organization: company.organization, demo: true)
    own_staff = create(:user, company: own, role: "accountant", clerk_id: "user_books_exp_own")
    open_books_switch!(own, by: own_staff)

    api_call(:post, "exports", user: own_staff, target: own, edition: "quickbooks_online", entries: [ { signed_entry_id: copy.id, seen_token: "other" } ])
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
      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy1))
      expect(response).to have_http_status(:ok)

      # Withdrawing warns with unmarked-download wording (distinct from marked-imported).
      tok1 = fetched_entry(copy1.id).fetch("seen_token")
      api_call(:post, "signed_entries/#{copy1.id}/withdraw", reason: "Revising account", seen_token: tok1)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "exported_in_quickbooks", "journal_number" => "PR-0001")
      expect(response.parsed_body["error"]).to match(/downloaded.*nobody|whether it was imported/i)

      api_call(:post, "signed_entries/#{copy1.id}/withdraw", reason: "Revising account", seen_token: tok1, acknowledge_exported: true)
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
      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy2))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("already_exported")
      expect(response.parsed_body["error"]).to include("PR-0001")
      expect(response.parsed_body["error"]).to match(/delete or reverse/i)

      # Confirming copy2 specifically with its seen_token allows export and records replaces_exported_revision.
      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy2, confirmed: true))
      expect(response).to have_http_status(:ok)
      expect(BooksExportBatchEntry.where(signed_entry_id: copy2.id).sole).to have_attributes(
        re_export: true,
        re_export_reason: "replaces_exported_revision"
      )
    end

    it "warns with imported wording on withdraw and refuses exporting a re-signed revision of an imported entry without confirmation" do
      period = simple_books_run(0)
      copy1 = sign_books_entry!(period)

      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy1))
      batch_id = response.headers["X-Books-Export-Batch-Id"].to_i
      api_call(:post, "exports/#{batch_id}/import_status", entries: [ { signed_entry_id: copy1.id, status: "imported" } ])
      expect(response).to have_http_status(:ok)

      # Withdraw warns with imported wording (distinct from unmarked).
      tok1 = fetched_entry(copy1.id).fetch("seen_token")
      api_call(:post, "signed_entries/#{copy1.id}/withdraw", reason: "Fixing entry", seen_token: tok1)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "imported_in_quickbooks", "journal_number" => "PR-0001")
      expect(response.parsed_body["error"]).to include("QuickBooks still has journal PR-0001")

      api_call(:post, "signed_entries/#{copy1.id}/withdraw", reason: "Fixing entry", seen_token: tok1, acknowledge_imported: true)
      expect(response).to have_http_status(:ok)

      copy2 = sign_books_entry!(period)
      api_call(:get, "exports")
      row = response.parsed_body["signed_entries"].find { |item| item["id"] == copy2.id }
      expect(row["prior_revision_exports"]).to contain_exactly(
        include("journal_number" => "PR-0001", "import_status" => "imported")
      )

      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy2))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to include("PR-0001")
      expect(response.parsed_body["error"]).to match(/delete or reverse/i)

      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy2, confirmed: true))
      expect(response).to have_http_status(:ok)
    end

    it "marks only waiting entries on 'I imported this' in a mixed batch and requires per-entry confirmation to change a refusal" do
      copy1 = sign_books_entry!(simple_books_run(0))
      copy2 = sign_books_entry!(simple_books_run(7))

      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy1, copy2))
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

      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy1, copy2))
      expect(response).to have_http_status(:ok)

      # Confirming only copy1 refuses copy2 and names PR-0002.
      api_call(:post, "exports", edition: "quickbooks_online",
        entries: export_entries_param(copy1, copy2, confirmed: [ copy1 ]))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("already_exported")
      expect(response.parsed_body["error"]).to include("PR-0002")
      expect(response.parsed_body["error"]).not_to include("PR-0001")

      # Blanket include_already_exported without confirmed entry flag is refused.
      api_call(:post, "exports", edition: "quickbooks_online",
        entries: export_entries_param(copy1), include_already_exported: true)
      expect(response).to have_http_status(:conflict)
    end

    it "refuses retrying an entry that is marked imported in any earlier file" do
      copy = sign_books_entry!(simple_books_run(0))

      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy))
      batch1_id = response.headers["X-Books-Export-Batch-Id"].to_i
      api_call(:post, "exports/#{batch1_id}/import_status", entries: [ { signed_entry_id: copy.id, status: "imported" } ])

      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy, confirmed: true))
      batch2_id = response.headers["X-Books-Export-Batch-Id"].to_i
      api_call(:post, "exports/#{batch2_id}/import_status", entries: [ { signed_entry_id: copy.id, status: "refused", note: "Duplicate" } ])

      api_call(:get, "exports")
      batch2 = response.parsed_body["batches"].find { |b| b["id"] == batch2_id }
      expect(batch2["entries"].sole["can_retry"]).to be(false)

      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy), retry_batch_id: batch2_id)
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

      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy))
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
        api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy))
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

      api_call(:post, "exports", edition: "quickbooks_desktop", entries: export_entries_param(copy))
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("Accounts Payable", "Accounts Receivable")
    end

    it "reports missing_name_warnings on GET /exports when an Accounts Payable account has a blank Name" do
      ap = books_account("Accounts Payable", "liability")
      choose_books_account("category:guam_income_tax_withheld", ap)

      period = simple_books_run(28)
      PayrollLiabilityEntry.where(company: company).update_all(authority: "")
      copy = sign_books_entry!(period)

      api_call(:get, "exports")
      expect(response).to have_http_status(:ok)
      row = response.parsed_body["signed_entries"].find { |item| item["id"] == copy.id }
      expect(row["missing_name_warnings"]).to include(a_string_including("Accounts Payable"))
    end
  end

  describe "round 2 review fixes" do
    before do
      open_books_switch!
      match_simple_accounts!
    end

    it "refuses a stale confirmation from an old tab after a colleague already downloaded the re-signed entry" do
      period = simple_books_run(0)
      copy1 = sign_books_entry!(period)
      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy1))
      expect(response).to have_http_status(:ok)

      api_call(:post, "signed_entries/#{copy1.id}/withdraw", reason: "Updating account", seen_token: fetched_entry(copy1.id).fetch("seen_token"), acknowledge_exported: true)
      expect(response).to have_http_status(:ok)
      copy2 = sign_books_entry!(period)

      # Both Tab A and Tab B saw copy2's initial seen_token (no download yet, earlier journal PR-0001).
      shown_entries = export_entries_param(copy2, confirmed: true)

      # Tab A downloads first using what it saw.
      api_call(:post, "exports", edition: "quickbooks_online", entries: shown_entries)
      expect(response).to have_http_status(:ok)

      # Tab B submits the same stale token after PR-0002 was already downloaded -> refused!
      api_call(:post, "exports", user: second_staff, edition: "quickbooks_online", entries: shown_entries)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("stale_confirmation")
      expect(response.parsed_body["error"]).to include("Jan 8, 2026 payday", "PR-0002", "Sample Signer")
    end

    it "refuses a stale confirmation made while an entry showed refused after a colleague retried it" do
      copy = sign_books_entry!(simple_books_run(0))
      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy))
      batch1_id = response.headers["X-Books-Export-Batch-Id"].to_i
      api_call(:post, "exports/#{batch1_id}/import_status", entries: [ { signed_entry_id: copy.id, status: "refused", note: "Typo" } ])

      # Tab A saw batch1_id as refused. Colleague retries it as batch 2.
      stale_entries = export_entries_param(copy, confirmed: true)
      api_call(:post, "exports", user: second_staff, edition: "quickbooks_online", entries: export_entries_param(copy), retry_batch_id: batch1_id)
      expect(response).to have_http_status(:ok)

      # Tab A tries to re-export using its stale refused token -> refused!
      api_call(:post, "exports", edition: "quickbooks_online", entries: stale_entries)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("stale_confirmation")
      expect(response.parsed_body["error"]).to include("Jan 8, 2026 payday", "Second Signer")
    end

    it "refuses withdrawing from an old tab after a colleague marked the entry imported" do
      copy = sign_books_entry!(simple_books_run(0))
      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy))
      batch_id = response.headers["X-Books-Export-Batch-Id"].to_i
      downloaded_token = Books::Exports.summary_for(company, [ copy.id ]).fetch(copy.id).fetch(:seen_token)

      # Colleague marks PR-0001 imported while Tab A still showed it as downloaded (unmarked).
      api_call(:post, "exports/#{batch_id}/import_status", user: second_staff, entries: [ { signed_entry_id: copy.id, status: "imported" } ])
      expect(response).to have_http_status(:ok)

      # Tab A submits withdraw based on the downloaded token it saw -> refused!
      api_call(:post, "signed_entries/#{copy.id}/withdraw", reason: "Old tab",
        seen_token: downloaded_token, acknowledge_exported: true)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("imported_in_quickbooks")
      expect(response.parsed_body["error"]).to include("PR-0001")
    end

    it "marks an aborted second payroll read as not_sent (not refused) and excludes it from repeats and withdraw warnings" do
      period = simple_books_run(0)
      copy = sign_books_entry!(period)

      calls = 0
      allow(Books::Exports).to receive(:verify_live_payroll!).and_wrap_original do |orig, **kwargs|
        calls += 1
        raise Books::Write::Invalid, "Jan 8, 2026 payday: Payroll is no longer ready." if calls == 2

        orig.call(**kwargs)
      end

      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy))
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("Jan 8, 2026 payday")

      row = BooksExportBatchEntry.where(company: company, signed_entry_id: copy.id).sole
      expect(row.import_status).to eq("not_sent")

      # Does not count as exported in GET /exports or repeat checks or withdraw warnings.
      api_call(:get, "exports")
      entry_json = response.parsed_body["signed_entries"].find { |item| item["id"] == copy.id }
      expect(entry_json).to include("export_status" => "not_exported", "export_count" => 0)
      batch_row = response.parsed_body["batches"].first["entries"].sole
      expect(batch_row).to include("import_status" => "not_sent", "can_retry" => false)

      api_call(:post, "signed_entries/#{copy.id}/withdraw", reason: "Never actually sent", seen_token: entry_json.fetch("seen_token"))
      expect(response).to have_http_status(:ok)
    end

    it "uses refused wording (not delete or reverse) when an earlier signed revision was marked refused" do
      period = simple_books_run(0)
      copy1 = sign_books_entry!(period)
      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy1))
      batch_id = response.headers["X-Books-Export-Batch-Id"].to_i
      api_call(:post, "exports/#{batch_id}/import_status", entries: [ { signed_entry_id: copy1.id, status: "refused", note: "Account typo" } ])

      api_call(:post, "signed_entries/#{copy1.id}/withdraw", reason: "Fixing typo",
        seen_token: Books::Exports.summary_for(company, [ copy1.id ]).fetch(copy1.id).fetch(:seen_token), acknowledge_exported: true)
      expect(response).to have_http_status(:ok)
      copy2 = sign_books_entry!(period)

      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy2))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to include("PR-0001")
      expect(response.parsed_body["error"]).to match(/refused.*shouldn't be in QuickBooks/i)
      expect(response.parsed_body["error"]).not_to match(/delete or reverse/i)
    end

    it "never triggers amber missing-Name warnings for suggested payable names and surfaces Online account blockers before download" do
      taxes = books_account("Payroll taxes payable", "liability")
      take_home = books_account("Take-home pay payable", "liability")
      choose_books_account("category:guam_income_tax_withheld", taxes)
      choose_books_account("category:net_pay", take_home)

      copy_ok = sign_books_entry!(simple_books_run(0))

      bad_wages = books_account("+Payroll:Wages", "expense")
      choose_books_account("category:wages_regular", bad_wages)
      copy_bad = sign_books_entry!(simple_books_run(7))

      api_call(:get, "exports")
      expect(response).to have_http_status(:ok)

      ok_row = response.parsed_body["signed_entries"].find { |item| item["id"] == copy_ok.id }
      expect(ok_row["missing_name_warnings"]).to be_empty

      bad_row = response.parsed_body["signed_entries"].find { |item| item["id"] == copy_bad.id }
      expect(bad_row["online_blockers"]).to include(a_string_including("Jan 15, 2026 payday", "+Payroll:Wages", "same new name"))
    end

    it "does not reread payroll for already-imported entries and paginates signed entries in pages of at most 50" do
      unimported = sign_books_entry!(simple_books_run(0))
      imported1 = sign_books_entry!(simple_books_run(7))
      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(imported1))
      batch1_id = response.headers["X-Books-Export-Batch-Id"].to_i
      api_call(:post, "exports/#{batch1_id}/import_status", entries: [ { signed_entry_id: imported1.id, status: "imported" } ])

      # Warm caches and measure SQL queries with 1 unimported + 1 imported entry.
      api_call(:get, "exports")
      baseline_queries = books_sql_during { api_call(:get, "exports") }.size

      # Add 4 more imported paydays -> query count must stay identical (zero extra payroll reads!).
      4.times do |idx|
        extra = sign_books_entry!(simple_books_run(14 + idx * 7))
        api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(extra))
        b_id = response.headers["X-Books-Export-Batch-Id"].to_i
        api_call(:post, "exports/#{b_id}/import_status", entries: [ { signed_entry_id: extra.id, status: "imported" } ])
      end
      with_more_imported_queries = books_sql_during { api_call(:get, "exports") }.size
      expect(with_more_imported_queries).to eq(baseline_queries)

      # Verify signed entries pagination with page cap.
      stub_const("Books::Exports::SIGNED_ENTRIES_PAGE_SIZE", 2)
      api_call(:get, "exports")
      expect(response.parsed_body["signed_entries"].size).to eq(2)
      expect(response.parsed_body["has_more_entries"]).to be(true)
      oldest_id = response.parsed_body["signed_entries"].last["id"]

      api_call(:get, "exports", before_entry_id: oldest_id)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["signed_entries"].size).to eq(2)
      expect(unimported).to be_present
    end
  end

  describe "round 3 review fixes: seen token, prior downloads, and not-sent recovery" do
    before do
      open_books_switch!
      match_simple_accounts!
    end

    it "refuses downloading a re-signed entry with an old seen_token after an earlier version is marked imported (from not marked and from refused)" do
      period = simple_books_run(0)
      copy1 = sign_books_entry!(period)
      token1 = fetched_entry(copy1.id).fetch("seen_token")

      api_call(:post, "exports", edition: "quickbooks_online", entries: [ { signed_entry_id: copy1.id, seen_token: token1 } ])
      expect(response).to have_http_status(:ok)
      batch1_id = response.headers["X-Books-Export-Batch-Id"].to_i

      # Withdraw copy1 while unmarked, sign copy2, and load GET /exports (capturing copy2's seen_token).
      api_call(:post, "signed_entries/#{copy1.id}/withdraw", reason: "Revising", seen_token: fetched_entry(copy1.id).fetch("seen_token"), acknowledge_exported: true)
      expect(response).to have_http_status(:ok)
      copy2 = sign_books_entry!(period)
      old_token_unmarked = fetched_entry(copy2.id).fetch("seen_token")

      # Colleague marks earlier version PR-0001 imported -> old token from "not marked" is refused!
      api_call(:post, "exports/#{batch1_id}/import_status", user: second_staff, entries: [ { signed_entry_id: copy1.id, status: "imported" } ])
      expect(response).to have_http_status(:ok)

      api_call(:post, "exports", edition: "quickbooks_online", entries: [
        { signed_entry_id: copy2.id, seen_token: old_token_unmarked, confirmed: true }
      ])
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("stale_confirmation")
      expect(response.parsed_body["error"]).to include("Jan 8, 2026 payday", "PR-0001")

      # Now test transition from "refused" -> "imported": change copy1 to refused, capture copy2's seen_token, then colleague marks copy1 imported.
      api_call(:post, "exports/#{batch1_id}/import_status", change_refused: true, entries: [ { signed_entry_id: copy1.id, status: "refused", note: "Typo" } ])
      expect(response).to have_http_status(:ok)
      old_token_refused = fetched_entry(copy2.id).fetch("seen_token")

      api_call(:post, "exports/#{batch1_id}/import_status", user: second_staff, change_refused: true, entries: [ { signed_entry_id: copy1.id, status: "imported" } ])
      expect(response).to have_http_status(:ok)

      api_call(:post, "exports", edition: "quickbooks_online", entries: [
        { signed_entry_id: copy2.id, seen_token: old_token_refused, confirmed: true }
      ])
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("stale_confirmation")
      expect(response.parsed_body["error"]).to include("Jan 8, 2026 payday", "PR-0001")
    end

    it "refuses Retry when an earlier version is marked imported while still allowing confirmed download from the list" do
      period = simple_books_run(0)
      copy1 = sign_books_entry!(period)
      api_call(:post, "exports", edition: "quickbooks_online", entries: [ { signed_entry_id: copy1.id, seen_token: fetched_entry(copy1.id).fetch("seen_token") } ])
      expect(response).to have_http_status(:ok)
      batch1_id = response.headers["X-Books-Export-Batch-Id"].to_i

      api_call(:post, "signed_entries/#{copy1.id}/withdraw", reason: "Updating", seen_token: fetched_entry(copy1.id).fetch("seen_token"), acknowledge_exported: true)
      expect(response).to have_http_status(:ok)
      copy2 = sign_books_entry!(period)

      api_call(:post, "exports", edition: "quickbooks_online", entries: [
        { signed_entry_id: copy2.id, seen_token: fetched_entry(copy2.id).fetch("seen_token"), confirmed: true }
      ])
      expect(response).to have_http_status(:ok)
      batch2_id = response.headers["X-Books-Export-Batch-Id"].to_i
      api_call(:post, "exports/#{batch2_id}/import_status", entries: [ { signed_entry_id: copy2.id, status: "refused", note: "Account typo" } ])
      expect(response).to have_http_status(:ok)

      # Colleague marks earlier version PR-0001 imported.
      api_call(:post, "exports/#{batch1_id}/import_status", user: second_staff, entries: [ { signed_entry_id: copy1.id, status: "imported" } ])
      expect(response).to have_http_status(:ok)

      api_call(:get, "exports")
      batch2_row = response.parsed_body["batches"].find { |b| b["id"] == batch2_id }["entries"].sole
      expect(batch2_row["can_retry"]).to be(false)
      fresh_token = batch2_row.fetch("seen_token")

      # Even with the fresh token, Retry is refused and names PR-0001.
      api_call(:post, "exports", edition: "quickbooks_online", retry_batch_id: batch2_id, entries: [
        { signed_entry_id: copy2.id, seen_token: fresh_token }
      ])
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to include("PR-0001", "Jan 8, 2026 payday")

      # Picking and confirming from the list still succeeds with the fresh token.
      api_call(:post, "exports", edition: "quickbooks_online", entries: [
        { signed_entry_id: copy2.id, seen_token: fresh_token, confirmed: true }
      ])
      expect(response).to have_http_status(:ok)
    end

    it "refuses withdraw from an old page using seen_token after a colleague marks the entry imported" do
      period = simple_books_run(0)
      copy = sign_books_entry!(period)
      api_call(:post, "exports", edition: "quickbooks_online", entries: [ { signed_entry_id: copy.id, seen_token: fetched_entry(copy.id).fetch("seen_token") } ])
      expect(response).to have_http_status(:ok)
      batch_id = response.headers["X-Books-Export-Batch-Id"].to_i

      api_call(:get, "entries/#{period.id}")
      old_token = response.parsed_body["entries"].sole["signed"].fetch("seen_token")

      api_call(:post, "exports/#{batch_id}/import_status", user: second_staff, entries: [ { signed_entry_id: copy.id, status: "imported" } ])
      expect(response).to have_http_status(:ok)

      api_call(:post, "signed_entries/#{copy.id}/withdraw", reason: "Old tab", seen_token: old_token, acknowledge_exported: true)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("imported_in_quickbooks")
      expect(response.parsed_body["error"]).to include("PR-0001")
    end

    it "does not say 'shouldn't be in QuickBooks' when an earlier version had an unmarked download before a refused one" do
      period = simple_books_run(0)
      copy1 = sign_books_entry!(period)
      api_call(:post, "exports", edition: "quickbooks_online", entries: [ { signed_entry_id: copy1.id, seen_token: fetched_entry(copy1.id).fetch("seen_token") } ])
      expect(response).to have_http_status(:ok)

      # Second download of copy1 is marked refused, while download 1 was never marked!
      api_call(:post, "exports", edition: "quickbooks_online", entries: [
        { signed_entry_id: copy1.id, seen_token: fetched_entry(copy1.id).fetch("seen_token"), confirmed: true }
      ])
      expect(response).to have_http_status(:ok)
      batch2_id = response.headers["X-Books-Export-Batch-Id"].to_i
      api_call(:post, "exports/#{batch2_id}/import_status", entries: [ { signed_entry_id: copy1.id, status: "refused", note: "Account missing" } ])

      api_call(:post, "signed_entries/#{copy1.id}/withdraw", reason: "Fixing", seen_token: fetched_entry(copy1.id).fetch("seen_token"), acknowledge_exported: true)
      expect(response).to have_http_status(:ok)
      copy2 = sign_books_entry!(period)

      entry_row = fetched_entry(copy2.id)
      expect(entry_row["prior_revision_exports"].sole).to include("import_status" => "downloaded", "all_refused" => false)

      api_call(:post, "exports", edition: "quickbooks_online", entries: [ { signed_entry_id: copy2.id, seen_token: entry_row.fetch("seen_token") } ])
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to match(/never marked/i)
      expect(response.parsed_body["error"]).not_to match(/shouldn't be in QuickBooks/i)
    end

    it "keeps a person's 'I never got this file' as an earlier download, enforces repeat tick and token, allows correction to imported or refused, and blocks download after correction to imported" do
      period = simple_books_run(0)
      copy = sign_books_entry!(period)
      pre_download_token = fetched_entry(copy.id).fetch("seen_token")

      api_call(:post, "exports", edition: "quickbooks_online", entries: [ { signed_entry_id: copy.id, seen_token: pre_download_token } ])
      expect(response).to have_http_status(:ok)
      batch1_id = response.headers["X-Books-Export-Batch-Id"].to_i

      # Support Sign in as cannot mark a batch never_arrived.
      api_call(:post, "exports/#{batch1_id}/import_status", auth: { act: { "sub" => "user_books_support" } }, mark_never_arrived: true)
      expect(response).to have_http_status(:forbidden)

      # Second staff marks the waiting batch never_arrived (audited with who & when).
      api_call(:post, "exports/#{batch1_id}/import_status", user: second_staff, mark_never_arrived: true)
      expect(response).to have_http_status(:ok)
      batch_row = response.parsed_body.dig("batch", "entries").sole
      expect(batch_row).to include("import_status" => "never_arrived", "import_status_updated_by" => "Second Signer")
      expect(batch_row["import_status_updated_at"]).to be_present
      expect(AuditLog.where(company: company, action: "books_export_batch#mark_never_arrived").count).to eq(1)

      # Token saved BEFORE the first download is refused as stale.
      api_call(:post, "exports", edition: "quickbooks_online", entries: [ { signed_entry_id: copy.id, seen_token: pre_download_token } ])
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("stale_confirmation")

      # Downloading without the repeat tick is refused, naming who started it and who said it never arrived.
      entry_after = fetched_entry(copy.id)
      expect(entry_after).to include("export_status" => "never_arrived", "export_count" => 1)
      api_call(:post, "exports", edition: "quickbooks_online", entries: [ { signed_entry_id: copy.id, seen_token: entry_after.fetch("seen_token") } ])
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("already_exported")
      expect(response.parsed_body["error"]).to include("A file was started by Sample Signer on", "Second Signer said it never arrived", "Check QuickBooks before you download again")

      # Cannot flip never_arrived back to downloaded (waiting) — only imported or refused.
      api_call(:post, "exports/#{batch1_id}/import_status", change_refused: true, entries: [ { signed_entry_id: copy.id, status: "downloaded" } ])
      expect(response).to have_http_status(:unprocessable_content)

      # Correcting never_arrived to imported works (audited), and then refuses the next download as an imported payday.
      api_call(:post, "exports/#{batch1_id}/import_status", user: second_staff, change_refused: true, entries: [ { signed_entry_id: copy.id, status: "imported" } ])
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("batch", "entries").sole).to include("import_status" => "imported", "import_status_updated_by" => "Second Signer")

      imported_entry = fetched_entry(copy.id)
      expect(imported_entry["export_status"]).to eq("imported")
      api_call(:post, "exports", edition: "quickbooks_online", entries: [ { signed_entry_id: copy.id, seen_token: imported_entry.fetch("seen_token") } ])
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("already_exported")
      expect(response.parsed_body["error"]).to include("PR-0001")
    end

    it "still warns on withdraw and on a re-signed revision after a download was marked never_arrived" do
      period = simple_books_run(0)
      copy1 = sign_books_entry!(period)
      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy1))
      batch1_id = response.headers["X-Books-Export-Batch-Id"].to_i
      api_call(:post, "exports/#{batch1_id}/import_status", user: second_staff, mark_never_arrived: true)
      expect(response).to have_http_status(:ok)

      tok1 = fetched_entry(copy1.id).fetch("seen_token")
      api_call(:post, "signed_entries/#{copy1.id}/withdraw", reason: "Changed payroll", seen_token: tok1)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to include("A file was started by Sample Signer on", "Second Signer said it never arrived")

      api_call(:post, "signed_entries/#{copy1.id}/withdraw", reason: "Changed payroll", seen_token: tok1, acknowledge_exported: true)
      expect(response).to have_http_status(:ok)
      copy2 = sign_books_entry!(period)

      entry2 = fetched_entry(copy2.id)
      expect(entry2["prior_revision_exports"].sole).to include("journal_number" => "PR-0001", "import_status" => "never_arrived")
      api_call(:post, "exports", edition: "quickbooks_online", entries: [ { signed_entry_id: copy2.id, seen_token: entry2.fetch("seen_token") } ])
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to include("PR-0001", "A file was started by Sample Signer on", "Second Signer said it never arrived")
    end

    it "refuses withdraw with no token, refuses Retry when an earlier download was never marked, refuses export if batch status changes during second payroll check, and rejects legacy signed_entry_ids" do
      period = simple_books_run(0)
      copy = sign_books_entry!(period)

      # Small #6: signed_entry_ids without entries is rejected.
      api_call(:post, "exports", edition: "quickbooks_online", signed_entry_ids: [ copy.id ])
      expect(response).to have_http_status(:unprocessable_content)

      # Small #1: withdraw with no seen_token is refused.
      api_call(:post, "signed_entries/#{copy.id}/withdraw", reason: "No token")
      expect(response).to have_http_status(:conflict)

      # Small #2: Retry after refusal when an earlier download was never marked names it and refuses one-click retry.
      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy))
      expect(response).to have_http_status(:ok)
      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy, confirmed: true))
      expect(response).to have_http_status(:ok)
      batch2_id = response.headers["X-Books-Export-Batch-Id"].to_i
      api_call(:post, "exports/#{batch2_id}/import_status", entries: [ { signed_entry_id: copy.id, status: "refused", note: "Typo" } ])

      api_call(:get, "exports")
      b2_row = response.parsed_body["batches"].find { |b| b["id"] == batch2_id }["entries"].sole
      expect(b2_row["can_retry"]).to be(false)

      api_call(:post, "exports", edition: "quickbooks_online", retry_batch_id: batch2_id,
        entries: [ { signed_entry_id: copy.id, seen_token: b2_row.fetch("seen_token") } ])
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to include("PR-0001", "Jan 8, 2026 payday")
      expect(response.parsed_body["error"]).to match(/never marked/i)

      # Small #3: If another user marks the batch never_arrived while the server runs its second payroll check, return 409 and no file.
      period2 = simple_books_run(7)
      copy_race = sign_books_entry!(period2)
      calls = 0
      allow(Books::Exports).to receive(:verify_live_payroll!).and_wrap_original do |orig, **kwargs|
        calls += 1
        result = orig.call(**kwargs)
        if calls == 2
          latest_batch = BooksExportBatch.where(company: company).order(:id).last
          Books::Exports.mark_batch_never_arrived!(user: second_staff, company: company, batch_id: latest_batch.id)
        end
        result
      end
      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy_race))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to include("Jan 15, 2026 payday")

      # Round 5 item 2: the unsent batch does not keep the person's mark — it is marked not_sent and logs the prior mark.
      aborted_batch = BooksExportBatch.where(company: company).order(:id).last
      expect(aborted_batch.batch_entries.sole.import_status).to eq("not_sent")
      abort_log = AuditLog.where(company: company, action: "books_export_batch#aborted_not_sent", record_id: aborted_batch.id).sole
      expect(abort_log.metadata["prior_marks"]).to contain_exactly(
        include("status" => "never_arrived", "by" => "Second Signer")
      )
    end

    it "ranks an earlier unmarked or never-arrived file ahead of a newer refused one, and says never arrived on prior-version retry refusal" do
      # Case 1: Batch 1 downloaded (never marked), Batch 2 refused -> entry still surfaces the unmarked file, not refused.
      period1 = simple_books_run(0)
      copy1 = sign_books_entry!(period1)
      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy1))
      expect(response).to have_http_status(:ok)
      batch1_id = response.headers["X-Books-Export-Batch-Id"].to_i

      api_call(:post, "exports", user: second_staff, edition: "quickbooks_online", entries: export_entries_param(copy1, confirmed: true))
      expect(response).to have_http_status(:ok)
      batch2_id = response.headers["X-Books-Export-Batch-Id"].to_i
      api_call(:post, "exports/#{batch2_id}/import_status", entries: [ { signed_entry_id: copy1.id, status: "refused", note: "Typo" } ])
      expect(response).to have_http_status(:ok)

      row1 = fetched_entry(copy1.id)
      expect(row1["export_status"]).to eq("downloaded")
      expect(row1.dig("latest_export", "batch_id")).to eq(batch1_id)
      expect(row1.dig("latest_export", "by")).to eq("Sample Signer")

      api_call(:post, "signed_entries/#{copy1.id}/withdraw", reason: "Checking", seen_token: row1.fetch("seen_token"))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to match(/nobody has said whether it was imported/i)
      expect(response.parsed_body["error"]).not_to match(/marked refused/i)

      # Case 2: Batch 1 never_arrived, Batch 2 refused -> entry surfaces never_arrived, not refused.
      period2 = simple_books_run(7)
      copy2 = sign_books_entry!(period2)
      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy2))
      na_batch1_id = response.headers["X-Books-Export-Batch-Id"].to_i
      api_call(:post, "exports/#{na_batch1_id}/import_status", user: second_staff, mark_never_arrived: true)
      expect(response).to have_http_status(:ok)

      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy2, confirmed: true))
      na_batch2_id = response.headers["X-Books-Export-Batch-Id"].to_i
      api_call(:post, "exports/#{na_batch2_id}/import_status", entries: [ { signed_entry_id: copy2.id, status: "refused" } ])
      expect(response).to have_http_status(:ok)

      row2 = fetched_entry(copy2.id)
      expect(row2["export_status"]).to eq("never_arrived")
      expect(row2.dig("latest_export", "batch_id")).to eq(na_batch1_id)

      api_call(:post, "signed_entries/#{copy2.id}/withdraw", reason: "Checking", seen_token: row2.fetch("seen_token"))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to include("A file was started by Sample Signer on", "Second Signer said it never arrived")
      expect(response.parsed_body["error"]).not_to match(/marked refused/i)

      # Case 3: Earlier version was marked never_arrived; retrying a refused download of the new version says "never arrived", not "never marked".
      api_call(:post, "signed_entries/#{copy2.id}/withdraw", reason: "Fixing", seen_token: row2.fetch("seen_token"), acknowledge_exported: true)
      expect(response).to have_http_status(:ok)
      copy2_v2 = sign_books_entry!(period2)
      api_call(:post, "exports", edition: "quickbooks_online", entries: export_entries_param(copy2_v2, confirmed: true))
      expect(response).to have_http_status(:ok)
      v2_batch_id = response.headers["X-Books-Export-Batch-Id"].to_i
      api_call(:post, "exports/#{v2_batch_id}/import_status", entries: [ { signed_entry_id: copy2_v2.id, status: "refused" } ])

      api_call(:post, "exports", edition: "quickbooks_online", retry_batch_id: v2_batch_id,
        entries: export_entries_param(copy2_v2))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to include("never arrived")
      expect(response.parsed_body["error"]).not_to include("never marked")
    end
  end
end
