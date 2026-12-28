# frozen_string_literal: true

module CertifiedPayroll
  # The label corrections a non-money revision carries (docs/certified-payroll/
  # BUILD_PLAN.md CP-1.8b path 3, SPEC.md §4.4): a classification's code and
  # name, a wage determination's modification number, and a worker's ID. They
  # never touch an amount. ReportBuilder applies them to the rows it builds, so
  # a rebuild of the revision gives the same labels; they are kept in the
  # snapshot's "revision" block and carried to every later revision.
  #
  # Stored form (always all three keys, each a list in a fixed order):
  #   "classifications"    => [{ "classification_id", "code", "name" }]
  #   "wd_modifications"   => [{ "regime_key", "wd_number", "modification_number", "corrected_modification_number" }]
  #   "worker_identifiers" => [{ "employee_id", "worker_identifier" }]
  # A WD entry is keyed by the modification number the frozen lines carry, so it
  # still applies after the report is rebuilt.
  module RevisionLabels
    KEYS = %w[classifications wd_modifications worker_identifiers].freeze
    ENTRY_KEYS = {
      "classifications" => %w[classification_id code name],
      "wd_modifications" => %w[regime_key wd_number modification_number corrected_modification_number],
      "worker_identifiers" => %w[employee_id worker_identifier]
    }.freeze
    CODE_LIMIT = CertifiedPayrollClassification::STRING_LIMITS.fetch(:code)
    NAME_LIMIT = CertifiedPayrollClassification::STRING_LIMITS.fetch(:name)
    MODIFICATION_LIMIT = CertifiedPayrollWageDetermination::STRING_LIMITS.fetch(:modification_number)
    # The two shapes a WH-347 worker ID takes: the last four SSN digits, or a WorkerId.
    WORKER_ID = /\A(?:XXX-XX-\d{4}|W-[#{WorkerId::ALPHABET}]{8})\z/
    CONTROL = /[[:cntrl:]]/

    module_function

    def empty
      KEYS.index_with { [] }
    end

    # The labels a snapshot's revision block holds, in stored form. Keys are
    # put back in a fixed order: jsonb doesn't keep the order they were
    # written in, and the snapshot digest depends on it.
    def stored(revision)
      labels = revision.is_a?(Hash) ? revision["labels"] : nil
      return empty unless labels.is_a?(Hash)

      KEYS.index_with do |key|
        Array(labels[key]).map { |entry| ENTRY_KEYS.fetch(key).index_with { |field| entry.is_a?(Hash) ? entry[field] : nil } }
      end
    end

    REVISION_KEYS = %w[kind number replaces_report_id replaces_snapshot_sha256 replaces_money_sha256 replaces_record_sha256].freeze

    # A revision block in its fixed key order (see stored).
    def canonical_revision(revision)
      REVISION_KEYS.index_with { |key| revision[key] }.merge("labels" => stored(revision))
    end

    # The operator's edits (API input) checked against the report being
    # revised, as stored entries. Anything that isn't a label is refused, so a
    # non-money revision can't carry an amount. source_references: the WD
    # references the report's frozen lines carry, before any correction
    # (Reports.source_wd_references), so an edit to a label that stands for
    # several of them corrects them all.
    def normalize!(input, report, source_references: [])
      input = input.to_unsafe_h if input.respond_to?(:to_unsafe_h)
      input = {} if input.nil? || input == ""
      raise Setup::Invalid, "Send the label changes as an object." unless input.is_a?(Hash)

      input = input.to_h.stringify_keys
      unknown = input.keys - KEYS
      raise Setup::Invalid, "Only labels change in this revision: #{unknown.first} isn't a label." if unknown.any?

      snapshot = report.calculation_snapshot
      prior = stored(snapshot["revision"])
      {
        "classifications" => classifications!(entries!(input, "classifications"), snapshot),
        "wd_modifications" => wd_modifications!(entries!(input, "wd_modifications"), snapshot, prior, source_references),
        "worker_identifiers" => worker_identifiers!(entries!(input, "worker_identifiers"), snapshot, report.company_id)
      }
    end

    # Whether the input asks for any label change at all (a pay correction takes none).
    def any_input?(input)
      input = input.to_unsafe_h if input.respond_to?(:to_unsafe_h)
      return false if input.blank?
      return true unless input.is_a?(Hash)

      input.values.any?(&:present?)
    end

    # Later edits replace earlier ones for the same classification, WD
    # reference or worker. A WD modification set back to the number the lines
    # carry is dropped.
    def merge(prior, edits)
      {
        "classifications" => merged(prior["classifications"], edits["classifications"]) { |entry| entry["classification_id"] }
          .sort_by { |entry| entry["classification_id"] },
        "wd_modifications" => merged(prior["wd_modifications"], edits["wd_modifications"]) { |entry| wd_key(entry) }
          .reject { |entry| entry["corrected_modification_number"] == entry["modification_number"] }
          .sort_by { |entry| wd_key(entry) },
        "worker_identifiers" => merged(prior["worker_identifiers"], edits["worker_identifiers"]) { |entry| entry["employee_id"] }
          .sort_by { |entry| entry["employee_id"] }
      }
    end

    def count(labels)
      KEYS.sum { |key| Array(labels[key]).size }
    end

    def merged(prior, edits, &key)
      (Array(prior) + Array(edits)).each_with_object({}) { |entry, by_key| by_key[key.call(entry)] = entry }.values
    end

    def wd_key(entry)
      [ entry["regime_key"].to_s, entry["wd_number"].to_s, entry["modification_number"].to_s ]
    end

    def entries!(input, key)
      list = input[key]
      return [] if list.nil?

      list = list.values if list.is_a?(Hash) && list.keys.all? { |index| index.to_s.match?(/\A\d+\z/) }
      raise Setup::Invalid, "Send #{key.tr('_', ' ')} as a list." unless list.is_a?(Array)

      list.map do |entry|
        entry = entry.to_unsafe_h if entry.respond_to?(:to_unsafe_h)
        raise Setup::Invalid, "Each change in #{key.tr('_', ' ')} is an object." unless entry.is_a?(Hash)

        entry = entry.to_h.stringify_keys
        unknown = entry.keys - ENTRY_KEYS.fetch(key)
        raise Setup::Invalid, "Only labels change in this revision: #{unknown.first} isn't a label." if unknown.any?

        entry
      end
    end

    # One change per label in one revision: two for the same classification,
    # WD reference (after an edit is spread to the references it stands for)
    # or worker would leave which one wins to their order.
    def one_each!(list, label, &key)
      raise Setup::Invalid, "Change each #{label} once in a revision." if list.map(&key).uniq.size != list.size

      list
    end

    def text!(value, field, limit)
      text = value.to_s.strip
      raise Setup::Invalid, "Enter the corrected #{field}." if text.empty?
      raise Setup::Invalid, "Keep the #{field} to #{limit} characters." if text.length > limit
      raise Setup::Invalid, "The #{field} has a character that can't be printed." if text.match?(CONTROL)

      text
    end

    def integer!(value, field)
      Integer(value.to_s, 10)
    rescue ArgumentError
      raise Setup::Invalid, "Choose the #{field} from the report."
    end

    def own_identifiers(company_id, employee)
      return [] unless employee

      [ WorkerId.call(company_id: company_id, employee_id: employee.id), employee.ssn_last_four && "XXX-XX-#{employee.ssn_last_four}" ].compact
    end

    def classifications!(entries, snapshot)
      rows = Array(snapshot["rows"])
      entries.map do |entry|
        id = integer!(entry["classification_id"], "classification")
        row = rows.find { |candidate| candidate["classification_id"] == id }
        raise Setup::Invalid, "That classification isn't on this report." unless row

        { "classification_id" => id,
          "code" => text!(entry.fetch("code", row["classification_code"]), "classification code", CODE_LIMIT),
          "name" => text!(entry.fetch("name", row["classification_name"]), "classification name", NAME_LIMIT) }
      end.then { |list| one_each!(list, "classification") { |entry| entry["classification_id"] } }
    end

    # An edit names a reference as the report shows it. Corrections can make
    # two references show the same number (1 -> 2 next to a real 2), so the
    # edit applies to every reference the lines carry that shows that number
    # now, and each keeps its own entry keyed by its own number.
    def wd_modifications!(entries, snapshot, prior, source_references)
      shown_references = Array(snapshot["wd_references"])
      overrides = Array(prior["wd_modifications"]).index_by { |entry| wd_key(entry) }
      sources = Array(source_references).map { |ref| ref.slice("regime_key", "wd_number", "modification_number").transform_values(&:to_s) }.uniq
      entries.flat_map do |entry|
        shown = { "regime_key" => entry["regime_key"].to_s, "wd_number" => entry["wd_number"].to_s,
                  "modification_number" => entry["modification_number"].to_s }
        unless shown_references.any? { |ref| ref.slice("regime_key", "wd_number", "modification_number") == shown }
          raise Setup::Invalid, "That wage determination isn't on this report."
        end

        corrected = text!(entry["corrected_modification_number"], "modification number", MODIFICATION_LIMIT)
        targets = sources.select do |source|
          source.slice("regime_key", "wd_number") == shown.slice("regime_key", "wd_number") &&
            (overrides[wd_key(source)]&.fetch("corrected_modification_number") || source["modification_number"]) == shown["modification_number"]
        end
        raise Setup::Invalid, "That wage determination isn't on this report." if targets.empty?

        targets.map { |source| source.merge("corrected_modification_number" => corrected) }
      end.then { |list| one_each!(list, "wage determination") { |entry| wd_key(entry) } }
    end

    # A worker ID can only be that worker's own: their company-scoped
    # WorkerId, or XXX-XX- and the last four digits of their own SSN.
    def worker_identifiers!(entries, snapshot, company_id)
      workers = Array(snapshot["workers"])
      ids = entries.map { |entry| integer!(entry["employee_id"], "worker") }
      employees = ids.empty? ? {} : Employee.where(company_id: company_id, id: ids).index_by(&:id)
      entries.map do |entry|
        id = integer!(entry["employee_id"], "worker")
        raise Setup::Invalid, "That worker isn't on this report." unless workers.any? { |worker| worker["employee_id"] == id }

        value = entry["worker_identifier"].to_s.strip.upcase
        unless value.match?(WORKER_ID)
          raise Setup::Invalid, "Enter the worker ID as XXX-XX- and the last four SSN digits, or as the W- worker ID. " \
            "A full SSN never goes on the report."
        end
        unless own_identifiers(company_id, employees[id]).include?(value)
          raise Setup::Invalid, "That worker ID isn't this worker's. Use their W- worker ID or XXX-XX- and the last four digits of their own SSN."
        end

        { "employee_id" => id, "worker_identifier" => value }
      end.then { |list| one_each!(list, "worker") { |entry| entry["employee_id"] } }
    end
  end
end
