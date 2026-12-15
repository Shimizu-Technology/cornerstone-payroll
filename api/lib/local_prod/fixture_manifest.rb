# frozen_string_literal: true

require "digest"
require "pathname"

module LocalProd
  # The closed list of files allowed to run or supply data while the local
  # production copy seeds its fictional data: ops/local-prod/fixtures.lock.
  #
  # Each line is "<kind> <sha256 or -> <path or key>", paths relative to the
  # repository root:
  # - seed: run by local_prod:synthetic:seed, in this order;
  # - seed-dep: loaded or required by a seed file;
  # - data: application files whose values the seeds and bootstrap write;
  # - bootstrap: ops/local-prod/bootstrap.rb;
  # - terms: the Employee App Terms and Privacy Notice files bootstrap records;
  # - code: reviewed code-only application files a synthetic seed autoloads
  #   (not hashed; the autoload trace spec keeps the list closed);
  # - employer: demo fixture keys of the employee-app employers smoke checks.
  #
  # verify! checks every hash before anything is seeded, then scans each seed
  # file for load/require of paths under db/ that the manifest doesn't list.
  class FixtureManifest
    class Refused < StandardError; end

    Entry = Data.define(:kind, :sha256, :path)

    LOCK_PATH = "ops/local-prod/fixtures.lock"
    HASHED_KINDS = %w[seed seed-dep data bootstrap terms].freeze
    KINDS = (HASHED_KINDS + %w[code employer]).freeze
    SCANNED_KINDS = %w[seed seed-dep].freeze
    SHA256 = /\A[0-9a-f]{64}\z/
    # A load/require statement (at the start of a line or after a semicolon).
    LOAD_CALL = /(?:\A|;\s*)(load|require|require_relative)\b\s*\(?\s*(.*)\z/
    ROOT_JOIN = /\ARails\.root\.join\(\s*(["'])([^"'\#]+)\1\s*\)/
    STRING = /\A(["'])([^"'\#]+)\1/

    def self.load(repo_root: Rails.root.parent)
      root = Pathname(repo_root)
      new(repo_root: root, text: root.join(LOCK_PATH).read)
    end

    attr_reader :repo_root, :entries

    def initialize(repo_root:, text:)
      @repo_root = Pathname(repo_root)
      @entries = parse(text)
    end

    def of(kind) = entries.select { |entry| entry.kind == kind }
    def seeds = of("seed")
    def terms = of("terms")
    def employer_keys = of("employer").map(&:path)
    def data_paths = of("data").map(&:path)
    def code_paths = of("code").map(&:path)
    def hashed = entries.select { |entry| HASHED_KINDS.include?(entry.kind) }
    def listed?(path) = hashed.any? { |entry| entry.path == path }

    # Every hash, then the closed-list scan. Raises before anything is loaded.
    def verify!
      hashed.each do |entry|
        actual = Digest::SHA256.hexdigest(file!(entry.path).binread)
        raise Refused, "#{entry.path} does not match #{LOCK_PATH} (#{entry.kind})" unless actual == entry.sha256
      end
      of_kinds(SCANNED_KINDS).each { |entry| scan!(entry) }
      self
    end

    # The repository-relative path a load/require argument names, or nil for a
    # library require. Raises for anything it can't resolve.
    def resolve_load(method, argument, from:)
      argument = argument.strip
      if (match = argument.match(ROOT_JOIN))
        path = "api/#{match[2]}"
      elsif (match = argument.match(STRING))
        path = match[2]
        if method == "require_relative"
          path = Pathname(from).dirname.join(path).cleanpath.to_s
        elsif !path.start_with?("db/", "./db/")
          return nil
        else
          path = "api/#{path.delete_prefix('./')}"
        end
      else
        raise Refused, "#{from} calls #{method} with an argument the manifest check can't resolve: #{argument[0, 80]}"
      end
      path.end_with?(".rb") || method == "load" ? path : "#{path}.rb"
    end

    # The lock with every hashed entry's current SHA-256 (local_prod:synthetic:relock).
    def relocked_text(text)
      text.lines.map do |line|
        kind, sha, path = line.split
        next line unless HASHED_KINDS.include?(kind) && sha && path

        line.sub(sha, Digest::SHA256.hexdigest(file!(path).binread))
      end.join
    end

    def file!(path)
      full = repo_root.join(path)
      raise Refused, "#{path} is missing" unless full.file?
      raise Refused, "#{path} is a symlink" if full.symlink?
      unless full.realpath.to_s.start_with?("#{repo_root.realpath}/")
        raise Refused, "#{path} is outside the repository"
      end
      full
    end

    private

    def of_kinds(kinds) = entries.select { |entry| kinds.include?(entry.kind) }

    def parse(text)
      text.lines.filter_map.with_index(1) do |line, number|
        line = line.strip
        next if line.empty? || line.start_with?("#")

        kind, sha, path, extra = line.split
        raise Refused, "#{LOCK_PATH}:#{number} is not \"<kind> <sha256|-> <path>\"" if path.nil? || extra
        raise Refused, "#{LOCK_PATH}:#{number} has unknown kind #{kind}" unless KINDS.include?(kind)
        if HASHED_KINDS.include?(kind)
          raise Refused, "#{LOCK_PATH}:#{number} needs a SHA-256" unless sha.match?(SHA256)
        elsif sha != "-"
          raise Refused, "#{LOCK_PATH}:#{number} (#{kind}) is not hashed; use -"
        end
        if kind != "employer" && (path.start_with?("/") || path.split("/").intersect?([ "", ".", ".." ]))
          raise Refused, "#{LOCK_PATH}:#{number} needs a plain repository-relative path"
        end
        Entry.new(kind: kind, sha256: sha, path: path)
      end.tap do |entries|
        duplicates = entries.group_by { |entry| [ entry.kind == "employer", entry.path ] }.select { |_, group| group.size > 1 }
        raise Refused, "#{LOCK_PATH} lists #{duplicates.keys.map(&:last).join(', ')} more than once" if duplicates.any?
      end
    end

    def scan!(entry)
      file!(entry.path).each_line.with_index(1) do |line, number|
        code = line.strip
        next if code.start_with?("#")
        next unless (match = code.match(LOAD_CALL))

        path = resolve_load(match[1], match[2], from: entry.path)
        next if path.nil? || listed?(path)

        raise Refused, "#{entry.path}:#{number} loads #{path}, which #{LOCK_PATH} doesn't list"
      end
    end
  end
end
