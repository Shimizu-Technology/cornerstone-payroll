# frozen_string_literal: true

require "digest"
require "pathname"
require "prism"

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
  # - fixtures: ops/local-prod/fixtures.json, the managed identities and
  #   timekeeping fixtures bootstrap and the Clerk scripts read;
  # - code: reviewed code-only application files a synthetic seed autoloads
  #   (not hashed; the autoload trace spec keeps the list closed);
  # - employer: demo fixture keys of the employee-app employers smoke checks.
  #
  # verify! checks every hash before anything is seeded, then parses each seed,
  # seed-dep and bootstrap file with Prism and refuses any load, require or
  # require_relative (including Kernel.load and the like, anywhere in the
  # file) of a repository file the manifest doesn't list, any whose path
  # isn't a literal, and any indirect or eval-style call.
  class FixtureManifest
    class Refused < StandardError; end

    Entry = Data.define(:kind, :sha256, :path)

    LOCK_PATH = "ops/local-prod/fixtures.lock"
    HASHED_KINDS = %w[seed seed-dep data bootstrap terms fixtures].freeze
    KINDS = (HASHED_KINDS + %w[code employer]).freeze
    SCANNED_KINDS = %w[seed seed-dep bootstrap].freeze
    SHA256 = /\A[0-9a-f]{64}\z/
    LOADERS = %i[load require require_relative require_dependency autoload].freeze
    # Ways to run code or reach a loader indirectly; none belongs in a seed file.
    INDIRECT = %i[eval instance_eval class_eval module_eval instance_exec class_exec module_exec
                  send public_send __send__ method binding system exec spawn].freeze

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

    # The repository-relative path a loader call names, or nil for a library
    # require (one that names no file in the repository). Raises for anything
    # that isn't a literal path.
    def resolve_load(method, argument, from:)
      literal =
        case argument
        in Prism::StringNode then argument.unescaped
        in Prism::CallNode[name: :join, receiver: Prism::CallNode[name: :root, receiver: Prism::ConstantReadNode[name: :Rails]]]
          join = argument.arguments&.arguments
          raise Refused, "#{from} calls #{method} with a Rails.root.join it can't resolve" unless join&.size == 1 && join.first.is_a?(Prism::StringNode)

          return with_rb(method, "api/#{join.first.unescaped}")
        else
          raise Refused, "#{from} calls #{method} with an argument the manifest check can't resolve: #{argument&.slice.to_s[0, 80]}"
        end
      return with_rb(method, Pathname(from).dirname.join(literal).cleanpath.to_s) if method == :require_relative
      raise Refused, "#{from} calls #{method} with an absolute path" if literal.start_with?("/")

      path = with_rb(method, "api/#{literal.delete_prefix('./')}")
      return path if method == :load || literal.start_with?(".", "db/") || repo_root.join(path).exist? || repo_root.join("api/lib/#{literal}.rb").exist?

      nil
    end

    # The hashed entries whose file no longer matches the lock (local_prod:synthetic:check).
    def stale_entries
      hashed.reject { |entry| repo_root.join(entry.path).file? && Digest::SHA256.file(repo_root.join(entry.path)).hexdigest == entry.sha256 }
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
      result = Prism.parse(file!(entry.path).read)
      raise Refused, "#{entry.path} does not parse" unless result.success?

      walk(result.value) { |node| check_node!(node, entry.path) }
    end

    def walk(node, &block)
      return unless node

      yield node
      node.compact_child_nodes.each { |child| walk(child, &block) }
    end

    def check_node!(node, path)
      case node
      when Prism::SymbolNode
        name = node.unescaped.to_sym
        raise Refused, "#{path}:#{node.location.start_line} refers to :#{name} indirectly" if LOADERS.include?(name) || INDIRECT.include?(name)
      when Prism::CallNode
        return unless kernel_receiver?(node.receiver)

        line = node.location.start_line
        raise Refused, "#{path}:#{line} calls #{node.name}, which a seed file may not use" if INDIRECT.include?(node.name)
        return unless LOADERS.include?(node.name)
        raise Refused, "#{path}:#{line} calls #{node.name}, which a seed file may not use" if %i[require_dependency autoload].include?(node.name)

        target = resolve_load(node.name, node.arguments&.arguments&.first, from: path)
        return if target.nil? || listed?(target)

        raise Refused, "#{path}:#{line} loads #{target}, which #{LOCK_PATH} doesn't list"
      end
    end

    # nil, self, Kernel, ::Kernel or Object: the receivers a loader is called on.
    def kernel_receiver?(receiver)
      case receiver
      when nil, Prism::SelfNode then true
      when Prism::ConstantReadNode then %i[Kernel Object].include?(receiver.name)
      when Prism::ConstantPathNode then receiver.parent.nil? && %i[Kernel Object].include?(receiver.name)
      else false
      end
    end

    def with_rb(method, path) = path.end_with?(".rb") || method == :load ? path : "#{path}.rb"
  end
end
