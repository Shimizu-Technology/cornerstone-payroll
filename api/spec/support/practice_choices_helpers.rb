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

  # Makes the company its organization's practice company, the only company
  # that gets Tax's client list. Phone clock is demo-only for now and a practice
  # company must be live, so a spec's demo company can't be one by the real
  # rules: this saves the setting and treats that company as live for it, and
  # nothing else.
  def designate_practice_company!(company)
    setting = ClientProfitabilitySetting.for(company.organization)
    setting.practice_company = company
    setting.save!(validate: false)
    allow_any_instance_of(ClientProfitabilitySetting).to receive(:effective_practice_company) do |record|
      record.practice_company if record.practice_company&.organization_id == record.organization_id
    end
  end

  # Phone clock on for a demo company, without the admin flow.
  def enable_phone_clock!(company)
    return if TenantScope.with_company(company.id) { ModuleSwitch.on?(company, Timekeeping::PhoneClock::SWITCH_KEY) }

    admin = create(:user, role: :org_admin, organization: company.organization, company: company)
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
    end
  end

  # A demo company as the phone clock specs build them.
  def demo_company_for(organization, slug)
    create(:company, organization: organization, payroll_environment: "live", demo: true, subdomain_slug: "#{slug}-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => slug })
  end

  def refresh_practice_choices!(company, feed = work_choices_feed, actor: nil, designate: true)
    designate_practice_company!(company) if designate
    enable_phone_clock!(company)
    TenantScope.with_company(company.id) do
      Timekeeping::PracticeChoices::Sync.new(company: company, actor: actor, client: feed_client(feed)).call
    end
  end

  def practice_choice(company, kind, source_id)
    TenantScope.with_company(company.id) { TimekeepingPracticeChoice.find_by!(company_id: company.id, kind: kind, source_id: source_id) }
  end

  # Puts the employee in a review group, which a Log my day submission needs
  # so that someone can review it. Safe to call again.
  def assign_review_group!(company, employee, actor)
    TenantScope.with_company(company.id) do
      subject = TimekeepingClockSubject.find_or_create_by!(company: company, employee: employee, subject_kind: "employee")
      next if TimekeepingWorkerAssignment.active.exists?(company_id: company.id, clock_subject_id: subject.id)

      group = TimekeepingReviewGroup.create!(company: company, name: "Work lines #{SecureRandom.hex(3)}", status: "active", created_by_user: actor)
      TimekeepingWorkerAssignment.create!(company: company, clock_subject: subject, employee: employee, review_group: group, version: 1,
        status: "active", assigned_by_user: actor, assigned_at: 2.days.ago)
    end
  end
end

RSpec.configure { |config| config.include PracticeChoicesHelpers }
