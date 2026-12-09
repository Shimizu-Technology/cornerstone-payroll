# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe "release_notes rake tasks", type: :model do
  before(:all) do
    Rails.application.load_tasks unless Rake::Task.task_defined?("release_notes:draft")
  end

  let!(:organization) { create(:organization, status: "active") }

  after do
    ENV.delete("ORG_ID")
    ENV.delete("JSON")
    ENV.delete("PUBLISH_STAFF")
  end

  it "runs release_notes:draft idempotently with PUBLISH_STAFF=true while keeping client notes as draft" do
    task = Rake::Task["release_notes:draft"]
    ENV["ORG_ID"] = organization.id.to_s
    ENV["PUBLISH_STAFF"] = "true"
    ENV["JSON"] = [
      {
        external_key: "pr-9001",
        title: "Staff task update",
        what: "Added new export button.",
        why: "Faster monthly exports.",
        audience: "firm_staff",
        category: "new"
      },
      {
        external_key: "pr-9002",
        title: "Client task update",
        what: "Clearer document status badge.",
        why: "Easier to see what is reviewed.",
        audience: "client_portal",
        category: "changed"
      }
    ].to_json

    task.reenable
    expect { task.invoke }.to output(/created=2 skipped=0/).to_stdout

    expect(ReleaseNote.find_by!(organization: organization, external_key: "pr-9001").status).to eq("published")
    expect(ReleaseNote.find_by!(organization: organization, external_key: "pr-9002").status).to eq("draft")

    task.reenable
    expect { task.invoke }.to output(/created=0 skipped=2/).to_stdout
  end

  it "runs release_notes:backfill_earlier_changes idempotently" do
    task = Rake::Task["release_notes:backfill_earlier_changes"]
    ENV["ORG_ID"] = organization.id.to_s

    task.reenable
    expect { task.invoke }.to output(/created=4 skipped=0/).to_stdout

    expect(ReleaseNote.for_organization(organization).summaries.count).to eq(4)

    task.reenable
    expect { task.invoke }.to output(/created=0 skipped=4/).to_stdout

    # Also succeeds when ORG_ID is omitted (uses Organization.active)
    ENV.delete("ORG_ID")
    task.reenable
    expect { task.invoke }.to output(/organizations=.*created=0 skipped=4/).to_stdout
  end

  it "rejects malformed ORG_ID values instead of partially parsing with to_i" do
    draft_task = Rake::Task["release_notes:draft"]
    backfill_task = Rake::Task["release_notes:backfill_earlier_changes"]
    ENV["JSON"] = [
      {
        external_key: "pr-malformed-org",
        title: "Should never be created",
        what: "Invalid ORG_ID guard.",
        why: "Prevents writing to unintended org.",
        audience: "firm_staff"
      }
    ].to_json

    [ "#{organization.id},999", "#{organization.id}oops", "0", "-1", "abc" ].each do |bad_org_id|
      ENV["ORG_ID"] = bad_org_id

      draft_task.reenable
      expect { draft_task.invoke }.to raise_error(SystemExit)
      expect(ReleaseNote.where(organization: organization, external_key: "pr-malformed-org")).to be_empty

      backfill_task.reenable
      expect { backfill_task.invoke }.to raise_error(SystemExit)
      expect(ReleaseNote.for_organization(organization).summaries).to be_empty
    end
  end
end
