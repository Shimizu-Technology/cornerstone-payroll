# frozen_string_literal: true

require "rails_helper"
require "caxlsx"

# p2.09 (#977): the Daily Task Board behind TaxPractice::BaseController, for
# every Tax staff role, with optional same-organization links to a tax
# client, service type or tax return, and spreadsheet preview/import.
RSpec.describe "Api::V1::TaxPractice daily task board", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:other_org) { create(:organization) }
  let(:preparer) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_daily_preparer") }
  let(:reviewer) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_daily_reviewer") }
  let(:leaver) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_daily_leaver") }
  let(:base) { "/api/v1/tax_practice/daily_tasks" }
  let(:imports) { "/api/v1/tax_practice/daily_task_imports" }
  let!(:links) do
    as_tax_staff(organization) do
      client = TaxClient.create!(organization: organization, first_name: "Avery", last_name: "Sample")
      other_client = TaxClient.create!(organization: organization, first_name: "Blair", last_name: "Sample")
      { client: client, other_client: other_client,
        service: PracticeServiceType.create!(organization: organization, name: "Individual return"),
        tax_return: TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2026) }
    end
  end
  let!(:foreign) do
    as_tax_staff(other_org) do
      client = TaxClient.create!(organization: other_org, first_name: "Drew", last_name: "Elsewhere")
      { client: client, service: PracticeServiceType.create!(organization: other_org, name: "Elsewhere service"),
        tax_return: TaxReturn.create!(organization: other_org, tax_client: client, tax_year: 2026) }
    end
  end

  around do |example|
    original = ENV.fetch("REQUIRE_MFA", nil)
    ENV["REQUIRE_MFA"] = "false"
    # 2026-12-08 10:00 in Guam (ChST).
    travel_to(Time.utc(2026, 12, 8, 0, 0, 0)) { example.run }
  ensure
    original.nil? ? ENV.delete("REQUIRE_MFA") : ENV["REQUIRE_MFA"] = original
  end

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    tax_workspace_on!(organization)
    tax_grant!(preparer, organization)
    tax_grant!(reviewer, organization)
    tax_grant!(leaver, organization)
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def json_post(path, user, params = {})
    post path, headers: tax_sign_in(user), params: params, as: :json
  end

  def board(user = preparer, **params)
    get base, headers: tax_sign_in(user), params: params
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("daily_tasks")
  end

  def upload(content, name: "tasks.csv", type: "text/csv")
    Rack::Test::UploadedFile.new(StringIO.new(content), type, original_filename: name)
  end

  def xlsx(rows, formula: false)
    package = Axlsx::Package.new
    package.workbook.add_worksheet(name: "Tasks") do |sheet|
      rows.each { |row| sheet.add_row(row) }
      sheet.add_row([ "Totals", "=1+1" ], escape_formulas: false) if formula
    end
    package.to_stream.read
  end

  it "creates, edits, filters and deletes tasks by ChST date with optional same-organization links" do
    json_post(base, preparer, daily_task: { task_date: "2026-12-08", title: "Call client about W-2", priority: "high",
      assigned_to_id: preparer.id, tax_return_id: links[:tax_return].id, practice_service_type_id: links[:service].id })
    expect(response).to have_http_status(:created), response.body
    task = response.parsed_body.fetch("daily_task")
    expect(task).to include("tax_client_id" => links[:client].id, "tax_client_name" => "Sample, Avery", "position" => 0,
      "created_by_id" => preparer.id, "status" => "not_started")
    json_post(base, reviewer, daily_task: { task_date: "2026-12-08", title: "Review returns", assigned_to_id: reviewer.id })
    json_post(base, reviewer, daily_task: { task_date: "2026-12-09", title: "Tomorrow" })

    expect(board.pluck("title")).to eq([ "Call client about W-2", "Review returns" ])
    expect(board(scope: "mine").pluck("title")).to eq([ "Call client about W-2" ])
    expect(board(priority: "high").size).to eq(1)
    expect(board(tax_client_id: links[:client].id).size).to eq(1)
    expect(board(from: "2026-12-08", to: "2026-12-09").size).to eq(3)
    get base, headers: tax_sign_in(preparer), params: { priority: "someday" }
    expect(response).to have_http_status(:unprocessable_content)
    get base, headers: tax_sign_in(preparer), params: { from: "2026-01-01", to: "2026-12-31" }
    expect(response.parsed_body.fetch("code")).to eq("invalid_filter")

    patch "#{base}/#{task.fetch('id')}", headers: tax_sign_in(reviewer), as: :json, params: { daily_task: { status: "completed" } }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("daily_task")).to include("done" => true, "completed_by_id" => reviewer.id)
    expect(board(status: "done").size).to eq(1)
    patch "#{base}/#{task.fetch('id')}", headers: tax_sign_in(reviewer), as: :json, params: { daily_task: { status: "in_review" } }
    expect(response.parsed_body.fetch("daily_task")).to include("completed_at" => nil, "completed_by_id" => nil)

    [
      { tax_client_id: foreign[:client].id }, { practice_service_type_id: foreign[:service].id },
      { tax_return_id: foreign[:tax_return].id }, { tax_client_id: links[:other_client].id, tax_return_id: links[:tax_return].id },
      { assigned_to_id: create(:user, organization: other_org, company: nil, role: :tax_only).id }, { status: "archived" }
    ].each do |attributes|
      json_post(base, preparer, daily_task: { task_date: "2026-12-08", title: "Bad link", **attributes })
      expect(response).to have_http_status(:unprocessable_content), attributes.inspect
      expect(response.parsed_body.fetch("code")).to eq("daily_task_invalid")
    end
    json_post(base, preparer, daily_task: { task_date: "12/08/2026", title: "Bad date" })
    expect(response.parsed_body.fetch("code")).to eq("invalid_date")

    delete "#{base}/#{task.fetch('id')}", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:no_content)
    get "#{base}/#{task.fetch('id')}", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:not_found)

    entries = tax_audit_entries
    expect(entries.map(&:event_category).uniq).to include("read", "mutation")
    expect(entries.select { |entry| entry.outcome == "denied" }.size).to be >= 8
    expect(payroll_audit_actions.grep(/tax_practice|daily/)).to be_empty
  end

  it "reorders a date, bulk-creates all or nothing, and copies to another date once" do
    ids = %w[First Second Third].map do |title|
      json_post(base, preparer, daily_task: { task_date: "2026-12-08", title: title })
      response.parsed_body.dig("daily_task", "id")
    end

    json_post("#{base}/reorder", preparer, task_date: "2026-12-08", task_ids: ids.reverse)
    expect(response).to have_http_status(:ok), response.body
    expect(board.pluck("id")).to eq(ids.reverse)
    json_post("#{base}/reorder", preparer, task_date: "2026-12-08", task_ids: ids.first(2))
    expect(response.parsed_body.fetch("code")).to eq("daily_task_order_invalid")

    json_post("#{base}/bulk_create", preparer, task_date: "2026-12-08", tasks: [ { title: "Bulk one" }, { title: "" } ])
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("daily_task_invalid")
    expect(board.size).to eq(3)
    json_post("#{base}/bulk_create", preparer, task_date: "2026-12-08", tasks: Array.new(101) { { title: "Too many" } })
    expect(response.parsed_body.fetch("code")).to eq("bulk_tasks_invalid")
    json_post("#{base}/bulk_create", preparer, task_date: "2026-12-08", tasks: [ { title: "Bulk one", priority: "urgent" },
      { title: "Bulk two", tax_client_id: links[:client].id } ])
    expect(response).to have_http_status(:created), response.body
    expect(board.pluck("title").last(2)).to eq([ "Bulk one", "Bulk two" ])

    patch "#{base}/#{ids.first}", headers: tax_sign_in(preparer), as: :json, params: { daily_task: { status: "completed" } }
    patch "#{base}/#{ids.second}", headers: tax_sign_in(preparer), as: :json, params: { daily_task: { assigned_to_id: preparer.id } }
    patch "#{base}/#{ids.third}", headers: tax_sign_in(preparer), as: :json, params: { daily_task: { assigned_to_id: leaver.id } }
    expect(response).to have_http_status(:ok), response.body
    TenantScope.as_system(reason: "Spec grant revocation") do
      TaxStaffAccessGrant.find_by!(user: leaver).update!(status: "revoked", revoked_at: Time.current, revoked_by: preparer)
    end
    json_post("#{base}/copy_to_date", reviewer, task_ids: ids, target_date: "2026-12-09")
    expect(response).to have_http_status(:created), response.body
    copies = response.parsed_body.fetch("daily_tasks")
    expect(copies.pluck("copied_from_id")).to eq(ids)
    expect(copies.pluck("status")).to all(eq("not_started"))
    expect(copies.pluck("created_by_id")).to all(eq(reviewer.id))
    # The leaver no longer holds a Tax grant, so that copy is unassigned.
    expect(copies.pluck("assigned_to_id")).to eq([ nil, preparer.id, nil ])

    json_post("#{base}/copy_to_date", reviewer, task_ids: ids, target_date: "2026-12-09")
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("created_count" => 0, "skipped_ids" => ids)
    expect(board(date: "2026-12-09").size).to eq(3)

    foreign_task = as_tax_staff(other_org) do
      PracticeDailyTask.create!(organization: other_org, task_date: Date.new(2026, 12, 8), title: "Elsewhere")
    end
    json_post("#{base}/copy_to_date", reviewer, task_ids: [ foreign_task.id ], target_date: "2026-12-09")
    expect(response).to have_http_status(:not_found)
    expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 404)
  end

  it "previews and imports CSV and XLSX spreadsheets with strict links and safe parsing" do
    csv = <<~CSV
      Client,Comments,Status,Priority,Due Date,tax_client_id,tax_return_id,Staff
      Prepare 1040,Waiting on W-2,1 - Not Started,high,12/15/2026,#{links[:client].id},#{links[:tax_return].id},Someone
      Review GRT,,3 - Reviewing,,2026-12-20,,,
      Foreign client,,,,,#{foreign[:client].id},,
      Mismatch,,,,,#{links[:other_client].id},#{links[:tax_return].id},
    CSV
    post "#{imports}/preview", headers: tax_sign_in(preparer), params: { task_date: "2026-12-08", file: upload(csv) }
    expect(response).to have_http_status(:ok), response.body
    preview = response.parsed_body
    expect(preview).to include("format" => "csv", "total_rows" => 4, "valid_rows" => 2, "invalid_rows" => 2, "dry_run" => true,
      "ignored_columns" => [ "Staff" ])
    expect(preview.fetch("rows").first).to include("title" => "Prepare 1040", "task_status" => "not_started", "priority" => "high")
    expect(preview.fetch("rows").second).to include("task_status" => "in_review")
    expect(as_tax_staff(organization) { PracticeDailyTask.count }).to eq(0)

    post imports, headers: tax_sign_in(preparer), params: { task_date: "2026-12-08", file: upload(csv) }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("import_rows_invalid")
    post imports, headers: tax_sign_in(preparer), params: { task_date: "2026-12-08", file: upload(csv), skip_invalid_rows: "true" }
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.fetch("created_count")).to eq(2)
    expect(board.map { |task| task.slice("title", "due_on", "tax_return_id") }).to eq([
      { "title" => "Prepare 1040", "due_on" => "2026-12-15", "tax_return_id" => links[:tax_return].id },
      { "title" => "Review GRT", "due_on" => "2026-12-20", "tax_return_id" => nil }
    ])

    workbook = xlsx([ %w[Title Priority Status], [ "Workbook task", "urgent", "Done" ] ])
    post imports, headers: tax_sign_in(preparer), params: { task_date: "2026-12-09",
      file: upload(workbook, name: "tasks.xlsx", type: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet") }
    expect(response).to have_http_status(:created), response.body
    expect(board(date: "2026-12-09").first).to include("title" => "Workbook task", "priority" => "urgent", "status" => "completed",
      "completed_by_id" => preparer.id)

    # Printer settings are a binary part Excel writes into ordinary
    # workbooks; they aren't macros.
    printer = Zip::OutputStream.write_buffer do |zip|
      Zip::File.open_buffer(StringIO.new(xlsx([ %w[Title], [ "Printed task" ] ]))) do |source|
        source.each do |entry|
          zip.put_next_entry(entry.name)
          zip.write(entry.get_input_stream.read)
        end
      end
      zip.put_next_entry("xl/printerSettings/printerSettings1.bin")
      zip.write("\x00\x01printer".b)
    end.string
    post "#{imports}/preview", headers: tax_sign_in(preparer), params: { task_date: "2026-12-10", file: upload(printer, name: "p.xlsx") }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("rows", 0)).to include("title" => "Printed task", "status" => "valid")

    post "#{imports}/preview", headers: tax_sign_in(preparer), params: { task_date: "2026-12-09",
      file: upload(xlsx([ %w[Title Description] ], formula: true), name: "f.xlsx") }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("rows", 0, "errors")).to include(a_string_matching(/Formulas aren't imported/))
    expect(response.parsed_body.dig("rows", 0, "title")).to eq("Totals")

    log = tax_audit_entries.select { |entry| entry.action.include?("daily_task_imports") }
    expect(log.map { |entry| [ entry.event_category, entry.outcome ] }).to include(%w[read success], %w[mutation denied], %w[mutation success])
    expect(log.map { |entry| entry.metadata.to_json }.join).not_to include("Prepare 1040")
  end

  # A hand-written worksheet: SafeXlsx accepts cells without "r" and elements
  # under a namespace prefix, so the formula check has to read both.
  def worksheet_xlsx(sheet_xml)
    Zip::OutputStream.write_buffer do |zip|
      Zip::File.open_buffer(StringIO.new(xlsx([ %w[Title] ]))) do |source|
        source.each do |entry|
          zip.put_next_entry(entry.name)
          zip.write(entry.name == "xl/worksheets/sheet1.xml" ? sheet_xml : entry.get_input_stream.read)
        end
      end
    end.string
  end

  it "refuses an uncached formula cell without an r attribute, and one under a prefixed namespace" do
    main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
    unnumbered = %(<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="#{main}"><sheetData>) +
                 %(<row r="1"><c r="A1" t="inlineStr"><is><t>Title</t></is></c></row>) +
                 %(<row r="2"><c r="A2" t="inlineStr"><is><t>Totals</t></is></c><c><f>1+1</f></c></row>) +
                 %(</sheetData></worksheet>)
    prefixed = %(<?xml version="1.0" encoding="UTF-8"?><x:worksheet xmlns:x="#{main}"><x:sheetData>) +
               %(<x:row r="1"><x:c r="A1" t="inlineStr"><x:is><x:t>Title</x:t></x:is></x:c></x:row>) +
               %(<x:row r="2"><x:c r="A2" t="inlineStr"><x:is><x:t>Totals</x:t></x:is></x:c><x:c r="B2"><x:f>1+1</x:f></x:c></x:row>) +
               %(</x:sheetData></x:worksheet>)
    xlsx_type = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"

    # Whatever the reader makes of such a file, nothing is imported from it.
    { "unnumbered.xlsx" => unnumbered, "prefixed.xlsx" => prefixed }.each do |name, sheet|
      post "#{imports}/preview", headers: tax_sign_in(preparer),
        params: { task_date: "2026-12-09", file: upload(worksheet_xlsx(sheet), name: name, type: xlsx_type) }
      rows = response.parsed_body["rows"]
      expect(response).to have_http_status(:unprocessable_content).or(have_http_status(:ok)), "#{name}: #{response.body}"
      expect(rows.to_a.all? { |row| row["errors"].to_a.any? { |error| error.match?(/Formulas aren't imported/) } }).to be(true), name
    end
    expect(board(date: "2026-12-09").map { |task| task["title"] }).not_to include("Totals")

    # The formula scan itself finds the cell in both shapes: a cell with no
    # r takes its row's number, and a prefixed worksheet reads the same.
    importer = PracticeDailyTaskImport.allocate
    { unnumbered => Set.new([ 2 ]), prefixed => Set.new([ 2 ]),
      unnumbered.sub('<row r="2">', "<row>") => Set.new([ 2 ]) }.each do |sheet, expected|
      Tempfile.create([ "formula-scan", ".xlsx" ], binmode: true) do |file|
        file.write(worksheet_xlsx(sheet))
        file.flush
        expect(importer.send(:formula_rows, file.path, "xl/worksheets/sheet1.xml")).to eq(expected)
      end
    end
  end

  it "refuses formula text in CSV cells, keeps numbered status labels, and refuses an import with no valid row" do
    csv = <<~CSV
      Title,Description,Status
      Normal task,Plain notes,1 - Not Started
      "=HYPERLINK(""http://example.test"")",,
      Sum,+1+1,
      Mention,@SUM(A1),
      Negative,-2+3,
    CSV
    post "#{imports}/preview", headers: tax_sign_in(preparer), params: { task_date: "2026-12-08", file: upload(csv) }
    expect(response).to have_http_status(:ok), response.body
    rows = response.parsed_body.fetch("rows")
    expect(rows.first).to include("status" => "valid", "task_status" => "not_started")
    expect(rows.drop(1).pluck("status")).to all(eq("invalid"))
    expect(rows.drop(1).map { |row| row.fetch("errors") }).to all(include(a_string_matching(/paste the values instead/)))

    only_formulas = "Title\n=1+1\n@cmd\n"
    post imports, headers: tax_sign_in(preparer), params: { task_date: "2026-12-08", file: upload(only_formulas),
      skip_invalid_rows: "true" }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("import_no_valid_rows")
    expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 422)
    expect(as_tax_staff(organization) { PracticeDailyTask.count }).to eq(0)
  end

  it "refuses every way of taking a date past #{PracticeDailyTask::MAX_PER_DATE} tasks" do
    stub_const("PracticeDailyTask::MAX_PER_DATE", 3)
    stub_const("Api::V1::TaxPractice::DailyTasksController::MAX_PER_DATE", 3)
    json_post("#{base}/bulk_create", preparer, task_date: "2026-12-08", tasks: [ { title: "One" }, { title: "Two" } ])
    expect(response).to have_http_status(:created), response.body
    json_post("#{base}/bulk_create", preparer, task_date: "2026-12-08", tasks: [ { title: "Three" }, { title: "Four" } ])
    expect(response.parsed_body.fetch("code")).to eq("daily_task_date_full")
    json_post(base, preparer, daily_task: { task_date: "2026-12-08", title: "Three" })
    expect(response).to have_http_status(:created)
    json_post(base, preparer, daily_task: { task_date: "2026-12-08", title: "Four" })
    expect(response.parsed_body.fetch("code")).to eq("daily_task_date_full")

    json_post(base, preparer, daily_task: { task_date: "2026-12-09", title: "Mover" })
    mover = response.parsed_body.dig("daily_task", "id")
    patch "#{base}/#{mover}", headers: tax_sign_in(preparer), as: :json, params: { daily_task: { task_date: "2026-12-08" } }
    expect(response.parsed_body.fetch("code")).to eq("daily_task_date_full")
    json_post("#{base}/copy_to_date", preparer, task_ids: [ mover ], target_date: "2026-12-08")
    expect(response.parsed_body.fetch("code")).to eq("daily_task_date_full")
    post imports, headers: tax_sign_in(preparer), params: { task_date: "2026-12-08", file: upload("title\nImported\n") }
    expect(response.parsed_body.fetch("code")).to eq("daily_task_date_full")

    expect(board.size).to eq(3)
    expect(tax_audit_entries.select { |entry| entry.metadata["code"] == "daily_task_date_full" }.size).to eq(5)
  end

  it "refuses unsafe or malformed files before reading any rows, logging each refusal" do
    # A valid workbook whose sheet inflates past 20 MB from a few kilobytes.
    sheet = %(<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>#{' ' * 21.megabytes}</sheetData></worksheet>)
    zip_bomb = Zip::OutputStream.write_buffer do |zip|
      Zip::File.open_buffer(StringIO.new(xlsx([ %w[Title] ]))) do |source|
        source.each do |entry|
          zip.put_next_entry(entry.name)
          zip.write(entry.name == "xl/worksheets/sheet1.xml" ? sheet : entry.get_input_stream.read)
        end
      end
    end.string
    expect(zip_bomb.bytesize).to be < 1.megabyte
    macro = Zip::OutputStream.write_buffer do |zip|
      zip.put_next_entry("[Content_Types].xml")
      zip.write("<Types/>")
      zip.put_next_entry("xl/vbaProject.bin")
      zip.write("binary")
    end.string
    {
      "file_encoding_invalid" => upload("title\nnul\0byte\n"),
      "file_encoding_invalid " => upload("title\n\xFF\xFE\n".b),
      "file_headers_missing" => upload("description\nno title column\n"),
      "file_no_rows" => upload("title\n"),
      "file_too_many_rows" => upload("title\n#{Array.new(501) { |n| "Task #{n}" }.join("\n")}\n"),
      "file_too_large" => upload("title\n#{'x' * (1.megabyte + 1)}\n"),
      "file_macros_refused" => upload(macro, name: "macro.xlsm"),
      "file_too_large  " => upload(zip_bomb, name: "bomb.xlsx"),
      "file_malformed" => upload("PK\x03\x04not a zip".b, name: "broken.xlsx"),
      "file_missing" => nil
    }.each do |code, file|
      post "#{imports}/preview", headers: tax_sign_in(preparer), params: { task_date: "2026-12-08", file: file }.compact
      expect(response).to have_http_status(:unprocessable_content), code
      expect(response.parsed_body.fetch("code")).to eq(code.strip)
      expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 422)
    end
    post imports, headers: tax_sign_in(preparer), params: { task_date: "someday", file: upload("title\nx\n") }
    expect(response.parsed_body.fetch("code")).to eq("invalid_date")
    expect(as_tax_staff(organization) { PracticeDailyTask.count }).to eq(0)
  end

  it "resolves assigned_to_name, reviewed_by_name, and isolated active staff_members for all Tax staff roles" do
    preparer.update!(name: "Sample Preparer")
    reviewer.update!(name: "Sample Checker")
    leaver.update!(name: "Revoked Staff")

    tax_admin = create(:user, organization: organization, company: nil, role: :tax_only,
      name: "Sample Admin", clerk_id: "user_daily_admin")
    tax_grant!(tax_admin, organization, tax_role: "admin")

    inactive_staff = create(:user, organization: organization, company: nil, role: :tax_only,
      name: "Inactive Staff", active: false, clerk_id: "user_daily_inactive")
    tax_grant!(inactive_staff, organization)

    ungranted_staff = create(:user, organization: organization, company: nil, role: :tax_only,
      name: "Ungranted Staff", clerk_id: "user_daily_ungranted")
    expect(ungranted_staff).to be_persisted

    foreign_staff = create(:user, organization: other_org, company: nil, role: :tax_only,
      name: "Foreign Staff", clerk_id: "user_daily_foreign")
    tax_workspace_on!(other_org)
    tax_grant!(foreign_staff, other_org)

    TenantScope.as_system(reason: "Spec grant revocation") do
      TaxStaffAccessGrant.find_by!(user: leaver).update!(status: "revoked", revoked_at: Time.current, revoked_by: tax_admin)
    end

    reviewed_return = as_tax_staff(organization) do
      links[:tax_return].update!(reviewed_by: reviewer)
      links[:tax_return]
    end
    unreviewed_return = as_tax_staff(organization) do
      TaxReturn.create!(organization: organization, tax_client: links[:other_client], tax_year: 2026)
    end

    json_post(base, preparer, daily_task: {
      task_date: "2026-12-08", title: "Finish reviewed return", assigned_to_id: preparer.id, tax_return_id: reviewed_return.id
    })
    expect(response).to have_http_status(:created), response.body
    created_task = response.parsed_body.fetch("daily_task")
    expect(created_task).to include("assigned_to_name" => "Sample Preparer", "reviewed_by_name" => "Sample Checker")

    patch "#{base}/#{created_task.fetch('id')}", headers: tax_sign_in(preparer), as: :json,
      params: { daily_task: { status: "in_progress" } }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("daily_task")).to include(
      "status" => "in_progress", "assigned_to_name" => "Sample Preparer", "reviewed_by_name" => "Sample Checker"
    )

    json_post(base, tax_admin, daily_task: {
      task_date: "2026-12-08", title: "Unassigned task on unreviewed return", tax_return_id: unreviewed_return.id
    })
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.fetch("daily_task")).to include("assigned_to_name" => nil, "reviewed_by_name" => nil)

    # Both non-admin employee (preparer) and admin (tax_admin) receive the same isolated staff directory.
    [ preparer, tax_admin ].each do |actor|
      get base, headers: tax_sign_in(actor), params: { date: "2026-12-08", scope: "firm" }
      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body

      expect(body.fetch("staff_members")).to eq([
        { "id" => tax_admin.id, "name" => "Sample Admin" },
        { "id" => reviewer.id, "name" => "Sample Checker" },
        { "id" => preparer.id, "name" => "Sample Preparer" }
      ])
      expect(body.fetch("staff_members").flat_map(&:keys).uniq).to contain_exactly("id", "name")

      tasks_by_title = body.fetch("daily_tasks").index_by { |row| row.fetch("title") }
      expect(tasks_by_title.fetch("Finish reviewed return")).to include(
        "assigned_to_name" => "Sample Preparer", "reviewed_by_name" => "Sample Checker"
      )
      expect(tasks_by_title.fetch("Unassigned task on unreviewed return")).to include(
        "assigned_to_name" => nil, "reviewed_by_name" => nil
      )
    end
  end
end
