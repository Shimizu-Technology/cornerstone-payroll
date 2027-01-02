# frozen_string_literal: true

require "rails_helper"
require "yaml"

RSpec.describe DatabaseBackupFreshnessJob do
  it "holds no tenant connection while it looks at the bucket" do
    expect(described_class.rls_mode).to eq(:exempt_tables_only)
  end

  it "runs the check" do
    service = instance_double(DatabaseBackupFreshness, call: true)
    allow(DatabaseBackupFreshness).to receive(:new).and_return(service)

    described_class.perform_now

    expect(service).to have_received(:call)
  end

  it "is scheduled each morning, after the 3 AM copy" do
    entry = YAML.load_file(Rails.root.join("config/recurring.yml")).dig("production", "check_database_backup")

    expect(entry).to include("class" => "DatabaseBackupFreshnessJob", "schedule" => "0 6 * * * Pacific/Guam")
  end
end
