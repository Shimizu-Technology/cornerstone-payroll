# frozen_string_literal: true

require "aws-sdk-s3"

module TaxMigration
  # The legacy S3 bucket, read with GET and HEAD only. Give it credentials
  # that can do nothing else (p4.07); this class never asks for more.
  class S3ObjectSource < ObjectSource
    def initialize(bucket:, client:)
      super()
      @bucket = bucket.to_s
      raise ArgumentError, "A legacy document bucket is required" if @bucket.empty?

      @client = client
    end

    def byte_size(key)
      @client.head_object(bucket: @bucket, key: key.to_s).content_length
    rescue Aws::S3::Errors::NotFound, Aws::S3::Errors::NoSuchKey
      nil
    rescue Aws::S3::Errors::ServiceError => error
      raise SourceError, "Legacy document HEAD failed: #{error.class.name}", cause: nil
    end

    def each_chunk(key, &block)
      @client.get_object(bucket: @bucket, key: key.to_s, &block)
      nil
    rescue Aws::S3::Errors::ServiceError => error
      raise SourceError, "Legacy document GET failed: #{error.class.name}", cause: nil
    end

    def inspect
      "#<#{self.class.name} bucket=[FILTERED]>"
    end
  end
end
