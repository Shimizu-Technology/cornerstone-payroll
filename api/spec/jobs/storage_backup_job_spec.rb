# frozen_string_literal: true

require "rails_helper"
require "yaml"

RSpec.describe StorageBackupJob do
  it "declares exempt_tables_only RLS mode so it does not hold a tenant scope DB connection" do
    expect(described_class.rls_mode).to eq(:exempt_tables_only)
  end

  it "delegates execution to StorageBackupService" do
    service = instance_double(StorageBackupService, call: true)
    expect(StorageBackupService).to receive(:new).and_return(service)
    expect(service).to receive(:call)

    described_class.perform_now
  end

  it "is scheduled daily in config/recurring.yml for production" do
    config = YAML.load_file(Rails.root.join("config/recurring.yml"))
    entry = config.dig("production", "backup_storage_documents")

    expect(entry).to include(
      "class" => "StorageBackupJob",
      "queue" => "default",
      "schedule" => "30 3 * * * Pacific/Guam"
    )
  end
end
