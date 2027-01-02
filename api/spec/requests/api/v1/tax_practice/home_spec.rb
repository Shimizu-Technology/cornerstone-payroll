# frozen_string_literal: true

require "rails_helper"

# p2.85: Tax Home in one read: what the signed-in person should open next
# (TaxReturns::NextUp), the counts on its line and their tasks for today.
RSpec.describe "Api::V1::TaxPractice::Home", type: :request do
  let(:organization) { create(:organization) }
  let!(:preparer) { tax_staff("Joel Ada") }
  let!(:reviewer) { tax_staff("Tina Flores") }
  let!(:admin) { tax_staff("Lani Cabrera", tax_role: "admin") }
  let(:home_path) { "/api/v1/tax_practice/home" }
  let(:returns_path) { "/api/v1/tax_practice/returns" }
  let!(:stages) { as_tax_staff(organization) { TaxWorkflowStage.seed_defaults!(organization).index_by(&:platform_default_key) } }
  let!(:mina) { client!(first_name: "Mina", last_name: "Toves", phone: "671-555-0142") }
  let(:today) { TaxReturnListQuery.guam_today }

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    tax_workspace_on!(organization)
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def tax_staff(name, org: organization, tax_role: "employee")
    user = create(:user, organization: org, company: nil, role: :tax_only, name: name, clerk_id: "user_home_#{name.parameterize(separator: '_')}")
    tax_grant!(user, org, tax_role: tax_role)
    user
  end

  def client!(org = organization, **attributes)
    as_tax_staff(org) { TaxClient.create!({ organization: org, first_name: "Sam", last_name: "Sample" }.merge(attributes)) }
  end

  # key: a seeded stage's key, a stage, or nil for a return in no stage.
  def return!(key = nil, client: mina, **attributes)
    @years = @years.to_i + 1
    stage = key.is_a?(String) ? stages.fetch(key) : key
    as_tax_staff(organization) do
      TaxReturn.create!({ organization: organization, tax_client: client, tax_year: 2031 - @years, stage: stage }.merge(attributes))
    end
  end

  def letter!(key = "intake_received", **attributes)
    return!(key, return_type: "notice", jurisdiction: "federal", form_type: "Notice", notice_number: "CP#{2000 + @years.to_i}", **attributes)
  end

  def ask!(tax_return, label = "W-2")
    as_tax_staff(organization) do
      TaxDocumentRequest.create!(organization: organization, tax_client: tax_return.tax_client, tax_return: tax_return, label: label,
        asked_at: Time.current)
    end
  end

  def paper!(tax_return, source: "portal", status: "pending", at: 1.minute.from_now)
    key = TaxDocumentStorage.key_for(TaxDocumentStorage::QUARANTINE_PREFIX, organization_id: organization.id, tax_return_id: tax_return.id,
      filename: "w2.pdf")
    document = as_tax_staff(organization) do
      TaxReturnDocument.create!(organization: organization, tax_return: tax_return, tax_client_id: tax_return.tax_client_id, category: "w2",
        filename: "w2.pdf", content_type: "application/pdf", byte_size: 10, checksum_sha256: "a" * 64, scan_status: "pending",
        upload_source: source, quarantine_key: key)
    end
    TenantScope.as_tax_system(reason: "Settle a spec document", actor: "spec") do
      TaxReturnDocument.where(id: document.id).update_all(created_at: at, scan_status: status)
    end
    document
  end

  def task!(title, person: preparer, **attributes)
    as_tax_staff(organization) do
      PracticeDailyTask.create!({ organization: organization, task_date: PayrollBusinessClock.today, title: title, assigned_to: person }.merge(attributes))
    end
  end

  def get_json(path, user, **params)
    get path, headers: tax_sign_in(user), params: params
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def home(user = preparer, **params)
    get_json(home_path, user, **params)
  end

  # Everything that waits on a person, in order, read a page of four at a time
  # by skipping the ones already seen, as the page does.
  def waiting(user = preparer)
    seen = []
    loop do
      next_up = home(user, skip: seen.map { |item| item.dig("return", "id") }.join(",")).fetch("next_up")
      expect(next_up.fetch("skipped")).to eq(seen.size)
      if next_up.fetch("items").empty?
        expect(next_up.fetch("total")).to eq(seen.size)
        return seen
      end
      seen += next_up.fetch("items")
    end
  end

  def order(user = preparer)
    waiting(user).map { |item| [ item.dig("return", "id"), item.fetch("reason") ] }
  end

  describe "your next one" do
    it "puts near letters first, then new papers, late returns, reviews and the rest by due date" do
      own_undated = return!("in_preparation", assigned_to: preparer)
      own_later = return!("in_preparation", assigned_to: preparer, due_on: today + 30)
      own_sooner = return!("intake_received", assigned_to: preparer, due_on: today + 5)
      to_review = return!("in_review", assigned_to: reviewer, reviewed_by: preparer, due_on: today + 1)
      late = return!("in_preparation", assigned_to: preparer, due_on: today - 3)
      later = return!("in_preparation", assigned_to: preparer, due_on: today - 20)
      fresh = return!("documents_pending", assigned_to: preparer, due_on: today + 60)
      paper!(fresh)
      letter_soon = letter!(assigned_to: preparer, due_on: today + 7)
      letter_overdue = letter!(assigned_to: preparer, due_on: today - 1)
      letter_far = letter!(assigned_to: preparer, due_on: today + 8)

      expect(order).to eq([
        [ letter_overdue.id, "letter" ], [ letter_soon.id, "letter" ], [ fresh.id, "new_paper" ], [ later.id, "late" ], [ late.id, "late" ],
        [ to_review.id, "review" ], [ own_sooner.id, "own" ], [ letter_far.id, "own" ], [ own_later.id, "own" ], [ own_undated.id, "own" ]
      ])
      first = home.dig("next_up", "items", 0, "return")
      expect(first.fetch("next_step")).to include("text" => "Answer the letter", "waiting_on" => "us")
      expect(first).to include("client_display_name" => "Toves, Mina", "return_type" => "notice")
    end

    it "names a letter by its subject and agency, never by the code older ones carry" do
      letter!(assigned_to: preparer, due_on: today + 1, form_type: "Missing W-2 · #{'0a' * 16}", letter_agency: "irs")
      letter!(assigned_to: preparer, due_on: today + 2, letter_subject: "Proposed changes", letter_agency: "guam_drt")
      expect(waiting.map { |item| item.fetch("return").values_at("form_type", "agency_name") }).to eq([ [ "Missing W-2", "IRS" ], [ "Proposed changes", "DRT" ] ])
    end

    it "leaves out what waits for the client or somebody else, unless it is late or a paper came in" do
      waiting_papers = return!("documents_pending", assigned_to: preparer, due_on: today + 20)
      ask!(waiting_papers)
      return!("in_review", assigned_to: preparer, reviewed_by: reviewer, due_on: today - 2)
      return!("in_preparation", assigned_to: reviewer, due_on: today - 2)
      return!("in_preparation", due_on: today - 2)
      expect(order).to eq([])

      late = return!("documents_pending", assigned_to: preparer, due_on: today - 1)
      ask!(late)
      expect(order).to eq([ [ late.id, "late" ] ])
      paper!(waiting_papers)
      expect(order).to eq([ [ waiting_papers.id, "new_paper" ], [ late.id, "late" ] ])
      expect(waiting.pluck("new_paper")).to eq([ true, false ])
    end

    it "calls a paper new only when the client sent it, it's safe so far, and nobody has touched the return since" do
      papers = {
        staff: { source: "staff" }, infected: { status: "infected" }, refused: { status: "error" }, old: { at: 8.days.ago }
      }.transform_values do |attributes|
        return!("in_preparation", assigned_to: preparer).tap { |tax_return| paper!(tax_return, **attributes) }
      end
      deleted = return!("in_preparation", assigned_to: preparer)
      gone = paper!(deleted)
      as_tax_staff(organization) { TaxReturnDocument.find(gone.id).update!(deleted_at: Time.current, deleted_by: preparer) }
      moved = return!("documents_pending", assigned_to: preparer)
      paper!(moved, at: 2.minutes.ago)
      as_tax_staff(organization) { moved.update!(stage: stages.fetch("in_preparation")) }
      touched = return!("in_preparation", assigned_to: preparer)
      paper!(touched, at: 2.minutes.ago)
      as_tax_staff(organization) { TaxReturnWorkflowEvent.record!(touched, preparer, "assigned", "Assigned to Joel Ada") }
      expect(waiting.size).to eq(papers.size + 3)
      expect(waiting.pluck("reason", "new_paper").uniq).to eq([ [ "own", false ] ])

      # Near the top of the letters it stays a letter, and says so too.
      letter = letter!(assigned_to: preparer, due_on: today)
      paper!(letter)
      expect(waiting.first).to include("reason" => "letter", "new_paper" => true)
    end

    it "gives a reviewer what they can approve, and an admin what nobody else will" do
      theirs = return!("in_review", assigned_to: preparer, reviewed_by: reviewer, due_on: today + 9)
      nobodys = return!("in_review", assigned_to: preparer, due_on: today + 3)
      letter = letter!("in_review", assigned_to: preparer, reviewed_by: reviewer, due_on: today + 40)
      expect(order(reviewer)).to eq([ [ theirs.id, "review" ], [ letter.id, "review" ] ])
      expect(order(admin)).to eq([ [ nobodys.id, "review" ] ])
      expect(order(preparer)).to eq([ [ letter.id, "own" ] ])
      expect(home(reviewer).dig("counts", "waiting_for_my_review")).to eq(2)

      # Late or not, the reviewer's comes as a review, and one that is their
      # own work to have someone else check isn't theirs.
      as_tax_staff(organization) { theirs.reload.update!(due_on: today - 4) }
      own_work = return!("in_review", assigned_to: reviewer, reviewed_by: reviewer, due_on: today - 9)
      expect(order(reviewer).map(&:first)).to eq([ theirs.id, letter.id ])
      as_tax_staff(organization) { own_work.reload.update!(assigned_to: preparer) }
      expect(order(reviewer).map(&:first)).to eq([ theirs.id, letter.id ])
    end

    it "gives a reviewer only what needs a review, not everything in the review stage" do
      answered = letter!("in_review", assigned_to: preparer, reviewed_by: reviewer, filing_status: "accepted", signature_status: "waived")
      # An old return from before the rule, in the firm's own "In review" stage. Only the import can set the mark.
      second_look = as_tax_staff(organization) do
        stages.fetch("in_review").update!(name: "Checking")
        TaxWorkflowStage.create!(organization: organization, name: "In review", slug: "second_look", position: stages.fetch("in_review").position + 1,
          requires_review_before_entry: true, color: "#0f766e")
      end
      exempt = TaxReturn.new(organization: organization, tax_client: mina, tax_year: 2019, stage: second_look, received_at: Time.current,
        assigned_to: preparer, reviewed_by: reviewer, signature_status: "waived", legacy_source_id: "701", review_rule_exempt: true)
      TenantScope.as_tax_system(reason: "Import a historical Tax return in the spec", actor: "spec") do
        TaxReturn.connection.execute("SET LOCAL app.tax_return_history_import = 'on'")
        exempt.save!(validate: false)
        TaxReturn.connection.execute("SET LOCAL app.tax_return_history_import = ''")
      end
      rejected = letter!("in_review", assigned_to: preparer, reviewed_by: reviewer, filing_status: "rejected", signature_status: "waived")
      sent_back = return!("in_review", assigned_to: preparer, reviewed_by: reviewer)
      as_tax_staff(organization) { TaxReturnWorkflowEvent.record!(sent_back, reviewer, "sent_back", "Sent back: Check the year") }
      sent_back_letter = letter!("in_review", assigned_to: preparer, reviewed_by: reviewer)
      as_tax_staff(organization) { TaxReturnWorkflowEvent.record!(sent_back_letter, reviewer, "sent_back", "Sent back: Wrong form") }
      to_review = return!("in_review", assigned_to: preparer, reviewed_by: reviewer)
      to_check = letter!("in_review", assigned_to: preparer, reviewed_by: reviewer)

      expect(order(reviewer)).to eq([ [ to_review.id, "review" ], [ to_check.id, "review" ] ])
      # They're still the preparer's to finish.
      keys = waiting.to_h { |item| [ item.dig("return", "id"), item.dig("return", "next_step", "key") ] }
      expect(keys).to eq(answered.id => "letter_close", exempt.id => "file", rejected.id => "fix_filing", sent_back.id => "fix",
        sent_back_letter.id => "fix", to_check.id => "letter")
    end

    it "shows a near letter nobody has to everyone, and to one person once somebody takes it" do
      letter = letter!(due_on: today + 2)
      letter!(due_on: today + 30)
      [ preparer, reviewer, admin ].each { |person| expect(order(person)).to eq([ [ letter.id, "letter" ] ]) }
      as_tax_staff(organization) { letter.reload.update!(assigned_to: reviewer) }
      expect([ preparer, reviewer, admin ].map { |person| order(person).size }).to eq([ 0, 1, 0 ])
    end

    it "skips the ones put off, and says how many wait" do
      returns = Array.new(6) { |index| return!("in_preparation", assigned_to: preparer, due_on: today + index) }
      next_up = home.fetch("next_up")
      expect(next_up.fetch("items").map { |item| item.dig("return", "id") }).to eq(returns.first(4).map(&:id))
      expect(next_up).to include("total" => 6, "skipped" => 0)

      next_up = home(skip: [ returns[0], returns[2] ].map(&:id).join(",")).fetch("next_up")
      expect(next_up.fetch("items").map { |item| item.dig("return", "id") }).to eq(returns.values_at(1, 3, 4, 5).map(&:id))
      expect(next_up).to include("total" => 6, "skipped" => 2)
      # Someone else's list doesn't know about it.
      expect(home(reviewer, skip: returns.first.id.to_s).fetch("next_up")).to include("total" => 0, "skipped" => 0)

      [ "abc", "1,,2", "0", (1..201).to_a.join(",") ].each do |skip|
        get home_path, headers: tax_sign_in(preparer), params: { skip: skip }
        expect(response).to have_http_status(:unprocessable_content), skip.first(20)
        expect(response.parsed_body).to include("code" => "invalid_filter")
      end
    end
  end

  describe "the line of counts" do
    # Each count and the filters of the Returns list it opens, as the page links them.
    def lists(user)
      { "late" => { due: "late", state: "open" }, "waiting_for_my_review" => { review: "me", state: "open" },
        "mine" => { assigned_to_id: user.id, state: "open" }, "due_soon" => { due: "week", state: "open" },
        "due_thirty_days" => { due: "month", state: "open" },
        "nobody" => { assigned_to_id: "none", state: "open" }, "unpaid" => { balance: "unpaid", state: "all" }, "open" => { state: "open" }, "total" => { state: "all" } }
    end

    def expect_counts_to_match(user)
      body = home(user)
      lists(user).each do |name, filters|
        expect(body.fetch("counts").fetch(name)).to eq(get_json(returns_path, user, **filters).dig("meta", "total")), name
      end
      body.fetch("stages").each do |row|
        total = get_json(returns_path, user, state: "open", tax_workflow_stage_id: row.fetch("stage_id")).dig("meta", "total")
        expect(row.fetch("count")).to eq(total), row.fetch("name")
      end
      body
    end

    def fill!
      return!("in_preparation", assigned_to: preparer, due_on: today - 1, base_fee_cents: 10_000)
      return!("in_review", assigned_to: preparer, reviewed_by: reviewer, due_on: today + 2)
      return!("in_review", assigned_to: preparer, reviewed_by: reviewer)
      3.times { letter!("ready_to_sign", due_on: today + 7) }
      2.times { letter!("filing", signature_status: "waived") }
      letter!("ready_for_pickup", signature_status: "waived", due_on: today + 20)
      letter!(stages.values.find(&:is_terminal), due_on: today - 50, base_fee_cents: 5_000, signature_status: "waived")
    end

    it "always equals the list it opens" do
      fill!
      [ preparer, reviewer, admin ].each { |user| expect_counts_to_match(user) }
      body = home(reviewer)
      expect(body.fetch("counts")).to include("late" => 1, "waiting_for_my_review" => 2, "mine" => 0, "due_soon" => 4, "due_thirty_days" => 5)
      expect(body.fetch("stages").map { |row| row.values_at("kind", "count") }).to eq([ [ "sign", 3 ], [ "file", 2 ], [ "pickup", 1 ] ])
    end

    it "goes by what a stage is: renamed, added and turned off" do
      fill!
      extra = as_tax_staff(organization) do
        stages.fetch("ready_to_sign").update!(name: "Waiting on a pen")
        stages.fetch("filing").update!(is_active: false)
        TaxWorkflowStage.create!(organization: organization, name: "At the front desk", position: stages.fetch("ready_to_sign").position + 1,
          portal_action_kind: "ready_for_pickup", color: "#0f766e")
      end
      letter!(extra)
      body = expect_counts_to_match(preparer)
      expect(body.fetch("stages").map { |row| row.values_at("name", "kind", "count") }).to contain_exactly(
        [ "Waiting on a pen", "sign", 3 ], [ "At the front desk", "pickup", 1 ], [ stages.fetch("ready_for_pickup").name, "pickup", 1 ]
      )
    end

    it "says plainly when a firm has nothing yet" do
      body = home
      expect(body.fetch("counts").values).to all(eq(0))
      expect(body.fetch("next_up")).to eq("total" => 0, "skipped" => 0, "items" => [])
      expect(body.fetch("tasks")).to eq([])
      expect(body.fetch("today")).to eq(today.iso8601)
    end
  end

  it "keeps what's still to do when there are more tasks than fit, in the board's order, and says how many there are" do
    stub_const("Api::V1::TaxPractice::HomeController::MAX_TASKS", 3)
    task!("Done one", position: 1, status: "completed")
    task!("To do one", position: 2)
    expect(home.fetch("task_total")).to eq(2)
    task!("Done two", position: 3, status: "completed")
    task!("Done three", position: 4, status: "completed")
    task!("To do two", position: 5)
    body = home
    expect(body.fetch("tasks").pluck("title")).to eq([ "Done one", "To do one", "To do two" ])
    expect(body.fetch("task_total")).to eq(5)
  end

  it "lists this person's tasks for today, done ones too, in the board's order" do
    task!("Second", position: 2)
    task!("First", position: 1, status: "completed", tax_client: mina)
    task!("Somebody else's", person: reviewer)
    task!("Nobody's", person: nil)
    task!("Yesterday's", task_date: PayrollBusinessClock.today - 1)
    expect(home.fetch("tasks").map { |task| task.values_at("title", "done", "tax_client_name") })
      .to eq([ [ "First", true, "Toves, Mina" ], [ "Second", false, nil ] ])
  end

  it "records each read, and says when the page only refreshed itself" do
    home
    home(refresh: true)
    get_json(returns_path, preparer, refresh: true)
    get_json(returns_path, preparer)
    entries = tax_audit_entries.last(4)
    expect(entries.map(&:event_category).uniq).to eq([ "read" ])
    expect(entries.map(&:action)).to eq(%w[home#show home#show tax_returns#index tax_returns#index].map { |action| "api/v1/tax_practice/#{action}" })
    expect(entries.map { |entry| entry.metadata["refresh"] }).to eq([ nil, true, true, nil ])
  end

  describe "the search on Home" do
    def found(query, user = preparer, **params)
      get_json("/api/v1/tax_practice/clients", user, q: query, archived: "all", with_open_return: true, **params).fetch("clients")
    end

    it "gives each client the open return to work on and what it needs next" do
      later = return!("in_preparation", due_on: today + 20, assigned_to: preparer)
      first = return!("documents_pending", due_on: today + 2, assigned_to: preparer)
      ask!(first, "Photo ID")
      return!(nil)
      newcomer = client!(first_name: "Ben", last_name: "Toves")

      by_id = found("toves").index_by { |client| client.fetch("id") }
      expect(by_id.fetch(mina.id)).to include("open_return_count" => 3)
      expect(by_id.fetch(mina.id).fetch("open_return")).to include("id" => first.id)
      expect(by_id.dig(mina.id, "open_return", "next_step")).to include("text" => "Waiting for Photo ID", "waiting_on" => "client")
      expect(by_id.fetch(newcomer.id)).to include("open_return_count" => 0, "open_return" => nil)
      expect(found("Toves, Mina").pluck("id")).to eq([ mina.id ])
      expect(found("0142").pluck("id")).to eq([ mina.id ])
      expect(later.id).not_to eq(first.id)

      # A list that didn't ask for it stays as it was.
      plain = get_json("/api/v1/tax_practice/clients", preparer, q: "0142").fetch("clients").sole
      expect(plain.keys).not_to include("open_return", "open_return_count")
    end
  end

  describe "how many times it asks the database" do
    # Cached ones count too: whether two reads of the same stages share the
    # query cache depends on the order the rows came in, not on how many there are.
    def queries
      seen = 0
      counter = ->(*, payload) { seen += 1 unless %w[SCHEMA TRANSACTION].include?(payload[:name]) }
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { yield }
      seen
    end

    def seed!(count, from)
      now = Time.current
      first = as_tax_staff(organization) do
        clients = TaxClient.insert_all!(Array.new(count) do |index|
          { organization_id: organization.id, client_type: "individual", first_name: "Seed", last_name: "Client #{from + index}", created_at: now, updated_at: now }
        end, returning: %w[id]).rows.flatten
        keys = %w[intake_received documents_pending in_preparation in_review]
        made = TaxReturn.insert_all!(clients.each_with_index.map do |id, index|
          { organization_id: organization.id, tax_client_id: id, tax_year: 2026, return_type: "individual", form_type: "1040", due_on: today + (index % 40) - 20,
            tax_workflow_stage_id: stages.fetch(keys[index % 4]).id, assigned_to_id: preparer.id, reviewed_by_id: (reviewer.id if index.even?),
            base_fee_cents: 10_000, received_at: now, created_at: now, updated_at: now }
        end, returning: %w[id tax_client_id]).rows
        TaxReturn.find(made.first.first)
      end
      paper!(first) if from.zero?
    end

    # Nothing to look up means nothing is asked about it.
    it "stops early when nobody matches and when nothing waits on this person" do
      asked = []
      listener = ->(*, payload) { asked << payload[:sql] }
      ActiveSupport::Notifications.subscribed(listener, "sql.active_record") do
        home
        get_json("/api/v1/tax_practice/clients", preparer, q: "nobody at all", with_open_return: true)
      end
      expect(asked.grep(/FROM "(tax_document_requests|tax_return_documents|tax_return_workflow_events)"|DISTINCT ON/)).to eq([])
    end

    it "asks the same number of times for 50 returns as for 1,000" do
      stub_const("RlsDatabase::ISOLATED_RUNTIME_TTL", 1.hour)
      seed!(50, 0)
      headers = tax_sign_in(preparer)
      home = -> { queries { get home_path, headers: headers } }
      search = ->(per_page) { queries { get "/api/v1/tax_practice/clients", headers: headers, params: { q: "Seed", with_open_return: true, per_page: per_page } } }
      home.call
      few = [ home.call, search.call(5) ]
      seed!(950, 50)
      many = [ home.call, search.call(100) ]
      expect(response.parsed_body.fetch("clients").pluck("open_return")).to all(be_present)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      get home_path, headers: headers
      took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      expect(response.parsed_body.dig("counts", "mine")).to eq(1_000)
      expect(response.parsed_body.dig("next_up", "total")).to be > 700
      expect(many).to eq(few)
      expect(many).to all(be <= 30)
      puts "Tax Home with 1,000 returns on one person: #{(took * 1000).round} ms, queries #{many}" if ENV["SHOW_TIMES"]
    end
  end

  # The five access tests, on Home and on what Home's search adds.
  describe "who can read it" do
    let!(:tax_return) { return!("in_preparation", assigned_to: preparer, due_on: today - 1) }
    let(:paths) { [ home_path, "/api/v1/tax_practice/clients?q=Toves&with_open_return=true" ] }

    before { task!("Call the front desk") }

    def refused(user)
      headers = user ? tax_sign_in(user) : {}
      paths.map do |path|
        get path, headers: headers
        expect(response.body).not_to include("next_up", "next_step", "Toves", "front desk")
        [ response.status, response.parsed_body["code"] ]
      end
    end

    it "shows another firm's Tax staff nothing of ours, even when they skip or name our return" do
      other_org = create(:organization)
      tax_workspace_on!(other_org)
      outsider = tax_staff("Other Firm", org: other_org, tax_role: "admin")
      body = home(outsider, skip: tax_return.id.to_s)
      expect(body.fetch("counts").values).to all(eq(0))
      expect(body.fetch("next_up")).to eq("total" => 0, "skipped" => 0, "items" => [])
      expect(body.values_at("stages", "tasks")).to eq([ [], [] ])
      expect(get_json("/api/v1/tax_practice/clients", outsider, q: "Toves", with_open_return: true).fetch("clients")).to eq([])
      get home_path, headers: tax_sign_in(outsider).merge("X-Organization-Id" => organization.id.to_s)
      expect(response).to have_http_status(:forbidden)
    end

    it "refuses Payroll staff without a grant, a revoked grant, a client and a signed-out visitor" do
      payroll = create(:user, organization: organization, company: create(:company, organization: organization), role: :admin, clerk_id: "user_home_payroll")
      expect(refused(payroll)).to all(eq([ 403, "tax_grant_required" ]))

      leaver = tax_staff("Left Already")
      TenantScope.as_system(reason: "Spec revoke") do
        TaxStaffAccessGrant.find_by!(user: leaver).update!(status: "revoked", revoked_at: Time.current, revocation_reason: "Spec")
      end
      expect(refused(leaver)).to all(eq([ 403, "tax_grant_required" ]))

      client = create(:user, organization: organization, company: nil, role: :tax_client, clerk_id: "user_home_client")
      expect(refused(client).map(&:first)).to all(eq(403))
      expect(refused(nil).map(&:first)).to all(eq(401))
    end
  end
end
