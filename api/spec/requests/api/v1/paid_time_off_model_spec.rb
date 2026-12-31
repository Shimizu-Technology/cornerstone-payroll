# frozen_string_literal: true

require "rails_helper"
require "csv"

# Every order of client answers, staff edits, imports and timecards keeps the
# rules in PaidTimeOffModel: the same hours, owner, notice and gross pay after
# every step. Orders of up to three steps (five with the client's extra worked
# hours) are all run, and longer ones are a fixed random sample.
# PTO_MODEL_STEPS, PTO_MODEL_SAMPLE and PTO_MODEL_SEED run a larger one.
RSpec.describe "Who owns a paycheck's paid time off, step by step", type: :request do
  let(:company) { create(:company, payroll_intake_source_types: [ source_type ], payroll_intake_settings: settings) }
  let(:sender) { create(:user, organization: company.organization, company: company, role: "client") }
  let(:staff) { create(:user, organization: company.organization, company: company, role: "admin") }
  let!(:run) { create(:pay_period, company: company) }
  let!(:period) { PayrollSubmissionPeriod.create!(company: company, pay_period: run, source: "pay_period", start_date: run.start_date, end_date: run.end_date) }
  let!(:alex) { create(:employee, company: company, first_name: "Alex", last_name: "Sample", pay_rate: 20) }
  let!(:jobs) do
    { floor: create(:employee_wage_rate, employee: alex, label: "Floor", rate: 20, is_primary: true),
      cook: create(:employee_wage_rate, employee: alex, label: "Cook", rate: 25) }
  end
  let(:url) { "/api/v1/admin/pay_periods/#{run.id}" }
  let(:objects) { {} }
  attr_reader :model

  # Thousands of requests: writing the log takes a fifth of the time.
  around { |example| Rails.logger.silence(Logger::ERROR) { example.run } }

  before do
    entries = objects
    storage = Object.new.tap do |store|
      store.define_singleton_method(:upload) { |key, data, **| entries[key] = data.respond_to?(:read) ? File.binread(data.path) : data }
      store.define_singleton_method(:download_with_limit) { |key, max_bytes:| entries.fetch(key).byteslice(0, max_bytes) }
      store.define_singleton_method(:delete) { |key| entries.delete(key) }
    end
    allow(R2StorageService).to receive(:new).and_return(storage)
    allow(ClientDocumentScanner).to receive(:adapter).and_return(ClientDocumentScanner::Noop.new)
    config = create(:annual_tax_config, **AnnualTaxConfig::OFFICIAL_2026_PAYROLL_TAXES, tax_year: run.pay_date.year)
    create(:filing_status_config, annual_tax_config: config, filing_status: "single", standard_deduction: 8600)
    %w[PayrollImports PayrollIntakeImports PayrollItems PayPeriods Timecards].each do |name|
      stub_portal_user("Api::V1::Admin::#{name}Controller".constantize, staff, company)
    end
    CompanyWorkweek.create!(company: company, starts_on_weekday: run.start_date.wday, starts_at_minutes: 0, timezone: "Pacific/Guam",
      effective_on: run.start_date, source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: staff,
      confirmed_at: Time.current, notes: "Synthetic confirmed workweek")
    @files = 0
    @model = PaidTimeOffModel.start(worked, source_type)
    client(0)
    compare!([ :start ])
  end

  def paycheck
    run.payroll_items.reload.find_by!(employee: alex)
  end

  def send!(path, method: :post, **params)
    public_send(method, path.start_with?("/") ? path : "#{url}/#{path}", params: params, as: :json)
    response.parsed_body
  end

  def ok!
    raise "#{response.status} #{response.body}" unless response.status == 200

    response.parsed_body
  end

  # Answers the "which hours?" question, if the app asks it.
  def choosing(choice, path, method: :post, **params)
    body = send!(path, method: method, **params)
    token = body.dig("hours_source_conflict", "token") if response.status == 409
    body = send!(path, method: method, **params, hours_source_choices: { alex.id.to_s => { token: token, choice: choice } }) if token
    body
  end

  def newest_package
    last = PayrollIntakeSession.where(pay_period: run).order(:id).last
    last ? { supersedes_package_id: last.package_id, supersession_reason: "Corrected" } : {}
  end

  def answer(hours, file, extra: 0, **options)
    changes = []
    changes << { "kind" => "paid_leave", "employee_id" => alex.id, "hours" => hours.to_s } if hours.positive?
    if extra.positive?
      changes << { "kind" => "extra_hours", "employee_id" => alex.id, "employee_wage_rate_id" => jobs[:floor].id, "wage_rate" => "20",
        "hours" => extra.to_s, "regular_hours" => extra.to_s, "overtime_hours" => "0" }
    end
    submission = period.submissions.create!(company: company, revision: period.submissions.maximum(:revision).to_i + 1, submitted_by: staff,
      submitted_at: Time.current, content_fingerprint: SecureRandom.hex(32), request_fingerprint: SecureRandom.hex(32),
      change_rows: changes, no_changes: changes.empty?)
    bytes, role, name, mime = hours_file(file, **options)
    key = "synthetic/#{SecureRandom.uuid}/#{name}"
    objects[key] = bytes
    document = ClientDocument.create!(company: company, uploaded_by: staff, title: name, file_name: name, file_key: key, content_type: mime,
      file_size: bytes.bytesize, category: "payroll_source", visible_to_client: true, scan_status: ClientDocumentScanner.adapter.initial_status)
    submission.submission_documents.create!(company: company, client_document: document, role: role, position: 0,
      sha256: Digest::SHA256.hexdigest(bytes), file_name_snapshot: name, file_size_snapshot: bytes.bytesize)
    PayrollSubmissionPeriod.find(period.id).transition!("submit", actor: sender, submission: submission)
    submission
  end

  # The client sends hours and a file, and staff review both. extra: worked
  # hours the client added. left_out: the file leaves this person out.
  def client(hours, approve: nil, at: :floor, file: 0, keep: false, extra: 0, left_out: false)
    file = file_hours(file)
    send!("preview_import", submission_id: answer(hours, file, extra: extra, **(left_out ? { left_out: true } : {})).id, **newest_package)
    review = ok!
    prefill = review["client_change_prefill"]
    row = prefill["rows"].find { |change| change["kind"] == "paid_leave" }
    added = prefill["rows"].find { |change| change["kind"] == "extra_hours" }
    expect(added.present?).to eq(extra.positive?)
    expect(row.present?).to eq(hours.positive?)
    expect(row["error"].present?).to eq(model.refuses_answer?(file)), row["error"].to_s if row
    notice = prefill["changed_paid_leave"].map { |entry| entry.values_at("had_sent", "sends_now", "on_paycheck").map(&:to_i) }
    expect(notice).to eq(model.notice?(hours) ? [ [ model.sent, hours, model.pto ] ] : [])

    approve = nil if row.nil? || row["error"]
    change = row && { change_index: row["change_index"], preview_token: row["preview_token"], hours: (approve || hours).to_s, reason: "Checked",
      employee_wage_rate_id: jobs.fetch(at).id, **(approve ? {} : { decision: "decline" }) }
    params = { import_id: review["import_id"], rates_shown: review["rates_shown"], portal_source_id: review.dig("portal_source", "selection_id"), confirm_client_changes: true,
      reviewed_changes: [ change, added && { change_index: added["change_index"], preview_token: added["preview_token"], regular_hours: extra, overtime_hours: 0 } ].compact }
    params[:wage_rate_choices] = { alex.id.to_s => jobs[:floor].id } if source_type == "mosa_revel" && !left_out
    removes = model.owner == :client && approve.nil?
    removes_extra = model.extra.positive? && extra.zero?
    expect(prefill["earlier_paid_leave"].size).to eq(model.owner == :client ? 1 : 0)
    overwrites = review.dig("preview", "matched").any? { |matched| matched["overwrite_required"] }
    expect(overwrites).to eq(model.overwrites?(file)), "overwrite question: #{overwrites}"

    # Nothing changes until staff have answered what the review asks.
    if notice.any? || removes || removes_extra || overwrites
      send!("apply_import", **params)
      expect(response.status).to be_in([ 409, 422 ]), response.body
      compare!([ :unconfirmed ])
    end
    ids = [ alex.id ]
    apply = lambda do |choice|
      choosing(choice, "apply_import", **params, **(overwrites ? { force_overwrite: true, overwrite_employee_ids: ids } : {}),
        confirmed_paid_leave_removal_employee_ids: removes ? ids : [], confirmed_extra_hours_removal_employee_ids: removes_extra ? ids : [],
        confirmed_changed_paid_leave_employee_ids: notice.any? ? ids : [])
    end
    # Keeping the saved hours keeps the last file's paid time off with them, so
    # the client's can't go beside it.
    if approve && model.owner == :file && model.keeps?(keep, hours, source_type)
      apply.call("keep")
      expect(response.status).to eq(422), response.body
      compare!([ :kept_beside_file ])
      keep = false
    end
    apply.call(keep ? "keep" : "replace")
    ok!
    approved = approve && { hours: approve, job: at }
    @model = if left_out
      model.left_out(answer: hours, approve: approved)
    else
      model.import(file, hours: worked, source: source_type, keep: keep, answer: hours, approve: approved).with_extra(extra)
    end
  end

  def type(hours)
    entries = paycheck.wage_rate_hours
    floor = jobs[:floor].id
    entries.each { |entry| entry["pto_hours"] = entry["employee_wage_rate_id"] == floor ? hours : 0 }
    if entries.any? && entries.none? { |entry| entry["employee_wage_rate_id"] == floor }
      entries << job_row(:floor, pto_hours: hours)
    end
    save_item(entries.any? ? { wage_rate_hours: entries } : { pto_hours: hours })
    @model = model.type(hours)
  end

  def move
    item = paycheck
    entries = item.wage_rate_hours.presence || [ job_row(:floor, regular_hours: item.hours_worked, pto_hours: item.pto_hours) ]
    worked = entries.to_h { |entry| [ entry["employee_wage_rate_id"], entry["regular_hours"] ] }
    pto = entries.to_h { |entry| [ entry["employee_wage_rate_id"], entry["pto_hours"] ] }
    floor, cook = jobs.values_at(:floor, :cook).map(&:id)
    save_item({ wage_rate_hours: [ job_row(:floor, regular_hours: worked[cook].to_f, pto_hours: pto[floor].to_f),
      job_row(:cook, regular_hours: worked[floor].to_f, pto_hours: pto[cook].to_f) ] })
    @model = model.move_worked_hours
  end

  def job_row(name, **hours)
    job = jobs.fetch(name)
    { employee_wage_rate_id: job.id, label: job.label, rate: job.rate.to_f, regular_hours: 0, overtime_hours: 0, holiday_hours: 0, pto_hours: 0,
      is_primary: job.is_primary, active: true, **hours }.stringify_keys
  end

  def save_item(attributes)
    choosing("replace", "payroll_items/#{paycheck.id}", method: :patch, payroll_item: attributes, auto_calculate: true)
    ok!
  end

  def recalculate
    send!("run_payroll", employee_ids: [ alex.id ])
    ok!
    @model = model.recalculate
  end

  def timecard(keep: false)
    card = Timecard.create!(company: company, pay_period: run, employee_name: alex.full_name, ocr_status: "reviewed", reviewed_by_name: "Staff",
      reviewed_at: Time.current, period_start: run.start_date, period_end: run.end_date)
    PunchEntry.create!(timecard: card, card_day: 1, date: run.start_date, clock_in: "08:00", clock_out: "13:00", confidence: 0.95,
      review_state: "approved", reviewed_by_name: "Staff")
    params = { pay_period_id: run.id, employee_id: alex.id, wage_rate_id: jobs[:cook].id }
    choosing(keep ? "keep" : "replace", "/api/v1/admin/timecards/#{card.id}/apply_to_payroll", **params)
    ok!
    @model = model.timecard(keep: keep)
  end

  # :equal is the paycheck's own total, or 8 without one.
  def file_hours(file)
    file == :equal ? (model.pto.positive? ? model.pto : 8) : file
  end

  def compare!(step)
    item = paycheck
    leave = PayrollIntake::ClientPaidLeave
    jobs_now = item.wage_rate_hours
    worked_now = jobs_now.any? ? jobs_now.to_h { |entry| [ entry["label"].downcase.to_sym, entry["regular_hours"].to_i ] } : { floor: item.hours_worked.to_i }
    actual = { pto: item.pto_hours.to_f, owner: leave.owner(item)&.to_sym, sent: leave.sent(item)&.to_i, gross: item.gross_pay.to_f, worked: worked_now.select { |_, hours| hours.positive? } }
    expected = { pto: model.pto.to_f, owner: model.owner, sent: model.sent, gross: model.gross.to_f, worked: model.worked.select { |_, hours| hours.positive? } }
    @compared = @compared.to_i + 1
    expect(actual).to eq(expected), "#{step.first}\n  expected #{expected}\n       got #{actual}"
  end

  # True when the app and the model still agree after this step.
  def take(step)
    options = step.last.is_a?(Hash) ? step.last : {}
    public_send(step.first, *step.drop(1).reject { |part| part.is_a?(Hash) }, **options)
    compare!(step)
    @trail = @trail.to_a + [ step ]
  rescue RSpec::Expectations::ExpectationNotMetError, RuntimeError => e
    mismatches << "after #{(@trail.to_a + [ step ]).inspect}: #{e.message}"
    false
  end

  def mismatches
    @mismatches ||= []
  end

  # Runs the block and puts everything back.
  def undone
    before = @model
    trail = @trail.to_a
    ActiveRecord::Base.transaction(requires_new: true) do
      yield
      raise ActiveRecord::Rollback
    end
  ensure
    @model = before
    @trail = trail
  end

  # Everything a later step can read from the paycheck.
  def saved_state
    item = paycheck
    data = item.custom_columns_data.deep_dup
    data["paid_time_off"]&.except!("submission_id", "revision", "written_at")
    data["client_change_evidence"]&.slice!("kind", *data["client_change_evidence"].keys.grep(/\A(applied|baseline)_/))
    [ item.attributes.slice("hours_worked", "overtime_hours", "pto_hours", "pay_rate", "import_source", "hours_source_key"), data, @model.to_h ].hash
  end

  # A client's answer is two steps: the client sends it and staff review it.
  def size(step)
    step.first == :client ? 2 : 1
  end

  # Every order of up to `left` steps. An order that reaches a paycheck
  # already explored this far has nothing new after it.
  def explore(left, seen = {})
    return if left.zero? || seen.fetch(saved_state, 0) >= left

    seen[saved_state] = left
    steps.each do |step|
      next if size(step) > left

      undone { explore(left - size(step), seen) if take(step) }
    end
  end

  def sample(count, seed)
    random = Random.new(seed)
    count.times do
      undone do
        random.rand(6..8).times do
          take((steps + longer_steps).sample(random: random)) || break
        end
      end
    end
  end

  let(:worked) { 40 }
  let(:client_steps) do
    [ [ :client, 16, { approve: 16 } ], [ :client, 16, { approve: 8, at: :cook } ], [ :client, 16 ], [ :client, 8, { approve: 8 } ],
      [ :client, 0 ], [ :client, 0, { keep: true } ] ]
  end
  let(:staff_steps) { [ [ :type, 10 ], [ :type, 0 ], [ :timecard ], [ :timecard, { keep: true } ], [ :move ], [ :recalculate ] ] }

  # Longer orders that once broke a rule.
  let(:known_orders) do
    [ [ [ :client, 8, { approve: 8 } ], [ :type, 10 ], [ :client, 0 ], [ :client, 0 ] ],
      [ [ :client, 8, { approve: 8 } ], [ :move ], [ :client, 0, { keep: true } ], [ :timecard ], [ :client, 0 ], [ :upload, 0 ] ],
      [ [ :client, 16, { approve: 8, at: :cook } ], [ :type, 10 ], [ :client, 8 ] ],
      [ [ :client, 16, { approve: 8, at: :cook } ], [ :move ], [ :client, 8 ] ] ]
  end

  shared_examples "the rules in every order" do |up_to: 3|
    up_to = ENV.fetch("PTO_MODEL_STEPS", up_to).to_i

    it "agrees in every order of up to #{up_to} steps, and in longer random ones" do
      explore(up_to)
      known_orders.each { |order| undone { order.each { |step| take(step) || break } } }
      sample(ENV.fetch("PTO_MODEL_SAMPLE", 2).to_i, ENV.fetch("PTO_MODEL_SEED", 1).to_i)
      puts "Compared #{@compared} steps, #{mismatches.size} wrong" if ENV["PTO_MODEL_SAMPLE"]
      expect(mismatches.first(5).join("\n")).to eq("")
    end
  end

  context "with the Cornerstone hours workbook" do
    let(:source_type) { "cornerstone_workbook" }
    let(:settings) { {} }
    let(:steps) { client_steps + staff_steps + [ [ :upload, 0 ], [ :upload, :equal ], [ :upload, 5 ] ] }
    let(:known_orders) { super() + [ [ [ :type, 8 ], [ :client, 0, { file: :equal } ], [ :client, 16 ] ] ] }
    let(:longer_steps) do
      [ [ :client, 16, { approve: 16, keep: true } ], [ :client, 8, { approve: 8, at: :cook, keep: true } ], [ :client, 0, { file: :equal } ], [ :client, 0, { file: 5 } ],
        [ :client, 16, { file: 5 } ], [ :client, 8, { file: :equal, keep: true } ], [ :upload, 0, { keep: true } ], [ :upload, 5, { keep: true } ] ]
    end

    def hours_file(file)
      bytes = portal_hours_workbook(hours_csv(file), company: company, start_date: run.start_date, end_date: run.end_date, pay_date: run.pay_date)
      [ bytes, "payroll_workbook", "hours.xlsx", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet" ]
    end

    def hours_csv(file)
      columns = PayrollIntake::UniversalWorkbook::Template::COLUMNS
      row = { "Employee ID" => alex.id, "Employee" => alex.full_name, "Week 1 Hours" => 20, "Week 2 Hours" => 20, "PTO Hours" => (file if file.positive?),
        "Notes" => "File #{@files += 1}" }
      CSV.generate { |csv| csv << columns << columns.map { |column| row[column] } }
    end

    # Staff's own upload, with no client answer.
    def upload(file, keep: false)
      file = file_hours(file)
      post "#{url}/payroll_intake_imports/preview", params: { source_type: source_type,
        files: [ portal_upload("staff.csv", hours_csv(file), "text/csv") ], **newest_package }
      session = ok!.fetch("import")
      path = "payroll_intake_imports/#{session["id"]}/apply"
      params = { rows: [ { id: session["rows"].sole["id"], disposition: "included" } ] }
      if model.overwrites?(file)
        send!(path, **params)
        expect(response.status).to eq(422), response.body
        compare!([ :unconfirmed ])
      end
      choosing(keep ? "keep" : "replace", path, **params, force_overwrite: model.overwrites?(file))
      if model.refuses_file?(file, keep: keep, source: source_type)
        expect(response.status).to eq(422), response.body
      else
        ok!
      end
      @model = model.import(file, hours: worked, source: source_type, keep: keep)
    end

    include_examples "the rules in every order"
  end

  # Nothing in this client's files can hold paid time off.
  context "with the hours report" do
    let(:source_type) { "mosa_revel" }
    let(:settings) { { "mosa_revel" => { "required_sources" => [ "revel_hours" ] } } }
    let(:steps) { client_steps + staff_steps + [ [ :upload, 0 ] ] }
    let(:longer_steps) { [ [ :client, 16, { approve: 16, keep: true } ], [ :client, 8, { approve: 8, at: :cook, keep: true } ], [ :client, 16, { keep: true } ] ] }

    def hours_file(_file, left_out: false)
      row = { name: left_out ? "Sample, Blair" : "Sample, Alex", regular_hours: worked, overtime_hours: 0, regular_pay: @files += 1 }
      bytes = File.binread(build_revel_pdf([ row ], period_start: run.start_date, period_end: run.end_date))
      [ bytes, "revel_payroll", "revel.pdf", "application/pdf" ]
    end

    # Staff's own upload, with no client answer.
    def upload(file)
      post "#{url}/preview_import", params: { pdf_file: portal_upload("revel.pdf", hours_file(file).first, "application/pdf"), **newest_package }
      review = ok!
      overwrites = review.dig("preview", "matched").any? { |matched| matched["overwrite_required"] }
      expect(overwrites).to eq(model.overwrites?(file)), "overwrite question: #{overwrites}"
      choosing("replace", "apply_import", import_id: review["import_id"], rates_shown: review["rates_shown"], wage_rate_choices: { alex.id.to_s => jobs[:floor].id },
        **(overwrites ? { force_overwrite: true, overwrite_employee_ids: [ alex.id ] } : {}))
      ok!
      @model = model.import(file, hours: worked, source: source_type)
    end

    include_examples "the rules in every order"

    # The client's extra worked hours go on and come off beside paid time off.
    context "when the client adds worked hours" do
      let!(:blair) { create(:employee, company: company, first_name: "Blair", last_name: "Sample", pay_rate: 20) }
      let(:worked) { 36 }
      let(:steps) do
        [ [ :client, 0, { extra: 2 } ], [ :client, 0, { left_out: true } ], [ :client, 0 ], [ :type, 4 ], [ :type, 0 ] ]
      end
      let(:longer_steps) do
        [ [ :client, 8, { approve: 8, extra: 2 } ], [ :client, 8, { approve: 8, at: :cook, left_out: true } ], [ :client, 0, { left_out: true } ], [ :recalculate ] ]
      end
      let(:known_orders) { [] }

      # Five steps reach: typed, sent, then withdrawn.
      include_examples "the rules in every order", up_to: 5
    end
  end
end
