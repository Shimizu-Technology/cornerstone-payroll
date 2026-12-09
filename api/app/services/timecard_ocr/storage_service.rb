require "fileutils"
require "uri"

module TimecardOcr
  class StorageService
    class << self
      def upload(file_path, key, content_type: "application/octet-stream")
        data = File.binread(file_path)
        stored_key = StagingStoragePolicy.new_key("timecards/#{key}")
        r2.upload(stored_key, data, content_type: content_type)
        StagingStoragePolicy.shared? ? stored_key : key
      end

      # The R2 object key behind a stored image reference: a bare key, a staging
      # key, or a legacy r2:// or https:// URL.
      def storage_key(reference)
        key = normalize_key(reference)
        StagingStoragePolicy.shared? && key.start_with?("staging/") ? key : "timecards/#{key}"
      end

      def download_to_tempfile(reference)
        key = normalize_key(reference)
        data = r2.download(storage_key(reference))
        raise Errno::ENOENT, "File not found in R2: #{key}" unless data

        tmp = Tempfile.new([ "timecard", File.extname(key).presence || ".jpg" ])
        tmp.binmode
        tmp.write(data)
        tmp.rewind
        tmp
      end

      def presigned_url(reference, expires_in: 3600)
        return nil if reference.blank? || StagingOutboundPolicy.staging?

        key = normalize_key(reference)
        r2.signed_url("timecards/#{key}", expires_in: expires_in)
      end

      private

      def r2
        @r2 ||= R2StorageService.new
      end

      def normalize_key(reference)
        return reference unless reference.to_s.start_with?("http://", "https://", "r2://")

        if reference.start_with?("r2://")
          reference.sub(%r{\Ar2://[^/]+/}, "").sub(%r{\Atimecards/}, "")
        else
          uri = URI.parse(reference)
          uri.path.sub(%r{\A/}, "").sub(%r{\Atimecards/}, "")
        end
      end
    end
  end
end
