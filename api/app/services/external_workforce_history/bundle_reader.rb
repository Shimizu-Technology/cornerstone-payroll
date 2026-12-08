# frozen_string_literal: true

module ExternalWorkforceHistory
  # Reads a v1 bundle directory: manifest.json plus the chunk files it lists.
  # Chunks are read one at a time so a large export never loads all at once.
  class BundleReader
    MANIFEST = "manifest.json"
    MAX_FILE_BYTES = 256.megabytes

    attr_reader :directory

    def initialize(directory)
      @directory = File.realpath(directory.to_s)
      raise Error.new("bundle_missing", "The bundle directory does not exist.", status: :not_found) unless File.directory?(@directory)
    rescue Errno::ENOENT, Errno::EACCES
      raise Error.new("bundle_missing", "The bundle directory does not exist or cannot be read.", status: :not_found)
    end

    def manifest
      @manifest ||= read_json(MANIFEST)
    end

    def chunk(path)
      read_json(path)
    end

    private

    def read_json(name)
      path = File.expand_path(name, directory)
      unless File.dirname(path) == directory && File.file?(path) && !File.symlink?(path)
        raise Error.new("bundle_file_missing", "Bundle file #{name} is missing.", status: :not_found)
      end
      raise Error.new("bundle_file_too_large", "Bundle file #{name} is too large.") if File.size(path) > MAX_FILE_BYTES

      bytes = File.binread(path).force_encoding(Encoding::UTF_8)
      raise Error.new("bundle_file_invalid", "Bundle file #{name} is not valid UTF-8.") unless bytes.valid_encoding?

      JSON.parse(bytes)
    rescue JSON::ParserError
      raise Error.new("bundle_file_invalid", "Bundle file #{name} is not valid JSON.")
    end
  end
end
