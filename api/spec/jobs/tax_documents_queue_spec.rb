# frozen_string_literal: true

require "rails_helper"

# Tax document work runs on its own queue and worker (config/queue.yml), so a
# pile of W-2 season scans can't hold up payroll jobs.
RSpec.describe "Tax documents queue" do
  tax_document_jobs = [ ScanTaxReturnDocumentJob, TaxDocumentBackupJob, TaxDocumentScanRecoveryJob, TaxQuarantineCleanupJob ]

  tax_document_jobs.each do |job_class|
    it "runs #{job_class.name} on the tax_documents queue" do
      expect(job_class.queue_name).to eq(TaxDocumentsQueue::NAME)
      expect(job_class.new.queue_name).to eq("tax_documents")
    end
  end

  it "keeps a scan's backoff retry on the tax_documents queue" do
    expect(ScanTaxReturnDocumentJob.set(wait: 30.seconds).perform_later(1, 1, attempt: 1).queue_name).to eq("tax_documents")
  end

  it "schedules the recurring Tax backup, stuck-scan sweep and quarantine cleanup on the tax_documents queue" do
    recurring = ActiveSupport::ConfigurationFile.parse(Rails.root.join("config/recurring.yml"))
    tasks = recurring.values.select { |value| value.is_a?(Hash) }.reduce({}, :merge)
    tax_tasks = tasks.values.select { |task| task.is_a?(Hash) && tax_document_jobs.map(&:name).include?(task["class"]) }

    expect(tax_tasks.pluck("class")).to contain_exactly("TaxDocumentBackupJob", "TaxDocumentScanRecoveryJob", "TaxQuarantineCleanupJob")
    expect(tax_tasks.pluck("queue")).to all(eq("tax_documents"))
  end

  it "has a production worker that polls the tax_documents queue, even with SOLID_QUEUE_QUEUES set" do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("SOLID_QUEUE_QUEUES").and_return("default, solid_queue_recurring")
    workers = SolidQueue::Configuration.new(skip_recurring: true).configured_processes
      .select { |process| process.kind == :worker }.map(&:attributes)

    expect(workers.map { |worker| Array(worker[:queues]) }).to include([ "tax_documents" ])
  end

  describe TaxDocumentsQueue do
    it "matches the queue by name, by a matching prefix wildcard or by *" do
      expect(%w[tax_documents tax_* tax_doc* * t*].map { |queue| described_class.matches?(queue) }).to all(be(true))
      expect(%w[default tax ocr tax_documents_x payroll_* tax_documents_*].map { |queue| described_class.matches?(queue) }).to all(be(false))
    end
  end
end
