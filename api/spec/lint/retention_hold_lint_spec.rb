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
# - Code anywhere in app or lib that calls the object store's delete API
#   itself (an AWS SDK delete_object or delete_objects in any argument order,
#   batch_delete!, bucket.object(key).delete, delete_prefixed, an ActiveStorage
#   purge or purge_later) must call RetentionHold too. Every other service
#   deletes through one of the adapters that do (R2StorageService#delete,
#   TaxDocumentStorage#delete, StagingS3Service#delete), which refuse a held
#   key whoever asks.
module RetentionHoldLint
  # The object store's own delete API: an SDK delete_object(s) with any of its
  # keywords in any order (with or without parentheses), a resource
  # batch_delete! or object(...).delete, delete_prefixed, ActiveStorage purge.
  SDK_DELETE = Regexp.union(
    /\.delete_objects?(?:\s*\(|\s+)(?=[^\n]*\b(?:bucket|key|delete):)/,
    /\.batch_delete!/,
    /\.object\([^)]*\)\s*&?\.delete\b/,
    /\.delete_prefixed\b/,
    /\.purge(?:_later)?(?![\w!?])/
  )
  # A storage delete as a job writes it: storage.delete(key) or storage.delete key,
  # @storage.delete, R2StorageService.new.delete, (storage || R2StorageService.new).delete,
  # delete_object(s), and the SDK calls above.
  JOB_DELETE = Regexp.union(
    /(?:\b|@)\w*storage\w*\s*&?\.delete(?:\s*\(|[ \t]+[\w@:"'])/i,
    /(?:R2StorageService|TaxDocumentStorage)(?:\.new)?\)?\s*&?\.delete\b/,
    /\bdelete_objects?\b/,
    SDK_DELETE
  )
  # A local name for a storage adapter: r2 = R2StorageService.new, then r2.delete.
  STORAGE_ALIAS = /\b([a-z_]\w*)\s*\|{0,2}=\s*\(?\s*(?:R2StorageService|TaxDocumentStorage|ActiveStorage::Blob\.service)\b/
  CHECK = /\bRetentionHold\.(?:held\?|refuse_delete!|refuse_delete_prefix!)\s*\(/

  module_function

  def code(path)
    File.readlines(path, encoding: "UTF-8").reject { |line| line.lstrip.start_with?("#") }.join
  end

  def deletes?(source, pattern, aliases:)
    return true if source.match?(pattern)
    return false unless aliases

    source.scan(STORAGE_ALIAS).flatten.uniq.any? do |name|
      source.match?(/\b#{Regexp.escape(name)}\s*&?\.delete(?:\s*\(|[ \t]+[\w@:"'])/)
    end
  end

  # Files under root whose code deletes stored objects but never calls RetentionHold.
  # aliases: also count r2 = R2StorageService.new; r2.delete (jobs only: app code
  # deleting through those adapters is refused by the adapter itself).
  def unchecked(root, glob, pattern, aliases: false)
    Dir[File.join(root, glob)].sort.filter_map do |path|
      source = code(path)
      next unless deletes?(source, pattern, aliases: aliases)
      next if source.match?(CHECK)

      Pathname(path).relative_path_from(Pathname(root)).to_s
    end
  end

  def unchecked_jobs(root, delegated: {})
    unchecked(root, "app/jobs/**/*.rb", JOB_DELETE, aliases: true) + delegated.filter_map do |job, model|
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
    expect(adapters).to include("app/services/r2_storage_service.rb", "app/services/tax_document_storage.rb",
      "app/services/client_document_scanner/guard_duty_adapter.rb")
    # The staging ActiveStorage service deletes through S3Service (super), so it checks explicitly.
    expect(RetentionHoldLint.code(File.join(root, "lib/active_storage/service/staging_s3_service.rb")).scan(RetentionHoldLint::CHECK).size).to eq(2)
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

    it "fails every other spelling of a delete in a job without the check" do
      {
        "paren_less" => "def perform(key) = storage.delete key",
        "aliased" => "def perform(key)\n    r2 = R2StorageService.new\n    r2.delete(key)\n  end",
        "aliased_memo" => "def perform(key)\n    @r2 ||= TaxDocumentStorage.new\n    r2 = @r2\n    store = TaxDocumentStorage.new\n    store.delete key\n  end",
        "sdk_reordered" => "def perform(key) = client.delete_object(key: key, bucket: 'b')",
        "sdk_batch" => "def perform(keys) = client.delete_objects(delete: { objects: keys }, bucket: 'b')",
        "batch" => "def perform(prefix) = bucket.objects(prefix: prefix).batch_delete!",
        "object_delete" => "def perform(key) = bucket.object(key).delete",
        "prefixed" => "def perform(prefix) = ActiveStorage::Blob.service.delete_prefixed(prefix)",
        "purge" => "def perform(id) = Upload.find(id).file.purge",
        "purge_later" => "def perform(id) = Upload.find(id).file.purge_later"
      }.each do |name, body|
        write("app/jobs/#{name}_job.rb", "class #{name.camelize}Job < ApplicationJob\n  #{body}\nend\n")
      end
      write("app/jobs/hash_job.rb", "class HashJob < ApplicationJob\n  def perform(h) = h.delete :k\nend\n")
      write("app/jobs/purge_bang_job.rb", "class PurgeBangJob < ApplicationJob\n  def perform(s) = s.purge!\nend\n")

      expect(RetentionHoldLint.unchecked_jobs(@tree)).to match_array(
        %w[paren_less aliased aliased_memo sdk_reordered sdk_batch batch object_delete prefixed purge purge_later].map { |name| "app/jobs/#{name}_job.rb" }
      )
    end

    it "fails every SDK or ActiveStorage delete in app or lib without the check" do
      {
        "app/services/reordered.rb" => "client.delete_object(key: key, bucket: 'b')",
        "app/services/paren_less.rb" => "client.delete_object bucket: 'b', key: key",
        "app/services/batch.rb" => "client.delete_objects(delete: { objects: keys }, bucket: 'b')",
        "lib/resource_batch.rb" => "bucket.objects(prefix: p).batch_delete!",
        "lib/resource_object.rb" => "bucket.object(key).delete",
        "lib/prefixed.rb" => "service.delete_prefixed(prefix)",
        "app/models/purges.rb" => "record.file.purge",
        "app/controllers/purges_later.rb" => "record.file.purge_later"
      }.each { |path, line| write(path, "class X\n  def drop = #{line}\nend\n") }
      write("app/services/wrapper.rb", "class Wrapper\n  def delete_object(key) = @storage.delete(key)\n  def drop(key) = delete_object(key)\nend\n")
      write("app/services/checked_prefix.rb", <<~RUBY)
        class CheckedPrefix
          def drop(prefix)
            CertifiedPayroll::RetentionHold.refuse_delete!(prefix)
            bucket.objects(prefix: prefix).batch_delete!
          end
        end
      RUBY

      expect(RetentionHoldLint.unchecked_adapters(@tree)).to eq(%w[
        app/controllers/purges_later.rb app/models/purges.rb app/services/batch.rb app/services/paren_less.rb
        app/services/reordered.rb lib/prefixed.rb lib/resource_batch.rb lib/resource_object.rb
      ])
    end
  end
end
