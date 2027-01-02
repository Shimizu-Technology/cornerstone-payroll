# frozen_string_literal: true

require "rails_helper"

# p2.82: what each return needs next (TaxReturns::NextStep), the one meaning
# of late, and the counts on the chips above the Returns list.
RSpec.describe "Tax return next steps, late returns and list chips", type: :request do
  let(:organization) { create(:organization) }
  let!(:preparer) { tax_staff("Joel Ada") }
  let!(:reviewer) { tax_staff("Tina Flores") }
  let!(:admin) { tax_staff("Lani Cabrera", tax_role: "admin") }
  let!(:someone_else) { tax_staff("Ray Santos") }
  let(:returns_path) { "/api/v1/tax_practice/returns" }
  let!(:stages) { as_tax_staff(organization) { TaxWorkflowStage.seed_defaults!(organization).index_by(&:platform_default_key) } }
  let!(:mina) { client!(first_name: "Mina", last_name: "Toves") }
  let(:today) { TaxReturnListQuery.guam_today }

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    tax_workspace_on!(organization)
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def tax_staff(name, org: organization, tax_role: "employee")
    user = create(:user, organization: org, company: nil, role: :tax_only, name: name, clerk_id: "user_next_#{name.parameterize(separator: '_')}")
    tax_grant!(user, org, tax_role: tax_role)
    user
  end

  def client!(org = organization, **attributes)
    as_tax_staff(org) { TaxClient.create!({ organization: org, first_name: "Sam", last_name: "Sample" }.merge(attributes)) }
  end

  def return!(key = nil, client: mina, **attributes)
    @years = @years.to_i + 1
    as_tax_staff(organization) do
      TaxReturn.create!({ organization: organization, tax_client: client, tax_year: 2030 - @years, stage: key && stages.fetch(key) }.merge(attributes))
    end
  end

  def change!(tax_return, **attributes)
    as_tax_staff(organization) { tax_return.reload.update!(attributes) }
    tax_return
  end

  def ask!(tax_return, *labels, at: Time.current, **attributes)
    as_tax_staff(organization) do
      labels.map do |label|
        TaxDocumentRequest.create!({ organization: organization, tax_client: tax_return.tax_client, tax_return: tax_return, label: label,
          asked_at: at }.merge(attributes))
      end
    end
  end

  # Through the real review, so the database accepts it.
  def approve!(tax_return, move: true)
    reviewed(tax_return) do |review, version|
      review.approve!(version: version, reason: "Checked it all", move_to_next_stage: move)
    end
  end

  def send_back!(tax_return, note)
    reviewed(tax_return) { |review, version| review.send_back!(version: version, note: note) }
    as_tax_staff(organization) { TaxReturnWorkflowEvent.record!(tax_return, admin, "sent_back", "Sent back: #{note}") }
    tax_return
  end

  def reviewed(tax_return)
    as_tax_staff(organization) do
      TaxReturn.transaction do
        tax_return.reload.lock!
        yield TaxReturns::Review.new(tax_return, actor: admin, admin: true), tax_return.tax_review_version
      end
    end
    tax_return
  end

  def approved!(**attributes)
    approve!(return!("in_review", assigned_to: preparer, reviewed_by: reviewer, **attributes))
  end

  def filed!(**attributes)
    change!(approved!(signature_status: "signed", **attributes), filing_status: "filed_drt", filed_at: Time.zone.local(2026, 2, 3))
  end

  def get_json(path, user = preparer, **params)
    get path, headers: tax_sign_in(user), params: params
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def list(user = preparer, **params)
    get_json(returns_path, user, per_page: 100, **params)
  end

  def ids(**params)
    list(**params).fetch("returns").pluck("id")
  end

  # The list's answer, checked against the return's own page.
  def step(tax_return, user = preparer)
    from_list = list(user, state: "all").fetch("returns").find { |row| row.fetch("id") == tax_return.id }.fetch("next_step")
    expect(get_json("#{returns_path}/#{tax_return.id}", user).dig("return", "next_step")).to eq(from_list)
    from_list
  end

  def words(tax_return, user = preparer)
    step(tax_return, user).values_at("key", "waiting_on", "text")
  end

  describe "each step, from what is recorded" do
    it "starts with the papers" do
      just_in = return!("intake_received")
      no_stage = return!
      [ just_in, no_stage ].each { |row| expect(words(row)).to eq([ "check_papers", "us", "Check what papers we have" ]) }

      ask!(just_in, "W-2", "1099-INT", at: 12.days.ago)
      expect(words(just_in)).to eq([ "wait_papers", "client", "Waiting for W-2, 1099-INT" ])
      expect(step(just_in).fetch("detail")).to match(/\AAsked \w{3} \d+(, \d{4})?, 12 days ago\.\z/)

      ask!(no_stage, "W-2", "1099-INT", "1099-DIV", "Photo ID", "Rent records")
      expect(step(no_stage).fetch("text")).to eq("Waiting for W-2, 1099-INT, 1099-DIV and 2 more")
    end

    it "says the papers are in only once what we asked for came in" do
      waiting = return!("documents_pending")
      expect(words(waiting)).to eq([ "check_papers", "us", "Check what papers we have" ])

      request = ask!(waiting, "W-2").first
      as_tax_staff(organization) { request.receive!(via: "paper") }
      expect(words(waiting)).to eq([ "start", "us", "Papers are all in, start it" ])

      dropped = return!("documents_pending")
      ask!(dropped, "W-2", status: "cancelled", cancelled_at: Time.current)
      expect(words(dropped)).to eq([ "start", "us", "Nothing left to wait for, start it" ])
    end

    it "prepares, and fixes what was sent back until it moves on" do
      tax_return = return!("in_preparation", assigned_to: preparer, reviewed_by: reviewer)
      ask!(tax_return, "W-2")
      expect(words(tax_return)).to eq([ "prepare", "us", "Prepare the return" ])
      expect(step(tax_return).fetch("detail")).to eq("You have it. Still waiting for W-2. It needs a review when it’s done.")
      expect(step(tax_return, reviewer).fetch("detail")).to start_with("Joel Ada has it.")

      change!(tax_return, stage: stages.fetch("in_review"))
      send_back!(tax_return, "Check the year on the form")
      expect(words(tax_return)).to eq([ "fix", "us", "Sent back: fix it" ])
      expect(step(tax_return).fetch("detail")).to start_with("Lani Cabrera sent it back: Check the year on the form.")

      # Any later move ends it, even back into the same stage.
      %w[documents_pending in_preparation].each do |key|
        change!(tax_return, stage: stages.fetch(key))
        as_tax_staff(organization) { TaxReturnWorkflowEvent.record_return_changes!(tax_return, actor: preparer) }
      end
      expect(step(tax_return).fetch("key")).to eq("prepare")
    end

    it "asks for the signature, then the filing, then hands it over" do
      approved = approved!
      expect(words(approved)).to eq([ "sign", "client", "Mina needs to sign" ])
      expect(step(approved).fetch("detail")).to start_with("Approved by Lani Cabrera.")

      signed = approved!(signature_status: "signed", signed_at: Time.zone.local(2026, 2, 1))
      expect(words(signed)).to eq([ "file", "us", "File it, then record it here" ])
      expect(step(signed).fetch("detail")).to eq("Signed Feb 1#{', 2026' unless today.year == 2026}. File from your tax software first.")
      waived = approved!(signature_status: "waived")
      expect(step(waived)).to include("key" => "file", "detail" => start_with("Signature waived."))

      owing = filed!(base_fee_cents: 125_050, amount_paid_cents: 25_050)
      expect(words(owing)).to eq([ "pickup_owing", "client", "Ready for pickup. Mina owes $1,000" ])
      paid = filed!(base_fee_cents: 15_000, amount_paid_cents: 15_000)
      expect(words(paid)).to eq([ "pickup", "client", "Give Mina the papers" ])
      expect(step(paid).fetch("detail")).to include("Paid in full.")
      expect(step(filed!).fetch("detail")).to include("Nothing is owed.")
      expect(step(filed!(base_fee_cents: 100, payment_status: "waived")).fetch("detail")).to include("The fee was waived.")

      change!(owing, stage: stages.fetch("complete"))
      expect(words(owing)).to eq([ "finished", "done", "Finished" ])
      expect(step(owing).fetch("detail")).to end_with("Mina still owes $1,000.")
    end

    it "asks staff to close a return that was finished in the old app but moved here in an open stage" do
      # Only the import can keep a finished date in an open stage.
      moved = TaxReturn.new(organization: organization, tax_client: mina, tax_year: 2019, stage: stages.fetch("documents_pending"),
        received_at: Time.zone.local(2026, 1, 5), signature_status: "signed", signed_at: Time.zone.local(2026, 2, 1), filing_status: "filed_drt",
        filed_at: Time.zone.local(2026, 2, 3), completed_at: Time.zone.local(2026, 2, 10), base_fee_cents: 15_000, amount_paid_cents: 5_000,
        legacy_source_id: "702", review_rule_exempt: true)
      TenantScope.as_tax_system(reason: "Import a historical Tax return in the spec", actor: "spec") do
        TaxReturn.connection.execute("SET LOCAL app.tax_return_history_import = 'on'")
        moved.save!(validate: false)
        moved.update_columns(completed_at: Time.zone.local(2026, 2, 10)) # saving clears it outside a closing stage
        TaxReturn.connection.execute("SET LOCAL app.tax_return_history_import = ''")
      end
      expect(words(moved)).to eq([ "close", "us", "Already finished. Close it" ])
      expect(step(moved).fetch("detail")).to include("It was marked finished on Feb 10").and end_with("Mina still owes $100.")

      change!(moved, stage: stages.fetch("complete"))
      expect(words(moved)).to eq([ "finished", "done", "Finished" ])
    end

    it "never says a return was filed when nothing says so, or that a rejected filing is done" do
      pickup = change!(approved!(signature_status: "signed"), stage: stages.fetch("ready_for_pickup"))
      expect(words(pickup)).to eq([ "record_filing", "us", "Ready for pickup, but no filing is recorded" ])

      rejected = change!(filed!, filing_status: "rejected", stage: stages.fetch("ready_for_pickup"))
      expect(words(rejected)).to eq([ "fix_filing", "us", "The filing was rejected. Fix it and file again" ])

      closed = change!(approved!(signature_status: "signed"), stage: stages.fetch("complete"))
      expect(step(closed).fetch("detail")).to eq("It’s closed. Nothing left to do.")
    end

    it "never asks for a filing the server would refuse, even in a pickup stage that lets returns in early" do
      as_tax_staff(organization) do
        stages.fetch("ready_for_pickup").update!(requires_review_before_entry: false, requires_signature_before_entry: false)
      end
      unsigned = return!("ready_for_pickup")
      expect(words(unsigned)).to eq([ "sign", "client", "Mina needs to sign" ])
      expect(step(unsigned).fetch("detail")).to start_with("Nobody has approved it yet.")
      expect(step(return!("ready_for_pickup", signature_status: "signed")).fetch("key")).to eq("needs_review")
      expect(step(change!(approved!, stage: stages.fetch("ready_for_pickup"))).fetch("key")).to eq("sign")
    end

    it "calls a business by its name" do
      shop = client!(client_type: "business", business_name: "Example Bakery LLC")
      expect(step(approved!(client: shop)).fetch("text")).to eq("Example Bakery LLC needs to sign")
    end
  end

  describe "a return in review" do
    def shown(tax_return)
      [ reviewer, admin, preparer, someone_else ].map { |user| step(tax_return, user).fetch("text") }
    end

    it "is ready for the people the server would let approve it, and names the reviewer for everyone else" do
      tax_return = return!("in_review", assigned_to: preparer, reviewed_by: reviewer)
      expect(shown(tax_return)).to eq([ "Ready for your review", "Ready for your review", "With Tina for review", "With Tina for review" ])

      nobody = return!("in_review", assigned_to: preparer)
      waiting = "Waiting for a Tax admin to review"
      expect(shown(nobody)).to eq([ waiting, "Ready for your review", waiting, waiting ])
    end

    it "follows the firm's rule on approving your own work" do
      own = return!("in_review", assigned_to: reviewer, reviewed_by: reviewer)
      admins_own = return!("in_review", assigned_to: admin)
      expect(step(own, reviewer).fetch("text")).to eq("Someone else needs to review it")
      expect(step(admins_own, admin)).to include("text" => "Ready for your review", "detail" => include("short reason"))

      as_tax_staff(organization) { TaxPracticeSetting.lock_for!(organization.id).update!(self_approval_policy: "nobody") }
      expect(step(admins_own, admin).fetch("text")).to eq("Someone else needs to review it")
      as_tax_staff(organization) { TaxPracticeSetting.lock_for!(organization.id).update!(self_approval_policy: "anyone_with_reason") }
      expect(step(own, reviewer).fetch("text")).to eq("Ready for your review")
    end

    it "asks for the preparer when nobody is set, and never says the viewer worked on it" do
      nobodys = return!("in_review", reviewed_by: reviewer)
      expect(words(nobodys, reviewer)).to eq([ "set_preparer", "us", "Choose who prepared it, so it can be reviewed" ])
      expect(step(nobodys, admin).fetch("text")).to eq("Ready for your review")

      change!(nobodys, assigned_to: preparer)
      expect(step(nobodys, reviewer).fetch("text")).to eq("Ready for your review")

      as_tax_staff(organization) { TaxPracticeSetting.lock_for!(organization.id).update!(self_approval_policy: "nobody") }
      expect(step(return!("in_review"), admin).fetch("key")).to eq("set_preparer")
    end

    it "says the same as the return's own review box, for every viewer and policy" do
      rows = [ return!("in_review", assigned_to: preparer, reviewed_by: reviewer), return!("in_review", assigned_to: admin),
        return!("in_review", assigned_to: reviewer, reviewed_by: reviewer), return!("in_review") ]
      TaxReturnReviewGuards::POLICIES.each do |policy|
        as_tax_staff(organization) { TaxPracticeSetting.lock_for!(organization.id).update!(self_approval_policy: policy) }
        [ reviewer, admin, preparer, someone_else ].product(rows).each do |user, tax_return|
          body = get_json("#{returns_path}/#{tax_return.id}", user).fetch("return")
          expect(body.dig("next_step", "text") == "Ready for your review").to eq(body.dig("review", "can_approve")), "#{policy} #{user.name}"
        end
      end
    end
  end

  describe "a firm that changed its stages" do
    def own_stage!(name, position, **attributes)
      as_tax_staff(organization) { TaxWorkflowStage.create!(organization: organization, name: name, position: position, **attributes) }
    end

    it "goes by what a stage is, not what it is called" do
      as_tax_staff(organization) do
        stages.fetch("in_review").update!(name: "Filing", slug: "filing_two")
        stages.fetch("in_preparation").update!(name: "Ready for Pickup", slug: "on_the_desk")
        stages.fetch("intake_received").update!(name: "Complete", slug: "front_desk")
      end
      expect(step(return!("in_review", reviewed_by: reviewer)).fetch("text")).to eq("With Tina for review")
      expect(step(return!("in_preparation")).fetch("text")).to eq("Prepare the return")
      expect(step(return!("intake_received")).fetch("text")).to eq("Check what papers we have")
    end

    it "lets the facts speak in a stage of the firm's own" do
      before = own_stage!("Waiting on spouse", stages.fetch("in_preparation").position + 1)
      after = own_stage!("Second desk", stages.fetch("in_review").position + 1)
      papers = own_stage!("Bring papers", 5, portal_action_kind: "documents_needed")
      signing = own_stage!("Come sign", stages.fetch("in_review").position + 2, portal_action_kind: "ready_to_sign")

      early = return!(nil, stage: before)
      expect(step(early).fetch("text")).to eq("Prepare the return")
      ask!(early, "W-2")
      expect(step(early).fetch("text")).to eq("Waiting for W-2")
      expect(step(return!(nil, stage: after))).to include("text" => "It needs a review before it’s filed", "detail" => include("In Review"))
      expect(step(return!(nil, stage: papers)).fetch("text")).to eq("Check what papers we have")
      unchecked = return!(nil, stage: signing)
      expect(step(unchecked)).to include("text" => "Mina needs to sign", "detail" => start_with("Nobody has approved it yet."))
      change!(unchecked, signature_status: "signed")
      expect(step(unchecked).fetch("text")).to eq("It needs a review before it’s filed")
    end

    it "keeps telling the truth when the review stage is turned off" do
      stuck = return!("in_review", reviewed_by: reviewer)
      prepared = return!("in_preparation", assigned_to: preparer, reviewed_by: reviewer)
      as_tax_staff(organization) { stages.fetch("in_review").update!(is_active: false) }
      expect(step(stuck, reviewer).fetch("text")).to eq("It needs a review before it’s filed")
      # Approving works from here, but nothing says the work is done.
      expect(step(prepared, reviewer).fetch("text")).to eq("Prepare the return")

      checking = own_stage!("Partner check", stages.fetch("in_review").position)
      waiting = return!(nil, stage: checking, assigned_to: preparer, reviewed_by: reviewer)
      expect(step(waiting, reviewer).fetch("text")).to eq("Ready for your review")
      expect(step(waiting, someone_else).fetch("text")).to eq("With Tina for review")
      expect(list(reviewer, review: "me", state: "open").fetch("returns").pluck("id")).to contain_exactly(waiting.id, stuck.id)
    end
  end

  describe "a letter" do
    it "gets its own plain step in every stage, and never hears about a review or a signature" do
      letters = stages.keys.to_h { |key| [ key, return!(key, return_type: "notice", due_on: Date.new(2027, 3, 3), reviewed_by: reviewer, signature_status: "waived") ] }
      shown = [ reviewer, admin, preparer ].flat_map { |user| letters.values.map { |letter| step(letter, user) } }
      expect(shown.map { |row| row.values_at("text", "detail").join(" ") }).to all(satisfy { |text| !text.match?(/review|sign|approv/i) })
      expect(step(letters.fetch("in_review"))).to include("key" => "letter", "text" => "Answer the letter", "detail" => start_with("Answer by Mar 3"))
      expect(step(letters.fetch("ready_for_pickup")).fetch("text")).to eq("Give Mina the papers")
      expect(step(letters.fetch("complete")).fetch("text")).to eq("Finished")

      ask!(letters.fetch("intake_received"), "The letter itself")
      expect(step(letters.fetch("intake_received")).fetch("text")).to eq("Waiting for The letter itself")
      answered = change!(letters.fetch("filing"), filing_status: "paper_filed")
      expect(step(answered).fetch("text")).to eq("Answer recorded. Close it when you’re done")
    end
  end

  describe "late" do
    it "stops once a return is filed, everywhere it is counted or shown" do
      open = return!("in_preparation", due_on: today - 3)
      filed = filed!(due_on: today - 3, base_fee_cents: 5_000)
      rejected = change!(filed!(due_on: today - 3), filing_status: "rejected")
      closed = change!(approved!(signature_status: "signed", due_on: today - 3), stage: stages.fetch("complete"))
      due_today = return!("in_preparation", due_on: today)

      expect(ids(due: "late")).to contain_exactly(open.id, rejected.id)
      home = get_json("#{returns_path}/summary")
      expect(home.dig("counts", "late")).to eq(2)
      expect(home.fetch("late_returns").pluck("id")).to contain_exactly(open.id, rejected.id)
      expect(home.fetch("late_returns")).to all(include("next_step" => be_present))
      rows = list(state: "all", counts: true)
      expect(rows.dig("meta", "counts", "late")).to eq(2)
      expect(rows.fetch("returns").to_h { |row| row.values_at("id", "late") }).to eq(
        open.id => true, filed.id => false, rejected.id => true, closed.id => false, due_today.id => false
      )
      expect(ids(balance: "unpaid")).to eq([ filed.id ])
    end

    it "marks the client list the same way" do
      filed!(due_on: today - 3)
      get "/api/v1/tax_practice/clients", headers: tax_sign_in(preparer)
      expect(response.parsed_body.fetch("clients").sole.dig("latest_return", "late")).to be(false)
      rejected = as_tax_staff(organization) { TaxReturn.first }
      change!(rejected, filing_status: "rejected")
      get "/api/v1/tax_practice/clients", headers: tax_sign_in(preparer)
      expect(response.parsed_body.fetch("clients").sole.dig("latest_return", "late")).to be(true)
    end

    it "means the same in Ruby and SQL for every filing status" do
      base = approved!(signature_status: "signed", due_on: today - 1)
      query = TaxReturnListQuery.new(organization: organization, user_id: preparer.id)
      TaxReturn::FILING_STATUSES.product([ nil, Time.current ]).each do |status, filed_at|
        as_tax_staff(organization) do
          TaxReturn.where(id: base.id).update_all(filing_status: status, filed_at: filed_at)
          expect(query.late(query.base).exists?).to eq(base.reload.late?), "#{status} #{filed_at.inspect}"
        end
      end
    end
  end

  describe "chips" do
    let!(:rows) do
      trading = client!(client_type: "business", business_name: "Example Trading LLC", phone: "671-555-0142")
      in_review = { assigned_to: preparer, reviewed_by: reviewer }
      {
        late: return!("in_preparation", due_on: today - 2, assigned_to: preparer),
        soon: return!("documents_pending", due_on: today + 21, client: trading),
        later: return!("documents_pending", due_on: today + 22, client: trading, assigned_to: reviewer),
        review: return!("in_review", due_on: today + 1, **in_review),
        checked: approve!(return!("in_review", **in_review), move: false),
        filed: filed!(due_on: today + 5, base_fee_cents: 9_000),
        closed: change!(filed!(base_fee_cents: 4_000), stage: stages.fetch("complete")),
        no_stage: return!(client: trading)
      }
    end

    it "finds what is due in the next 30 days, the last day counted and the day after left out" do
      last = return!("documents_pending", due_on: today + 30, client: rows[:soon].tax_client)
      return!("documents_pending", due_on: today + 31, client: rows[:soon].tax_client)
      # One already filed isn't due any more, and a late one is under Late.
      expect(ids(due: "month")).to eq([ rows[:review], rows[:soon], rows[:later], last ].map(&:id))
      expect(list(due: "month", counts: true).dig("meta", "counts")).to include("due_thirty_days" => 4, "due_three_weeks" => 2)
    end

    it "finds what is due in three weeks and what nobody has" do
      expect(ids(due: "three_weeks")).to eq([ rows[:review].id, rows[:soon].id ])
      expect(ids(assigned_to_id: "none", state: "open")).to eq([ rows[:soon].id, rows[:no_stage].id ])
      expect(list(reviewer, review: "me").fetch("returns").pluck("id")).to eq([ rows[:review].id ])
      get returns_path, headers: tax_sign_in(preparer), params: { due: "4weeks" }
      expect(response.parsed_body.fetch("code")).to eq("invalid_filter")
    end

    it "puts late returns first, then the next due" do
      expect(ids(state: "open")).to eq(rows.values_at(:late, :review, :filed, :soon, :later).map(&:id) + [ rows[:checked], rows[:no_stage] ].map(&:id).sort)
    end

    # Each chip => the filters the page sends when it is picked.
    def chips(user)
      { "open" => { state: "open" }, "late" => { state: "open", due: "late" }, "due_three_weeks" => { state: "open", due: "three_weeks" },
        "due_thirty_days" => { state: "open", due: "month" },
        "mine" => { state: "open", assigned_to_id: user.id }, "to_review" => { state: "open", review: "me" },
        "nobody" => { state: "open", assigned_to_id: "none" }, "unpaid" => { state: "all", balance: "unpaid" },
        "finished" => { state: "finished" } }
    end

    it "counts exactly the list each chip opens, whatever else is filtered or picked" do
      totals = []
      [ {}, { q: "Trading" }, { q: "5550142" }, { tax_year: rows[:late].tax_year }, { payment_status: "unpaid" }, { tax_client_id: mina.id } ].each do |kept|
        chips(reviewer).slice(*(kept.empty? ? chips(reviewer).keys : %w[open late])).each_value do |picked|
          counts = list(reviewer, **kept, **picked, counts: true).dig("meta", "counts")
          chips(reviewer).each do |name, filters|
            total = list(reviewer, **kept, **filters).dig("meta", "total")
            totals << total
            expect(counts.fetch(name)).to eq(total), "#{name} with #{kept} while #{picked}"
          end
          by_stage = counts.fetch("by_stage").to_h { |row| row.values_at("stage_id", "count") }
          stages.each_value do |stage|
            state = stage.is_terminal || picked[:state] == "finished" ? "all" : picked[:state]
            total = list(reviewer, **kept, **picked, state: state, tax_workflow_stage_id: stage.id).dig("meta", "total")
            expect(by_stage.fetch(stage.id, 0)).to eq(total), "#{stage.name} with #{kept} while #{picked}"
          end
        end
      end
      expect(totals.uniq.size).to be > 3
    end

    it "sends counts only when asked" do
      expect(list.fetch("meta").keys).to contain_exactly("page", "per_page", "total")
    end
  end

  describe "how many times it asks the database" do
    def queries
      seen = 0
      counter = ->(*, payload) { seen += 1 unless payload[:cached] || %w[SCHEMA TRANSACTION].include?(payload[:name]) }
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { yield }
      seen
    end

    def seed!(count, from)
      now = Time.current
      as_tax_staff(organization) do
        clients = TaxClient.insert_all!(Array.new(count) do |index|
          { organization_id: organization.id, client_type: "individual", first_name: "Seed", last_name: "Client #{from + index}", created_at: now, updated_at: now }
        end, returning: %w[id]).rows.flatten
        keys = %w[intake_received documents_pending in_preparation in_review]
        made = TaxReturn.insert_all!(clients.each_with_index.map do |id, index|
          { organization_id: organization.id, tax_client_id: id, tax_year: 2026, return_type: "individual", form_type: "1040", due_on: today + (index % 40) - 20,
            tax_workflow_stage_id: stages.fetch(keys[index % 4]).id, assigned_to_id: preparer.id, reviewed_by_id: (reviewer.id if index.even?),
            base_fee_cents: 10_000, received_at: now, created_at: now, updated_at: now }
        end, returning: %w[id tax_client_id]).rows
        TaxDocumentRequest.insert_all!(made.map do |id, client_id|
          { organization_id: organization.id, tax_client_id: client_id, tax_return_id: id, label: "W-2", status: "needed", asked_at: now, created_at: now, updated_at: now }
        end)
      end
    end

    it "asks the same number of times for 50 returns as for 1,000" do
      stub_const("RlsDatabase::ISOLATED_RUNTIME_TTL", 1.hour)
      seed!(50, 0)
      headers = tax_sign_in(reviewer)
      ask = ->(per_page) { queries { get returns_path, headers: headers, params: { state: "open", counts: true, per_page: per_page } } }
      ask.call(50)
      few = ask.call(50)
      expect(response.parsed_body.fetch("returns").size).to eq(50)
      seed!(950, 50)
      many = ask.call(100)
      expect(response.parsed_body.dig("meta", "total")).to eq(1_000)
      expect(response.parsed_body.fetch("returns").pluck("next_step")).to all(be_present)
      expect(many).to eq(few)
      expect(many).to be <= 30
    end
  end

  # p2.83: the return's page shows how to reach its client without a second read.
  describe "how to reach the client, on the return itself" do
    it "gives a person's first name, phone, email and address, and nothing else about them" do
      as_tax_staff(organization) { mina.update!(phone: "671-555-0100", email: "mina@example.test", mailing_address: "12 Example Way, Dededo, GU") }
      tax_return = return!("in_preparation")
      get "#{returns_path}/#{tax_return.id}", headers: tax_sign_in(preparer)
      expect(response.parsed_body.dig("return", "client")).to eq(
        "short_name" => "Mina", "phone" => "671-555-0100", "email" => "mina@example.test", "mailing_address" => "12 Example Way, Dededo, GU"
      )
    end

    it "gives a business its name, and says nothing is on file with nulls" do
      shop = client!(client_type: "business", first_name: nil, last_name: nil, business_name: "Sample Trading LLC")
      tax_return = return!("in_preparation", client: shop)
      get "#{returns_path}/#{tax_return.id}", headers: tax_sign_in(preparer)
      expect(response.parsed_body.dig("return", "client")).to eq("short_name" => "Sample Trading LLC", "phone" => nil, "email" => nil, "mailing_address" => nil)
    end

    it "writes down one read of the return, and none of the client's record" do
      tax_return = return!("in_preparation")
      headers = tax_sign_in(preparer)
      before = tax_audit_entries.size
      get "#{returns_path}/#{tax_return.id}", headers: headers
      expect(tax_audit_entries.drop(before).map { |entry| [ entry.event_category, entry.resource_type ] }).to eq([ %w[read TaxReturn] ])
    end
  end

  # The five access tests for what this slice adds to the list and the return.
  describe "who can read it" do
    let!(:tax_return) { return!("in_preparation", due_on: today - 1) }

    before { as_tax_staff(organization) { mina.update!(phone: "671-555-0100") } }

    def refused(user)
      headers = user ? tax_sign_in(user) : {}
      [ "#{returns_path}?counts=true&due=month", "#{returns_path}?counts=true&due=three_weeks",
        "#{returns_path}/#{tax_return.id}", "#{returns_path}/summary" ].map do |path|
        get path, headers: headers
        expect(response.body).not_to include("next_step", "next_method", "counts", "Toves", "671-555-0100")
        [ response.status, response.parsed_body["code"] ]
      end
    end

    it "shows another firm's Tax staff nothing of ours" do
      other_org = create(:organization)
      tax_workspace_on!(other_org)
      outsider = tax_staff("Other Firm", org: other_org)
      body = list(outsider, counts: true)
      expect(body.fetch("returns")).to be_empty
      expect(body.dig("meta", "counts").values.flatten).to all(eq(0))
      get "#{returns_path}/#{tax_return.id}", headers: tax_sign_in(outsider)
      expect(response).to have_http_status(:not_found)
    end

    it "refuses Payroll staff without a grant, a revoked grant, a client and a signed-out visitor" do
      payroll = create(:user, organization: organization, company: create(:company, organization: organization), role: :admin, clerk_id: "user_next_payroll")
      expect(refused(payroll)).to all(eq([ 403, "tax_grant_required" ]))

      leaver = tax_staff("Left Already")
      TenantScope.as_system(reason: "Spec revoke") do
        TaxStaffAccessGrant.find_by!(user: leaver).update!(status: "revoked", revoked_at: Time.current, revocation_reason: "Spec")
      end
      expect(refused(leaver)).to all(eq([ 403, "tax_grant_required" ]))

      client = create(:user, organization: organization, company: nil, role: :tax_client, clerk_id: "user_next_client")
      expect(refused(client).map(&:first)).to all(eq(403))
      expect(refused(nil).map(&:first)).to all(eq(401))
    end
  end
end
