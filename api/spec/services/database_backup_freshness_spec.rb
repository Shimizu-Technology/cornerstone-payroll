# frozen_string_literal: true

require "rails_helper"

RSpec.describe DatabaseBackupFreshness do
  let(:now) { Time.utc(2027, 1, 10, 20) }
  let(:env) do
    { "DEPLOYMENT_ENV" => "production", "BACKUP_S3_BUCKET" => "backups", "BACKUP_S3_REGION" => "us-west-2",
      "BACKUP_S3_ACCESS_KEY_ID" => "id", "BACKUP_S3_SECRET_ACCESS_KEY" => "secret" }
  end
  let(:client) { Aws::S3::Client.new(stub_responses: true) }
  let(:reported) { [] }

  before { allow(Rails.error).to receive(:report) { |error, **| reported << error } }

  def copies(by_month)
    client.stub_responses(:list_objects_v2, lambda { |context|
      { contents: by_month.fetch(context.params[:prefix], []).map { |at, size| { key: "#{context.params[:prefix]}neondb-x.dump.cms", last_modified: at, size: size } } }
    })
  end

  def check(at: now) = described_class.new(env: env, client: client, now: at).call

  it "is quiet when last night's copy is there" do
    copies("db-nightly/2027/01/" => [ [ now - 50.hours, 15_000_000 ], [ now - 3.hours, 15_000_000 ] ])

    expect(check).to have_attributes(status: "fresh", latest_at: now - 3.hours)
    expect(reported).to be_empty
  end

  it "alerts when the newest copy is from the night before" do
    copies("db-nightly/2027/01/" => [ [ now - 27.hours, 15_000_000 ] ])

    expect(check).to have_attributes(status: "stale", reason: "too_old")
    expect(reported).to contain_exactly(an_instance_of(described_class::StaleBackupError))
  end

  it "alerts when there are no copies at all" do
    copies({})

    expect(check).to have_attributes(status: "stale", reason: "none_found")
    expect(reported.size).to eq(1)
  end

  it "alerts when last night's copy is far too small to be the database" do
    copies("db-nightly/2027/01/" => [ [ now - 3.hours, 4_000 ] ])

    expect(check).to have_attributes(status: "stale", reason: "too_small")
    expect(reported.size).to eq(1)
  end

  it "finds the last day's copy from the month before, on the first of a month" do
    first = Time.utc(2027, 2, 1, 2)
    copies("db-nightly/2027/01/" => [ [ first - 9.hours, 15_000_000 ] ])

    expect(check(at: first)).to have_attributes(status: "fresh")
  end

  it "reports a bucket it can't read, without raising" do
    client.stub_responses(:list_objects_v2, "AccessDenied")

    expect(check).to have_attributes(status: "unknown", reason: "could_not_look")
    expect(reported.size).to eq(1)
  end

  it "ignores anything in the folder that isn't a copy" do
    client.stub_responses(:list_objects_v2, { contents: [
      { key: "db-nightly/2027/01/neondb-x.dump.cms", last_modified: now - 3.hours, size: 15_000_000 },
      { key: "db-nightly/2027/01/", last_modified: now - 1.hour, size: 0 }
    ] })

    expect(check).to have_attributes(status: "fresh")
  end

  it "alerts when production has lost a backup setting" do
    result = described_class.new(env: env.merge("BACKUP_S3_BUCKET" => " "), client: client, now: now).call

    expect(result).to have_attributes(status: "unknown", reason: "unconfigured")
    expect(reported.map(&:message)).to contain_exactly(a_string_including("BACKUP_S3_BUCKET"))
  end

  it "does nothing outside production" do
    [ "staging", "rehearsal", "test", nil ].each do |name|
      expect(described_class.new(env: env.merge("DEPLOYMENT_ENV" => name), client: client, now: now).call)
        .to have_attributes(status: "skipped", reason: "contained_environment")
    end
    expect(client.api_requests).to be_empty
    expect(reported).to be_empty
  end
end
