# frozen_string_literal: true

require "rails_helper"

# p2.86b: the Returns list as a board (TaxReturns::Board), one lane per open
# stage, in one read.
RSpec.describe "Api::V1::TaxPractice::TaxReturns board", type: :request do
  let(:organization) { create(:organization) }
  let!(:preparer) { tax_staff("Joel Ada") }
  let!(:reviewer) { tax_staff("Tina Flores") }
  let(:board_path) { "/api/v1/tax_practice/returns/board" }
  let(:returns_path) { "/api/v1/tax_practice/returns" }
  let!(:stages) { as_tax_staff(organization) { TaxWorkflowStage.seed_defaults!(organization).index_by(&:platform_default_key) } }
  let!(:mina) { client!(first_name: "Mina", last_name: "Toves", phone: "671-555-0142") }
  let(:today) { TaxReturnListQuery.guam_today }

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    tax_workspace_on!(organization)
    # Returns go where a test puts them; the review rule has its own specs.
    as_tax_staff(organization) { stages.each_value { |stage| stage.update!(requires_review_before_entry: false) } }
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def tax_staff(name, org: organization, tax_role: "employee")
    user = create(:user, organization: org, company: nil, role: :tax_only, name: name, clerk_id: "user_board_#{name.parameterize(separator: '_')}")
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

  def paper!(tax_return, at: 1.minute.from_now, status: "pending", source: "portal")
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
  end

  def get_json(path, user = preparer, **params)
    get path, headers: tax_sign_in(user), params: params
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def board(user = preparer, **params)
    get_json(board_path, user, **params)
  end

  def lanes(user = preparer, **params)
    board(user, **params).fetch("lanes")
  end

  def lane(name, user = preparer, **params)
    lanes(user, **params).find { |row| row["name"] == name }
  end

  def ids(row)
    row.fetch("returns").pluck("id")
  end

  describe "the lanes" do
    it "are the firm's open stages in its own order, named and colored its way, with finished ones left out" do
      extra = as_tax_staff(organization) do
        stages.fetch("intake_received").update!(name: "Just in", color: "#112233")
        stages.fetch("in_preparation").update!(position: 900)
        TaxWorkflowStage.create!(organization: organization, name: "Waiting on the IRS", slug: "waiting_on_irs", position: 950, color: "#0f766e")
      end
      return!("complete", signature_status: "signed")
      return!(extra)
      rows = lanes
      expect(rows.pluck("name")).to eq([ "Just in", "Documents Pending", "In Review", "Ready to Sign", "Filing", "Ready for Pickup",
        "In Preparation", "Waiting on the IRS" ])
      expect(rows.first).to include("color" => "#112233", "is_active" => true, "total" => 0, "returns" => [])
      expect(rows.last).to include("stage_id" => extra.id, "total" => 1)
    end

    it "give returns with no stage, and a stage that was turned off, a lane only while there are any" do
      expect(lanes.pluck("stage_id")).not_to include(nil)
      none = return!
      left = return!("filing", signature_status: "signed")
      as_tax_staff(organization) { stages.fetch("filing").update!(is_active: false) }
      rows = lanes
      expect(rows.first).to include("stage_id" => nil, "name" => nil, "total" => 1)
      expect(ids(rows.first)).to eq([ none.id ])
      expect(rows.find { |row| row["name"] == "Filing" }).to include("is_active" => false, "total" => 1)
      expect(ids(rows.find { |row| row["name"] == "Filing" })).to eq([ left.id ])
      expect(lanes(tax_year: 1999).pluck("name")).to eq([ "Intake Received", "Documents Pending", "In Preparation", "In Review", "Ready to Sign",
        "Ready for Pickup" ])
    end

    it "put new papers first, then late ones, then mine, then by due date" do
      undated = return!("in_preparation")
      later = return!("in_preparation", due_on: today + 30)
      sooner = return!("in_preparation", due_on: today + 5, assigned_to: reviewer)
      mine = return!("in_preparation", due_on: today + 60, assigned_to: preparer)
      late = return!("in_preparation", due_on: today - 2)
      late_mine = return!("in_preparation", due_on: today - 1, assigned_to: preparer)
      paper = return!("in_preparation", due_on: today + 90)
      paper!(paper)
      row = lane("In Preparation")
      expect(ids(row)).to eq([ paper, late_mine, late, mine, sooner, later, undated ].map(&:id))
      expect(row.fetch("returns").pluck("new_paper")).to eq([ true ] + [ false ] * 6)
      expect(row.fetch("returns").pluck("late")).to eq([ false, true, true ] + [ false ] * 4)
      # A return somebody just moved shows at the top of its lane, for them.
      expect(ids(lane("In Preparation", first: later.id)).first(2)).to eq([ later.id, paper.id ])
    end

    it "treat no due date as not late, and nobody assigned as not mine, without putting either last for it" do
      theirs = return!("in_preparation", due_on: today + 365, assigned_to: reviewer)
      undated = return!("in_preparation", assigned_to: preparer)
      nobodys = return!("in_preparation", due_on: today + 1)
      theirs_undated = return!("in_preparation", assigned_to: reviewer)
      expect(ids(lane("In Preparation"))).to eq([ undated, nobodys, theirs, theirs_undated ].map(&:id))
    end

    it "say how many wait on the person looking: theirs to do, or theirs to review" do
      return!("in_preparation", assigned_to: preparer)
      return!("in_preparation", assigned_to: reviewer)
      return!("in_review", assigned_to: preparer, reviewed_by: reviewer)
      return!(nil, assigned_to: preparer)
      mine = ->(user) { lanes(user).to_h { |row| [ row["name"], row["waiting_on_me"] ] }.select { |_name, count| count.positive? } }
      expect(mine.call(preparer)).to eq(nil => 1, "In Preparation" => 1)
      expect(mine.call(reviewer)).to eq("In Preparation" => 1, "In Review" => 1)
    end

    it "count a letter with a reviewer as its preparer's too, since it's still theirs to answer" do
      return!("in_review", assigned_to: preparer, reviewed_by: reviewer)
      return!("in_review", assigned_to: preparer, reviewed_by: reviewer, return_type: "notice", form_type: "CP2000")
      expect(lane("In Review", preparer)).to include("waiting_on_me" => 1)
      expect(lane("In Review", reviewer)).to include("waiting_on_me" => 2)
    end

    it "leave out a return that moved between ranking the lanes and reading the cards, and its place in the count" do
      stays = return!("in_preparation", assigned_to: preparer)
      moves = return!("in_preparation", assigned_to: preparer)
      allow_any_instance_of(TaxReturns::Board).to receive(:cards).and_wrap_original do |original, *args|
        TaxReturn.where(id: moves.id).update_all(tax_workflow_stage_id: stages.fetch("in_review").id)
        original.call(*args)
      end
      body = board
      expect(ids(body.fetch("lanes").find { |row| row["name"] == "In Preparation" })).to eq([ stays.id ])
      expect(body.fetch("lanes").find { |row| row["name"] == "In Preparation" }).to include("total" => 1, "waiting_on_me" => 1)
      expect(body.dig("meta", "total")).to eq(1)
    end
  end

  describe "the cards" do
    it "say the same next step as the list, for the same person" do
      return!("documents_pending", assigned_to: preparer)
      return!("in_review", assigned_to: preparer, reviewed_by: reviewer)
      [ preparer, reviewer ].each do |user|
        listed = get_json(returns_path, user, state: "open").fetch("returns").to_h { |row| [ row["id"], row["next_step"] ] }
        expect(lanes(user).flat_map { |row| row["returns"] }.to_h { |row| [ row["id"], row["next_step"] ] }).to eq(listed)
      end
    end

    it "say how long a return has been in its stage only when that was recorded" do
      made = return!("intake_received")
      moved = return!("intake_received")
      imported = return!("intake_received", source: "legacy_import")
      # Made 40 days ago and moved today, before Payroll kept that time on the
      # return itself: its history knows, and the database dates each entry.
      older = return!("intake_received")
      as_tax_staff(organization) do
        TaxReturn.where(id: [ made, moved, imported, older ].map(&:id)).update_all(created_at: 40.days.ago, updated_at: Time.current)
        TaxReturn.where(id: moved.id).update_all(stage_changed_at: 3.days.ago)
        TaxReturnWorkflowEvent.record!(older, preparer, "status_changed", "Stage changed")
      end
      days = lane("Intake Received").fetch("returns").to_h { |row| [ row["id"], row["days_in_stage"] ] }
      expect(days).to eq(made.id => 40, moved.id => 3, imported.id => nil, older.id => 0)
    end
  end

  describe "filters" do
    it "are the list's own, and each lane's total is the list's for that stage" do
      other = client!(first_name: "Ana", last_name: "Sablan")
      3.times { return!("in_preparation", assigned_to: preparer, due_on: today - 1) }
      2.times { return!("documents_pending", client: other, due_on: today + 3, base_fee_cents: 10_000) }
      return!("in_review", client: other, assigned_to: preparer, reviewed_by: preparer)
      return!("complete", client: other, signature_status: "signed", base_fee_cents: 5_000)
      [ {}, { due: "late" }, { due: "three_weeks" }, { assigned_to_id: preparer.id }, { assigned_to_id: "none" }, { review: "me" },
        { balance: "unpaid" }, { q: "sablan" }, { tax_year: 2030 }, { return_type: "business" }, { reviewed_by_id: "none" }, { tax_client_id: other.id } ].each do |filters|
        body = board(**filters)
        body.fetch("lanes").each do |row|
          listed = get_json(returns_path, state: "open", tax_workflow_stage_id: row["stage_id"], **filters)
          expect(row.fetch("total")).to eq(listed.dig("meta", "total")), "#{filters} #{row['name']}"
          expect(ids(row)).to match_array(listed.fetch("returns").pluck("id")), "#{filters} #{row['name']}"
        end
        expect(body.dig("meta", "total")).to eq(get_json(returns_path, state: "open", **filters).dig("meta", "total")), filters.to_s
      end
    end

    it "never shows a finished return, whatever state is asked for, and its chips count only what it shows" do
      return!("complete", signature_status: "signed", base_fee_cents: 5_000)
      open = return!("in_preparation", base_fee_cents: 5_000)
      %w[finished all open].each do |state|
        body = board(state: state, balance: "unpaid")
        expect(body.fetch("lanes").flat_map { |row| ids(row) }).to eq([ open.id ])
        expect(body.dig("meta", "counts")).to include("unpaid" => 1, "open" => 1, "finished" => 1)
      end
      expect(get_json(returns_path, counts: true).dig("meta", "counts", "unpaid")).to eq(2)
    end

    it "refuses one it doesn't know, in one audited read" do
      stage = stages.fetch("complete").id
      { "due" => "soon", "show" => "3", "lane" => stage.to_s, "first" => "x" }.each do |key, value|
        get board_path, headers: tax_sign_in(preparer), params: { key => value }
        expect(response).to have_http_status(:unprocessable_content), key
        expect(response.parsed_body).to include("code" => "invalid_filter")
      end
      [ "abc:20", "3:0", "3:501", "3:x", ":5", (1..102).map { |id| "#{id}:5" }.join(",") ].each do |show|
        get board_path, headers: tax_sign_in(preparer), params: { show: show }
        expect(response).to have_http_status(:unprocessable_content), show
      end
    end
  end

  describe "a long lane" do
    before do
      as_tax_staff(organization) do
        now = Time.current
        TaxReturn.insert_all!(Array.new(45) do |index|
          { organization_id: organization.id, tax_client_id: mina.id, tax_year: 1990 + index, return_type: "individual", form_type: "1040",
            due_on: today + index, tax_workflow_stage_id: stages.fetch("documents_pending").id, created_at: now, updated_at: now }
        end)
      end
    end

    it "sends the first 20 with the true total, and more of that lane alone when asked" do
      row = lane("Documents Pending")
      expect(row.fetch("total")).to eq(45)
      expect(ids(row).size).to eq(20)

      id = stages.fetch("documents_pending").id
      more = board(lane: id, show: "#{id}:40")
      expect(more.fetch("lanes").size).to eq(1)
      expect(more.fetch("meta")).not_to have_key("counts")
      expect(ids(more.dig("lanes", 0)).first(20)).to eq(ids(row))
      expect(ids(more.dig("lanes", 0)).size).to eq(40)
      # Coming back to the board asks for everything at once.
      expect(ids(lane("Documents Pending", show: "#{id}:60"))).to have_attributes(size: 45)
    end

    it "does the same for returns with no stage" do
      as_tax_staff(organization) { TaxReturn.update_all(tax_workflow_stage_id: nil) }
      expect(ids(board(lane: "none", show: "none:25").dig("lanes", 0)).size).to eq(25)
    end
  end

  describe "who can read it" do
    let!(:tax_return) { return!("in_preparation") }

    def refused(user)
      get board_path, headers: user ? tax_sign_in(user) : {}
      expect(response.body).not_to include("lanes", "Toves")
      [ response.status, response.parsed_body["code"] ]
    end

    it "shows another firm's Tax staff nothing of ours, and never its stages" do
      other_org = create(:organization)
      tax_workspace_on!(other_org)
      outsider = tax_staff("Other Firm", org: other_org, tax_role: "admin")
      expect(board(outsider, first: tax_return.id)).to include("lanes" => [])
      get board_path, headers: tax_sign_in(outsider), params: { lane: stages.fetch("in_preparation").id }
      expect(response).to have_http_status(:unprocessable_content)
      get board_path, headers: tax_sign_in(outsider).merge("X-Organization-Id" => organization.id.to_s)
      expect(response).to have_http_status(:forbidden)
    end

    it "refuses Payroll staff without a grant, a revoked grant, a client and a signed-out visitor" do
      payroll = create(:user, organization: organization, company: create(:company, organization: organization), role: :admin, clerk_id: "user_board_payroll")
      expect(refused(payroll)).to eq([ 403, "tax_grant_required" ])

      leaver = tax_staff("Left Already")
      TenantScope.as_system(reason: "Spec revoke") do
        TaxStaffAccessGrant.find_by!(user: leaver).update!(status: "revoked", revoked_at: Time.current, revocation_reason: "Spec")
      end
      expect(refused(leaver)).to eq([ 403, "tax_grant_required" ])

      client = create(:user, organization: organization, company: nil, role: :tax_client, clerk_id: "user_board_client")
      expect(refused(client).first).to eq(403)
      expect(refused(nil).first).to eq(401)
    end

    it "writes one audit entry that says what was read: the cards sent, the lanes, and whether the page did it by itself" do
      return!("in_review")
      id = stages.fetch("in_preparation").id
      before_count = tax_audit_entries.size
      board(q: "Toves", due: "late")
      board
      board(refresh: true)
      board(lane: id, show: "#{id}:40")
      board(state: "finished", tax_year: 1999)
      entries = tax_audit_entries.drop(before_count)
      expect(entries.map(&:action)).to all(eq("api/v1/tax_practice/tax_returns#board"))
      expect(entries.map(&:metadata)).to match([
        include("board" => true, "result_count" => 0, "total" => 0, "searched" => true, "filters" => [ "due" ]),
        include("result_count" => 2, "total" => 2, "one_lane" => false, "searched" => false),
        include("result_count" => 2, "refresh" => true), include("result_count" => 1, "total" => 1, "one_lane" => true, "lanes" => 1),
        # The Board only ever has open returns, so a state in the address isn't a filter it applied.
        include("result_count" => 0, "filters" => [ "tax_year" ])
      ])
      expect(entries.first(2).map(&:metadata)).to all(satisfy { |metadata| !metadata.key?("refresh") })
      expect(entries.map(&:metadata).to_json).not_to include("Toves", "[REDACTED]")
    end
  end

  # Performance proof at the office's size: 1,200 open returns, 236 in one lane.
  describe "with 1,200 returns" do
    def sql_count
      count = 0
      callback = ->(*, payload) { count += 1 unless payload[:cached] || %w[SCHEMA TRANSACTION].include?(payload[:name]) }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
      count
    end

    def timed
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      yield
      ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
    end

    def fill!(sizes)
      now = Time.current
      as_tax_staff(organization) do
        client_ids = TaxClient.insert_all!(Array.new(sizes.sum { |_key, size| size }) do |index|
          { organization_id: organization.id, client_type: "individual", first_name: "Seed", last_name: "Client #{index}", created_at: now, updated_at: now }
        end, returning: %w[id]).rows.flatten
        rows = sizes.flat_map do |key, size|
          Array.new(size) do |index|
            { organization_id: organization.id, tax_client_id: client_ids.pop, tax_year: 2026, return_type: "individual", form_type: "1040",
              due_on: today + ((index % 40) - 5), tax_workflow_stage_id: stages.fetch(key).id, signature_status: "signed",
              assigned_to_id: index.even? ? preparer.id : reviewer.id, base_fee_cents: 15_000, created_at: now, updated_at: now }
          end
        end
        TaxReturn.insert_all!(rows)
      end
    end

    it "asks the database the same number of times for one return a lane as for 1,200, and notes the timings" do
      stub_const("RlsDatabase::ISOLATED_RUNTIME_TTL", 1.hour)
      sizes = { "intake_received" => 148, "documents_pending" => 236, "in_preparation" => 214, "in_review" => 190, "ready_to_sign" => 172,
                "filing" => 130, "ready_for_pickup" => 110 }
      fill!(sizes.transform_values { 1 })
      # One moved, one with a paper, so every kind of row is there both times.
      as_tax_staff(organization) { TaxReturn.first.update!(stage: stages.fetch("in_review")) }
      headers = tax_sign_in(preparer)
      read = ->(**params) { sql_count { get board_path, headers: headers, params: params } }
      read.call
      few = read.call
      fill!(sizes.transform_values { |size| size - 1 })
      as_tax_staff(organization) { TaxReturn.connection.execute("ANALYZE tax_returns") } rescue nil
      many = nil
      runs = Array.new(5) { timed { many = read.call } }
      expect(response.parsed_body.dig("meta", "total")).to eq(1_200)
      expect(response.parsed_body.fetch("lanes").sum { |row| row["returns"].size }).to eq(140)
      expect(many).to eq(few)
      expect(many).to be <= 30
      bytes = response.body.bytesize

      id = stages.fetch("documents_pending").id
      whole_ms = timed { expect(read.call(lane: id, show: "#{id}:236")).to be <= few }
      expect(response.parsed_body.dig("lanes", 0, "returns").size).to eq(response.parsed_body.dig("lanes", 0, "total"))
      list_ms = timed { get returns_path, headers: headers, params: { state: "open", counts: true, per_page: 50 } }
      puts "\n[tax board] 1,200 returns: board #{runs.sort[2]} ms (#{runs.join(', ')}) / #{many} queries / #{bytes / 1024} KB; " \
           "the long lane whole #{whole_ms} ms; list page of 50 #{list_ms} ms"
    end
  end
end
