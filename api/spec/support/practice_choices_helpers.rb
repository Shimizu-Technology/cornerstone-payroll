# frozen_string_literal: true

# A Work Choices v1 feed as Cornerstone Tax would serve it, for specs that
# refresh a company's practice choices without a network call.
module PracticeChoicesHelpers
  def work_choices_feed(revision: "rev-1", clients: nil, categories: nil, tasks: nil)
    {
      "schema_version" => "1.0",
      "source" => "cornerstone_tax",
      "generated_at" => Time.current.utc.iso8601,
      "catalog_revision" => revision,
      "clients" => clients || [
        { "id" => 1, "name" => "Internal – Cornerstone", "client_type" => "business", "system_kind" => "internal", "status" => "active",
          "status_effective_at" => nil, "merged_into_client_id" => nil, "current_client_id" => 1 },
        { "id" => 2, "name" => "Alpha Co", "client_type" => "business", "system_kind" => nil, "status" => "active",
          "status_effective_at" => nil, "merged_into_client_id" => nil, "current_client_id" => 2 }
      ],
      "categories" => categories || [
        { "id" => 10, "name" => "Bookkeeping", "internal" => false, "system_key" => nil, "color" => nil, "is_active" => true, "position" => 1 },
        { "id" => 11, "name" => "Meetings with Dafne", "internal" => true, "system_key" => "internal_meetings", "color" => nil, "is_active" => true, "position" => 2 }
      ],
      "tasks" => tasks || [
        { "id" => 20, "category_id" => 10, "name" => "Bank reconciliation", "is_active" => true, "position" => 1 }
      ],
      "client_events" => []
    }
  end

  def feed_client(feed)
    Class.new do
      define_method(:initialize) { |payload| @payload = payload }
      define_method(:fetch) { @payload }
    end.new(feed)
  end

  def refresh_practice_choices!(company, feed = work_choices_feed, actor: nil)
    TenantScope.with_company(company.id) do
      Timekeeping::PracticeChoices::Sync.new(company: company, actor: actor, client: feed_client(feed)).call
    end
  end

  def practice_choice(company, kind, source_id)
    TenantScope.with_company(company.id) { TimekeepingPracticeChoice.find_by!(company_id: company.id, kind: kind, source_id: source_id) }
  end
end

RSpec.configure { |config| config.include PracticeChoicesHelpers }
