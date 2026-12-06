# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::PracticeChoices do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { demo_company_for(organization, "pc-svc") }
  # Its own organization, so each is its organization's practice company.
  let(:other_company) { demo_company_for(create(:organization), "pc-svc-other") }

  def in_company(target = company, &block)
    TenantScope.with_company(target.id, &block)
  end

  def select!(client:, category: nil, task: nil, target: company)
    in_company(target) do
      described_class.validate_selection!(
        company: target,
        client_id: client && practice_choice(target, "client", client).id,
        category_id: category && practice_choice(target, "category", category).id,
        task_id: task && practice_choice(target, "task", task).id
      )
    end
  end

  describe "Sync" do
    it "mirrors clients, categories and tasks and records the refresh" do
      result = refresh_practice_choices!(company)

      expect(result).to have_attributes(changed: true, catalog_revision: "rev-1")
      expect(result.counts).to include("clients" => 2, "categories" => 2, "tasks" => 1, "added" => 5, "retired" => 0)
      in_company do
        expect(TimekeepingPracticeChoice.where(company_id: company.id).pluck(:kind, :source_id, :status)).to match_array([
          [ "client", 1, "active" ], [ "client", 2, "active" ], [ "category", 10, "active" ], [ "category", 11, "active" ], [ "task", 20, "active" ]
        ])
        expect(TimekeepingPracticeChoiceSync.for(company)).to have_attributes(status: "succeeded", catalog_revision: "rev-1", last_error_code: nil)
        expect(TimekeepingPracticeChoice.find_by!(kind: "client", source_id: 1)).to have_attributes(system_kind: "internal", internal: true)
      end
    end

    it "does nothing but record the check when the revision is unchanged" do
      refresh_practice_choices!(company)
      first_sync = in_company { TimekeepingPracticeChoiceSync.for(company).last_succeeded_at }

      result = nil
      travel_to(1.hour.from_now) { result = refresh_practice_choices!(company) }

      expect(result.changed).to be(false)
      expect(in_company { TimekeepingPracticeChoiceSync.for(company).last_succeeded_at }).to be > first_sync
      expect(in_company { TimekeepingPracticeChoice.where(company_id: company.id).count }).to eq(5)
    end

    it "shows a newly added client, category and task on the next refresh without duplicating the rest" do
      refresh_practice_choices!(company)
      feed = work_choices_feed(revision: "rev-2")
      feed["clients"] << { "id" => 3, "name" => "Gamma Co", "client_type" => "business", "system_kind" => nil, "status" => "active",
                           "status_effective_at" => nil, "merged_into_client_id" => nil, "current_client_id" => 3 }
      feed["categories"] << { "id" => 12, "name" => "Payroll prep", "internal" => false, "system_key" => nil, "color" => nil, "is_active" => true, "position" => 3 }
      feed["tasks"] << { "id" => 21, "category_id" => 12, "name" => "Run register", "is_active" => true, "position" => 1 }

      result = refresh_practice_choices!(company, feed)

      expect(result.counts).to include("added" => 3, "clients" => 3, "categories" => 3, "tasks" => 2)
      payload = in_company { described_class.staff_payload(company: company) }
      expect(payload["clients"].map { |c| c["name"] }).to eq([ "Internal – Cornerstone", "Alpha Co", "Gamma Co" ])
      expect(payload["categories"].map { |c| c["name"] }).to include("Payroll prep")
      expect(payload["tasks"].map { |t| t["name"] }).to include("Run register")
    end

    it "mirrors a rename without changing the choice's identity" do
      refresh_practice_choices!(company)
      before_id = practice_choice(company, "client", 2).id
      feed = work_choices_feed(revision: "rev-2")
      feed["clients"][1]["name"] = "Alpha Holdings"

      refresh_practice_choices!(company, feed)

      expect(practice_choice(company, "client", 2)).to have_attributes(id: before_id, name: "Alpha Holdings")
    end

    it "archives what Tax no longer lists and what it deactivates, and never deletes" do
      refresh_practice_choices!(company)
      feed = work_choices_feed(revision: "rev-2", tasks: [])
      feed["clients"].delete_at(1)
      feed["categories"][0]["is_active"] = false

      result = refresh_practice_choices!(company, feed)

      # The client and task Tax stopped listing, and the category it deactivated.
      expect(result.counts["retired"]).to eq(3)
      expect(practice_choice(company, "client", 2)).to have_attributes(status: "archived")
      expect(practice_choice(company, "category", 10)).to have_attributes(status: "archived")
      expect(practice_choice(company, "task", 20)).to have_attributes(status: "archived")
      expect(in_company { TimekeepingPracticeChoice.where(company_id: company.id).count }).to eq(5)
    end

    it "counts a choice Tax still lists but archived or merged as retired" do
      refresh_practice_choices!(company)
      feed = work_choices_feed(revision: "rev-2")
      feed["clients"][1].merge!("status" => "merged", "merged_into_client_id" => 1, "current_client_id" => 1)
      feed["tasks"][0]["is_active"] = false

      expect(refresh_practice_choices!(company, feed).counts["retired"]).to eq(2)

      # Already retired: a later refresh doesn't count them again.
      feed["catalog_revision"] = "rev-3"
      expect(refresh_practice_choices!(company, feed).counts["retired"]).to eq(0)
    end

    it "keeps Tax's order for categories and tasks, falling back to name" do
      feed = work_choices_feed(
        categories: [
          { "id" => 10, "name" => "Zeta", "internal" => false, "system_key" => nil, "color" => nil, "is_active" => true, "position" => 1 },
          { "id" => 11, "name" => "Alpha", "internal" => false, "system_key" => nil, "color" => nil, "is_active" => true, "position" => 2 },
          { "id" => 12, "name" => "Beta", "internal" => false, "system_key" => nil, "color" => nil, "is_active" => true, "position" => nil }
        ],
        tasks: [
          { "id" => 20, "category_id" => 10, "name" => "Second by name", "is_active" => true, "position" => 2 },
          { "id" => 21, "category_id" => 10, "name" => "First by position", "is_active" => true, "position" => 1 }
        ]
      )
      refresh_practice_choices!(company, feed)

      payload = in_company { described_class.staff_payload(company: company) }
      expect(payload["categories"].map { |c| c["name"] }).to eq(%w[Zeta Alpha Beta])
      expect(payload["tasks"].map { |t| t["name"] }).to eq([ "First by position", "Second by name" ])
    end

    it "records a merge with the client it now belongs to" do
      refresh_practice_choices!(company)
      feed = work_choices_feed(revision: "rev-2")
      feed["clients"][1].merge!("status" => "merged", "status_effective_at" => "2026-12-01T03:00:00Z", "merged_into_client_id" => 1, "current_client_id" => 1)

      refresh_practice_choices!(company, feed)

      row = practice_choice(company, "client", 2)
      expect(row).to have_attributes(status: "merged", merged_into_source_id: 1, current_source_id: 1)
      expect(row.status_effective_at).to eq(Time.utc(2026, 12, 1, 3))
      expect(row.current_replacement.name).to eq("Internal – Cornerstone")
    end

    it "keeps the last good catalog and records the reason when Tax can't be reached" do
      refresh_practice_choices!(company)
      failing = Class.new { def fetch = raise(TaxWorkHours::Error.new("network", "Timeout")) }.new

      expect do
        in_company { described_class::Sync.new(company: company, client: failing).call }
      end.to raise_error(TaxWorkHours::Error)

      in_company do
        expect(TimekeepingPracticeChoiceSync.for(company)).to have_attributes(status: "failed", last_error_code: "network", catalog_revision: "rev-1")
        expect(described_class.staff_payload(company: company)["clients"].size).to eq(2)
      end
    end

    it "refuses a malformed feed without touching stored choices" do
      refresh_practice_choices!(company)
      client = TaxWorkHours::ChoicesClient.new(configuration: TaxWorkHours::Configuration.new(base_url: "http://localhost:1", secret: "s"))
      bad = { "schema_version" => "1.0", "catalog_revision" => "x", "clients" => [ { "id" => "nope" } ], "categories" => [], "tasks" => [] }.to_json

      expect { client.send(:parse, bad) }.to raise_error(TaxWorkHours::Error, /client 1 is incomplete/)
      expect(in_company { TimekeepingPracticeChoice.where(company_id: company.id).count }).to eq(5)
    end

    it "keeps one company's choices out of another's" do
      refresh_practice_choices!(company)
      refresh_practice_choices!(other_company, work_choices_feed(revision: "rev-9", clients: [
        { "id" => 1, "name" => "Other Co", "client_type" => "business", "system_kind" => nil, "status" => "active",
          "status_effective_at" => nil, "merged_into_client_id" => nil, "current_client_id" => 1 }
      ]))

      expect(in_company(other_company) { described_class.staff_payload(company: other_company)["clients"].map { |c| c["name"] } }).to eq([ "Other Co" ])
      expect(in_company { described_class.staff_payload(company: company)["clients"].size }).to eq(2)
    end
  end

  describe ".staff_payload" do
    it "is nil until the company has refreshed once" do
      expect(in_company { described_class.staff_payload(company: company) }).to be_nil
    end

    it "offers only active choices, internal client first, and flags a catalog that hasn't refreshed lately" do
      feed = work_choices_feed
      feed["clients"] << { "id" => 3, "name" => "Zed Co", "client_type" => "business", "system_kind" => nil, "status" => "archived",
                           "status_effective_at" => nil, "merged_into_client_id" => nil, "current_client_id" => nil }
      refresh_practice_choices!(company, feed)

      payload = in_company { described_class.staff_payload(company: company) }
      expect(payload["clients"].map { |c| c["name"] }).to eq([ "Internal – Cornerstone", "Alpha Co" ])
      expect(payload["clients"].first).to include("internal" => true)
      expect(payload["catalog"]).to include("revision" => "rev-1", "stale" => false)

      stale = nil
      travel_to(2.days.from_now) { stale = in_company { described_class.staff_payload(company: company) } }
      expect(stale["catalog"]["stale"]).to be(true)
      expect(stale["clients"].size).to eq(2)
    end
  end

  describe ".validate_selection!" do
    before { refresh_practice_choices!(company) }

    it "accepts a client alone, a client with category and task, and the internal client with an internal category" do
      expect(select!(client: 2)).to have_attributes(client: have_attributes(name: "Alpha Co"), category: nil, task: nil, catalog_revision: "rev-1")
      expect(select!(client: 2, category: 10, task: 20)).to have_attributes(task: have_attributes(name: "Bank reconciliation"))
      expect(select!(client: 1, category: 11)).to have_attributes(client: have_attributes(system_kind: "internal"))
    end

    it "treats no pick as nothing to record" do
      expect(in_company { described_class.validate_selection!(company: company, client_id: nil) }).to be_nil
    end

    it "needs a client, and a category before a task" do
      category = practice_choice(company, "category", 10)
      task = practice_choice(company, "task", 20)

      expect { in_company { described_class.validate_selection!(company: company, client_id: nil, category_id: category.id) } }
        .to raise_error(described_class::ValidationError) { |e| expect(e.code).to eq("client_required") }
      client = practice_choice(company, "client", 2)
      expect { in_company { described_class.validate_selection!(company: company, client_id: client.id, task_id: task.id) } }
        .to raise_error(described_class::ValidationError) { |e| expect(e.code).to eq("category_required_for_task") }
    end

    it "refuses a task from another category and a category that doesn't fit the client" do
      refresh_practice_choices!(company, work_choices_feed(revision: "rev-2").tap do |feed|
        feed["tasks"] << { "id" => 21, "category_id" => 11, "name" => "Weekly sync", "is_active" => true, "position" => 1 }
      end)

      expect { select!(client: 2, category: 10, task: 21) }
        .to raise_error(described_class::ValidationError) { |e| expect(e.code).to eq("invalid_work_choice") }
      expect { select!(client: 2, category: 11) }
        .to raise_error(described_class::ValidationError) { |e| expect(e.code).to eq("category_not_for_client") }
      expect { select!(client: 1, category: 10) }
        .to raise_error(described_class::ValidationError) { |e| expect(e.code).to eq("category_not_for_client") }
    end

    it "refuses a choice that belongs to another company or another kind" do
      refresh_practice_choices!(other_company)
      foreign = practice_choice(other_company, "client", 2)
      client = practice_choice(company, "client", 2)

      expect { in_company { described_class.validate_selection!(company: company, client_id: foreign.id) } }
        .to raise_error(described_class::ValidationError) { |e| expect(e.code).to eq("invalid_work_choice") }
      expect { in_company { described_class.validate_selection!(company: company, client_id: client.id, category_id: client.id) } }
        .to raise_error(described_class::ValidationError) { |e| expect(e.code).to eq("invalid_work_choice") }
    end

    it "refuses an archived client, category or task instead of swapping or dropping it" do
      feed = work_choices_feed(revision: "rev-2")
      feed["clients"][1]["status"] = "archived"
      feed["categories"][0]["is_active"] = false
      refresh_practice_choices!(company, feed)

      expect { select!(client: 2) }
        .to raise_error(described_class::ConflictError) { |e|
          expect(e.code).to eq("work_choice_retired")
          expect(e.details).to include("kind" => "client", "name" => "Alpha Co", "status" => "archived")
        }
      expect { select!(client: 1, category: 10) }
        .to raise_error(described_class::ConflictError) { |e| expect(e.code).to eq("work_choice_retired") }
    end

    it "refuses a merged client and names the client it was merged into" do
      feed = work_choices_feed(revision: "rev-2")
      feed["clients"][1].merge!("status" => "merged", "merged_into_client_id" => 1, "current_client_id" => 1)
      refresh_practice_choices!(company, feed)

      expect { select!(client: 2) }.to raise_error(described_class::ConflictError) do |e|
        expect(e.code).to eq("work_choice_merged")
        expect(e.details["replacement"]).to include("name" => "Internal – Cornerstone")
      end
    end

    it "is unavailable until the company has refreshed" do
      expect { in_company(other_company) { described_class.validate_selection!(company: other_company, client_id: 1) } }
        .to raise_error(described_class::ConflictError) { |e| expect(e.code).to eq("work_choices_unavailable") }
    end
  end

  describe "admin_payload" do
    it "lists every status, how Tax retired each choice, and says Tax is where choices are edited" do
      feed = work_choices_feed
      feed["clients"][1].merge!("status" => "merged", "merged_into_client_id" => 1, "current_client_id" => 1)
      feed["categories"][1]["is_active"] = false
      refresh_practice_choices!(company, feed)

      payload = in_company { described_class.admin_payload(company: company) }

      expect(payload["master"]["name"]).to eq("Cornerstone Tax")
      expect(payload["catalog"]).to include("status" => "succeeded", "revision" => "rev-1")
      choices = payload["choices"].index_by { |c| [ c["kind"], c["name"] ] }
      expect(choices[[ "client", "Alpha Co" ]]).to include("status" => "merged", "merged_into" => a_hash_including("name" => "Internal – Cornerstone"))
      expect(choices[[ "category", "Meetings with Dafne" ]]).to include("status" => "archived", "internal" => true)
      expect(choices[[ "task", "Bank reconciliation" ]]["category_id"]).to eq(practice_choice(company, "category", 10).id.to_s)
    end
  end

  describe "only the organization's practice company" do
    # In the same organization as the practice company, with Phone clock on.
    let(:sibling) { demo_company_for(organization, "pc-svc-sibling") }

    before do
      refresh_practice_choices!(company)
      enable_phone_clock!(sibling)
    end

    it "is true for the designated company and false for a sibling, another organization's company and nil" do
      expect(described_class.practice_company?(company)).to be(true)
      expect(described_class.practice_company?(sibling)).to be(false)
      expect(described_class.practice_company?(other_company)).to be(false)
      expect(described_class.practice_company?(nil)).to be(false)
    end

    it "follows the organization's setting: a company the setting no longer names has no choices" do
      designate_practice_company!(sibling)

      expect(described_class.practice_company?(company)).to be(false)
      expect(in_company { described_class.staff_payload(company: company) }).to be_nil
    end

    it "offers a sibling nothing, even when it holds rows from an earlier refresh" do
      in_company(sibling) do
        TimekeepingPracticeChoiceSync.create!(company: sibling, status: "succeeded", catalog_revision: "old", last_attempted_at: Time.current, last_succeeded_at: Time.current)
        expect(described_class.staff_payload(company: sibling)).to be_nil
      end
    end

    it "refuses a sibling's pick as unavailable rather than serving the practice company's choices" do
      pick = practice_choice(company, "client", 2)

      expect { in_company(sibling) { described_class.validate_selection!(company: sibling, client_id: pick.id) } }
        .to raise_error(described_class::ConflictError) { |e| expect(e.code).to eq("work_choices_unavailable") }
    end

    it "refuses to refresh a sibling, fetches nothing and writes nothing" do
      fetched = false
      client = Class.new { define_method(:fetch) { fetched = true } }.new

      expect { in_company(sibling) { described_class::Sync.new(company: sibling, client: client).call } }
        .to raise_error(described_class::NotPracticeCompany) { |e| expect(e.code).to eq("practice_company_only") }
      # Payload given up front takes the same path.
      expect { in_company(sibling) { described_class::Sync.new(company: sibling).call(payload: work_choices_feed) } }
        .to raise_error(described_class::NotPracticeCompany)

      expect(fetched).to be(false)
      in_company(sibling) do
        expect(TimekeepingPracticeChoice.where(company_id: sibling.id)).to be_empty
        expect(TimekeepingPracticeChoiceSync.for(sibling)).to be_nil
      end
    end

    it "still raises Tax's error, without a failed-attempt row, when the company stops being the practice company during the request" do
      lose_status = -> { designate_practice_company!(sibling) }
      failing = Class.new do
        define_method(:fetch) do
          lose_status.call
          raise TaxWorkHours::Error.new("network", "Timeout")
        end
      end.new
      before_status = in_company { TimekeepingPracticeChoiceSync.for(company).attributes }

      expect { in_company { described_class::Sync.new(company: company, client: failing).call } }.to raise_error(TaxWorkHours::Error)
      expect(in_company { TimekeepingPracticeChoiceSync.for(company).attributes }).to eq(before_status)
    end

    it "refuses a refresh once Phone clock is off" do
      in_company do
        latest = CompanyModuleSwitch.open.find_by!(company: company, key: Timekeeping::PhoneClock::SWITCH_KEY)
        admin = create(:user, role: :org_admin, organization: organization, company: company)
        ModuleSwitch.turn_off!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: latest.id, reason: "Pause")
      end

      expect { in_company { described_class::Sync.new(company: company, client: feed_client(work_choices_feed(revision: "rev-9"))).call } }
        .to raise_error(ModuleSwitch::Off)
      expect(practice_choice(company, "client", 2).last_seen_revision).to eq("rev-1")
    end
  end

  describe "locking" do
    def sql_during
      statements = []
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| statements << payload[:sql] }
      yield
      statements
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber)
    end

    def index_of(statements, pattern)
      statements.index { |sql| sql.match?(pattern) } or raise "no statement matching #{pattern.inspect} in:\n#{statements.join("\n")}"
    end

    before { refresh_practice_choices!(company) }

    it "locks organization, company, switch, ledger and then the choices in ascending id order when refreshing" do
      statements = sql_during { refresh_practice_choices!(company, work_choices_feed(revision: "rev-2")) }

      order = [
        /FROM "organizations".*FOR SHARE/m, /FROM "companies".*FOR SHARE/m, /FROM "company_module_switches".*FOR SHARE/m,
        /FROM "timekeeping_practice_choice_syncs".*FOR UPDATE/m, /FROM "timekeeping_practice_choices".*ORDER BY "timekeeping_practice_choices"."id" ASC.*FOR UPDATE/m
      ].map { |pattern| index_of(statements, pattern) }
      expect(order).to eq(order.sort)
      expect(order.uniq.size).to eq(5)
    end

    it "share-locks the ledger first and then every pick in one ascending id statement when a clock-in checks its pick" do
      picks = [ practice_choice(company, "task", 20), practice_choice(company, "client", 2), practice_choice(company, "category", 10) ]
      statements = sql_during do
        in_company do
          described_class.validate_selection!(company: company, client_id: picks[1].id, category_id: picks[2].id, task_id: picks[0].id)
        end
      end

      ledger = index_of(statements, /FROM "timekeeping_practice_choice_syncs".*FOR SHARE/m)
      choices = statements.each_index.select { |i| statements[i].match?(/FROM "timekeeping_practice_choices".*FOR SHARE/m) }
      expect(choices.size).to eq(1)
      expect(ledger).to be < choices.first
      expect(statements[choices.first]).to match(/ORDER BY "timekeeping_practice_choices"."id" ASC/)
    end
  end

  describe "queries" do
    def choice_selects
      count = 0
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        count += 1 if payload[:sql].match?(/FROM "timekeeping_practice_choices"/)
      end
      yield
      count
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber)
    end

    def big_feed(tasks:, merged:)
      feed = work_choices_feed(revision: "rev-big")
      merged.times do |i|
        feed["clients"] << { "id" => 100 + i, "name" => "Merged #{i}", "client_type" => "business", "system_kind" => nil, "status" => "merged",
                             "status_effective_at" => nil, "merged_into_client_id" => 2, "current_client_id" => 2 }
      end
      tasks.times { |i| feed["tasks"] << { "id" => 200 + i, "category_id" => 10, "name" => "Task #{i}", "is_active" => true, "position" => i } }
      feed
    end

    it "reads the choices the same number of times however many tasks and merged clients there are" do
      refresh_practice_choices!(company)
      small = in_company { choice_selects { described_class.admin_payload(company: company) } }

      refresh_practice_choices!(company, big_feed(tasks: 30, merged: 20))
      big_admin = in_company { choice_selects { described_class.admin_payload(company: company) } }
      big_staff = in_company { choice_selects { described_class.staff_payload(company: company) } }

      expect(big_admin).to eq(small)
      expect(big_staff).to eq(1)
    end
  end
end
