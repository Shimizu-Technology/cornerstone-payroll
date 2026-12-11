# frozen_string_literal: true

require "json"

namespace :operations do
  namespace :tax_document_scanner do
    desc "Run a read-only in-memory GuardDuty outage drill verifying ClientDocumentScanner::TransientError (no ENV/DB/AWS mutation)"
    task outage_drill: :environment do
      result = TaxDocumentScannerOutageDrill.new.call
      puts JSON.generate(result)
      abort "Tax document scanner outage drill failed." unless result[:passed]
    end
  end

  namespace :tax_document_storage do
    desc "Run an end-to-end clean upload, scan, vault promotion, download, and cleanup smoke test on a DEMO organization only"
    task :demo_smoke_test, [ :organization_id ] => :environment do |_task, args|
      org_id = args[:organization_id].presence || ENV["ORGANIZATION_ID"].presence
      timeout_seconds = Integer(ENV.fetch("SMOKE_TIMEOUT_SECONDS", TaxDocumentDemoSmokeTest::DEFAULT_TIMEOUT_SECONDS.to_s), 10)
      result = TaxDocumentDemoSmokeTest.new(
        organization_id: org_id,
        timeout_seconds: timeout_seconds
      ).call
      puts JSON.generate(result)
      abort "Tax document storage demo smoke test failed." unless result[:passed]
    end
  end
end
