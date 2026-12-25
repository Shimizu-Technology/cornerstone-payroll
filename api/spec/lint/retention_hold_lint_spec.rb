# frozen_string_literal: true

require "rails_helper"
require "tmpdir"

# docs/certified-payroll/BUILD_PLAN.md CP-1.8a, SPEC.md §6 item 4: every code
# path that deletes stored objects asks CertifiedPayroll::RetentionHold first.
#
# - A job (app/jobs) that deletes stored objects must call RetentionHold itself
#   (held? to skip a key, or refuse_delete!). Deleting through a model method
#   counts only if that method calls it (ReleaseNoteScreenshotCleanupJob ->
#   ReleaseNoteScreenshotCleanup#process_now!, listed in DELEGATED_JOBS).
# - A storage adapter that calls the object store's delete API itself (an AWS
#   SDK delete_object or delete_objects, anywhere in app or lib) must call
#   RetentionHold too. Every other service deletes through one of those
#   adapters (R2StorageService#delete, TaxDocumentStorage#delete), which refuse
#   a held key whoever asks.
module RetentionHoldLint
  # A storage delete as a job writes it: storage.delete(, @storage.delete(,
  # R2StorageService.new.delete, (storage || R2StorageService.new).delete,
  # delete_object(s), ActiveStorage purge.
  JOB_DELETE = Regexp.union(
    /(?:\b|@)\w*storage\w*\s*&?\.delete\s*\(/i,
    /(?:R2StorageService|TaxDocumentStorage)(?:\.new)?\)?\s*&?\.delete\b/,
    /\bdelete_objects?\b/,
    /\.purge(?:_later)?\b/
  )
  # The object store's own delete API: an SDK client call with a bucket.
  SDK_DELETE = /\.delete_objects?\s*\(\s*bucket:/
  CHECK = /\bRetentionHold\.(?:held\?|refuse_delete!)\s*\(/

  module_function

  def code(path)
    File.readlines(path, encoding: "UTF-8").reject { |line| line.lstrip.start_with?("#") }.join
  end

  # Files under root whose code matches pattern but never calls RetentionHold.
  def unchecked(root, glob, pattern)
    Dir[File.join(root, glob)].sort.filter_map do |path|
      source = code(path)
      next unless source.match?(pattern)
      next if source.match?(CHECK)

      Pathname(path).relative_path_from(Pathname(root)).to_s
    end
  end

  def unchecked_jobs(root, delegated: {})
    unchecked(root, "app/jobs/**/*.rb", JOB_DELETE) + delegated.filter_map do |job, model|
      job unless code(File.join(root, model)).match?(CHECK)
    end
  end

  def unchecked_adapters(root)
    unchecked(root, "{app,lib}/**/*.rb", SDK_DELETE)
  end
end

RSpec.describe "Retention hold on stored-object deletes" do
  # Jobs that delete only through a model method, and the file that must call RetentionHold.
  DELEGATED_JOBS = {
    "app/jobs/release_note_screenshot_cleanup_job.rb" => "app/models/release_note_screenshot_cleanup.rb"
  }.freeze

  let(:root) { Rails.root.to_s }

  it "finds no job that deletes stored objects without calling RetentionHold" do
    expect(RetentionHoldLint.unchecked_jobs(root, delegated: DELEGATED_JOBS)).to eq([]),
      "A job deletes stored objects without CertifiedPayroll::RetentionHold.held? or refuse_delete! (CP-1.8a)."
  end

  it "finds no storage adapter that calls the object store's delete API without calling RetentionHold" do
    expect(RetentionHoldLint.unchecked_adapters(root)).to eq([]),
      "Code calls the object store's delete API directly without CertifiedPayroll::RetentionHold (CP-1.8a)."
  end

  it "covers the cleanup jobs the spec names and the adapters every other service deletes through" do
    jobs = Dir[File.join(root, "app/jobs/**/*.rb")].select { |path| RetentionHoldLint.code(path).match?(RetentionHoldLint::JOB_DELETE) }
      .map { |path| Pathname(path).relative_path_from(Rails.root).to_s }
    expect(jobs).to include("app/jobs/portal_upload_cleanup_job.rb")
    adapters = Dir[File.join(root, "{app,lib}/**/*.rb")].select { |path| RetentionHoldLint.code(path).match?(RetentionHoldLint::SDK_DELETE) }
      .map { |path| Pathname(path).relative_path_from(Rails.root).to_s }
    expect(adapters).to include("app/services/r2_storage_service.rb", "app/services/tax_document_storage.rb")
    DELEGATED_JOBS.each_value { |model| expect(RetentionHoldLint.code(File.join(root, model))).to match(RetentionHoldLint::CHECK) }
  end

  describe "on a stub tree" do
    around do |example|
      Dir.mktmpdir("retention-hold-lint") do |dir|
        @tree = dir
        example.run
      end
    end

    def write(relative, body)
      path = File.join(@tree, relative)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, body)
    end

    it "fails a new job that deletes without the check, and passes one that checks" do
      write("app/jobs/stale_export_cleanup_job.rb", <<~RUBY)
        class StaleExportCleanupJob < ApplicationJob
          def perform(key)
            R2StorageService.new.delete(key)
          end
        end
      RUBY
      write("app/jobs/checked_cleanup_job.rb", <<~RUBY)
        class CheckedCleanupJob < ApplicationJob
          def perform(key)
            return if CertifiedPayroll::RetentionHold.held?(key)

            storage.delete(key)
          end
        end
      RUBY
      write("app/jobs/commented_cleanup_job.rb", <<~RUBY)
        class CommentedCleanupJob < ApplicationJob
          # CertifiedPayroll::RetentionHold.held?(key) is checked elsewhere.
          def perform(key) = @storage.delete(key)
        end
      RUBY
      write("app/jobs/unrelated_job.rb", "class UnrelatedJob < ApplicationJob\n  def perform(cache) = cache.delete(:k)\nend\n")

      expect(RetentionHoldLint.unchecked_jobs(@tree)).to eq([ "app/jobs/commented_cleanup_job.rb", "app/jobs/stale_export_cleanup_job.rb" ])
    end

    it "fails a delegating job whose model doesn't check, and a raw SDK delete without the check" do
      write("app/jobs/thumb_cleanup_job.rb", "class ThumbCleanupJob < ApplicationJob\n  def perform(id) = ThumbCleanup.find(id).process_now!\nend\n")
      write("app/models/thumb_cleanup.rb", "class ThumbCleanup\n  def process_now! = R2StorageService.new.delete(key)\nend\n")
      write("app/services/raw_bucket.rb", "class RawBucket\n  def drop(key) = client.delete_object(bucket: 'b', key: key)\nend\n")
      write("lib/checked_bucket.rb", <<~RUBY)
        class CheckedBucket
          def drop(key)
            CertifiedPayroll::RetentionHold.refuse_delete!(key)
            client.delete_object(bucket: "b", key: key)
          end
        end
      RUBY

      expect(RetentionHoldLint.unchecked_jobs(@tree, delegated: { "app/jobs/thumb_cleanup_job.rb" => "app/models/thumb_cleanup.rb" }))
        .to eq([ "app/jobs/thumb_cleanup_job.rb" ])
      expect(RetentionHoldLint.unchecked_adapters(@tree)).to eq([ "app/services/raw_bucket.rb" ])
    end
  end
end
