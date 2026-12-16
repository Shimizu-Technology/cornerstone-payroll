# frozen_string_literal: true

require "digest"
require "json"

module Timekeeping
  module Cutover
    # Proves that pay stubs stay reachable across the AIRE-to-native cutover
    # (p4.02, #893): current and older statements, a link issued before the
    # switch, a kiosk-only worker's request, and the archived pay document
    # evidence. Dark and read-only by default:
    # - the checks that only read run with writes refused by the connection;
    # - the two that need rows (a link variation, a kiosk request through the
    #   real kiosk and delivery services) run in a savepoint that is always
    #   rolled back, only in an isolated rehearsal environment, with every
    #   outbound path refused before dispatch (Isolation).
    #
    # A report passes only on positive evidence: every mandatory check must
    # pass. A mandatory check that had nothing to check, or could not run,
    # leaves the report incomplete and not passed.
    #
    # The report carries IDs, codes, counts and a digest. It never carries a
    # name, an address, a token, a pay amount or a file's bytes.
    class StatementContinuityVerifier
      CONTRACT = "timekeeping_cutover_statement_continuity.v1"
      MANDATORY_CHECKS = %w[
        current_and_historical_statements issued_link_continuity issued_link_resolution kiosk_only_path rollback_isolation
      ].freeze
      MAX_WORKERS = 500
      MAX_LINKS = 500
      MAX_FAILURES = 20
      PAY_DOCUMENT_RECORD_TYPES = %w[pay_document_request pay_document_delivery pay_document_item pay_document_download].freeze
      SHA256_PATTERN = /\A[0-9a-f]{64}\z/
      LINK_VARIATIONS = %w[active expired used_up revoked].freeze

      # What a sender or a kiosk may learn: facts about a request and a send,
      # never pay, a file, a token or an address (WorkerStatements).
      BLIND_REQUEST_COLUMNS = %w[
        id company_id employee_id source scope status resolved_by_user_id resolved_at resolution_reason created_at updated_at
      ].freeze
      BLIND_LINK_KEYS = %i[
        id statement_id pay_date period_start period_end origin email_status state sent_at expires_at max_uses uses_left
      ].freeze
      LINK_PAGE_KEYS = %i[state message employer first_name pay_date period_start period_end expires_at uses_left].freeze
      REHEARSAL_DEVICE_NAME = "Continuity rehearsal"

      Isolation = LegacyContinuityGuard::Isolation

      attr_reader :company, :native_effective_on

      def initialize(company:, native_effective_on:, now: Time.current)
        @company = company
        @native_effective_on = native_effective_on.is_a?(Date) ? native_effective_on : Date.iso8601(native_effective_on.to_s)
        @now = now
      end

      def verify
        problem = Isolation.containment_problem
        checks = []
        Isolation.silence_sql do
          ActiveRecord::Base.while_preventing_writes do
            in_company do
              checks << read_only("current_and_historical_statements") { statements_check }
              checks << read_only("issued_link_continuity") { link_inventory_check }
              checks << read_only("archived_evidence_checksums") { archived_evidence_check }
            end
          end
          checks.concat(problem ? not_run_checks(problem) : rehearsal_checks)
        end
        build_report(checks)
      end

      # SHA-256 of the report's canonical form: keys sorted at every depth.
      def self.digest(report)
        Digest::SHA256.hexdigest(JSON.generate(canonical(report.except("digest_sha256"))))
      end

      def self.canonical(value)
        case value
        when Hash then value.sort_by { |key, _| key.to_s }.to_h { |key, item| [ key.to_s, canonical(item) ] }
        when Array then value.map { |item| canonical(item) }
        else value
        end
      end

      private

      def build_report(checks)
        # A mandatory check that is missing altogether counts as one that did not run.
        present = checks.map { |check| check.fetch("key") }
        unproven = checks.select { |check| MANDATORY_CHECKS.include?(check.fetch("key")) && !%w[pass fail].include?(check.fetch("status")) }
          .map { |check| check.fetch("key") }
        incomplete = (unproven + (MANDATORY_CHECKS - present)).uniq
        summary = checks.map { |check| check.fetch("status") }.tally
        report = {
          "contract" => CONTRACT,
          "company_id" => company.id,
          "native_effective_on" => native_effective_on.iso8601,
          "checks" => checks,
          "summary" => { "pass" => 0, "fail" => 0, "not_applicable" => 0, "not_run" => 0 }.merge(summary),
          "incomplete" => incomplete.any?,
          "incomplete_checks" => incomplete,
          "passed" => !summary.key?("fail") && incomplete.empty?
        }
        report.merge("digest_sha256" => self.class.digest(report))
      end

      def in_company(&)
        TenantScope.with_company(company.id, &)
      end

      def boundary_time
        native_effective_on.in_time_zone(PayrollBusinessClock::TIME_ZONE).beginning_of_day
      end

      def result(key, status, detail = {})
        { "key" => key, "status" => status }.merge(detail.empty? ? {} : { "detail" => detail })
      end

      def not_applicable(key, reason, detail = {})
        result(key, "not_applicable", detail.merge("reason" => reason))
      end

      def not_run_checks(problem)
        %w[issued_link_resolution kiosk_only_path rollback_isolation].map { |key| result(key, "not_run", "reason" => problem) }
      end

      # The rehearsals run where nothing real is reachable. Each gets its own
      # savepoint, always rolled back, so one failing query can't poison the
      # next; an error fails that check by class name only.
      def rehearsal_checks
        rehearsals, proof = Isolation.run(company) do
          [ rehearsal("issued_link_resolution") { link_resolution_check }, rehearsal("kiosk_only_path") { kiosk_only_check } ]
        end
        rehearsals + [ result("rollback_isolation", proof.fetch("clean") ? "pass" : "fail", proof) ]
      end

      # A read that raises fails its own check, by class name only, instead
      # of ending the run.
      def read_only(key)
        yield
      rescue StandardError => error
        result(key, "fail", "error_class" => error.class.name)
      end

      def rehearsal(key)
        outcome = nil
        ActiveRecord::Base.transaction(requires_new: true) do
          outcome = yield
          raise ActiveRecord::Rollback
        end
        outcome
      rescue StandardError => error
        result(key, "fail", "error_class" => error.class.name)
      end

      # --- (a) Current and older statements ---

      def statements_check
        workers = Employee.where(company_id: company.id).order(:id)
        sample = workers.limit(MAX_WORKERS).to_a
        tally = Hash.new(0)
        errors = Hash.new(0)
        sample.each { |employee| tally_worker(employee, tally, errors) }
        tally["workers_total"] = workers.count
        tally["workers_checked"] = sample.size
        tally["truncated"] = tally["workers_total"] > sample.size
        tally["covers_boundary"] = tally["statements_before_boundary"].positive? && tally["statements_on_or_after_boundary"].positive?
        detail = %w[
          workers_total workers_checked truncated current_workers former_workers former_workers_bounded workers_with_statements
          workers_history_capped statements current_statements older_statements statements_before_boundary
          statements_on_or_after_boundary withdrawn covers_boundary scope_violations round_trip_failures access_bound_violations
        ].index_with { |name| tally[name] }
        detail["error_classes"] = errors.sort.to_h if errors.any?

        failed = %w[scope_violations round_trip_failures access_bound_violations].any? { |name| tally[name].positive? } || errors.any?
        return result("current_and_historical_statements", "fail", detail) if failed

        # Positive evidence of both a current statement and older ones, and of
        # history from before the switch: counting alone is not enough.
        reason = if tally["statements"].zero? then "no_statements"
        elsif tally["older_statements"].zero? then "missing_older_statement_coverage"
        elsif tally["statements_before_boundary"].zero? then "missing_historical_coverage"
        end
        return not_applicable("current_and_historical_statements", reason, detail) if reason

        result("current_and_historical_statements", "pass", detail)
      end

      def tally_worker(employee, tally, errors)
        former = !WorkerStatements.current_worker?(employee, @now)
        access = EmployeeAccountLink.where(company_id: company.id, employee_id: employee.id, status: "former").order(:id).last if former
        tally[former ? "former_workers" : "current_workers"] += 1
        tally["former_workers_bounded"] += 1 if access&.former_access_until
        statements = access ? EmployeeStatements.new(link: access) : WorkerStatements.statements_for(company.id, employee.id)
        listed, capped = StatementReads.list(statements)
        tally["workers_history_capped"] += 1 if capped
        if listed.any?
          tally["workers_with_statements"] += 1
          tally["current_statements"] += 1
          tally["older_statements"] += listed.size - 1
        end
        listed.each { |statement| tally_statement(statement, employee, access, tally) }
        [ listed.first, listed.last ].compact.uniq.each do |statement|
          tally["round_trip_failures"] += 1 unless statements.find(statement.id)
        end
      rescue StandardError => error
        errors[error.class.name] += 1
      end

      def tally_statement(statement, employee, access, tally)
        pay_date = StatementReads.pay_date(statement)
        tally["statements"] += 1
        tally[pay_date < native_effective_on ? "statements_before_boundary" : "statements_on_or_after_boundary"] += 1
        tally["withdrawn"] += 1 if statement.withdrawn?
        tally["scope_violations"] += 1 unless StatementReads.in_scope?(statement, company.id, employee.id)
        bound = access&.former_access_until&.in_time_zone(PayrollBusinessClock::TIME_ZONE)&.to_date
        tally["access_bound_violations"] += 1 if bound && pay_date > bound
      end

      # --- (b) A link issued before the switch ---

      def links
        WorkerStatementLink.where(company_id: company.id)
      end

      def link_inventory_check
        key = "issued_link_continuity"
        total = links.count
        return not_applicable(key, "no_links") if total.zero?

        sample = links.includes(:employee, :request).order(id: :desc).limit(MAX_LINKS).to_a
        states = sample.map { |link| link.state(@now) }.tally.sort.to_h
        valid = sample.select { |link| link.state(@now) == "active" }
        feature_available = WorkerStatements.available?(company)
        tally = Hash.new(0)
        valid.each { |link| tally_link(link, tally) }
        tally["unreachable_feature_off"] = valid.size unless feature_available

        detail = {
          "links_total" => total, "links_checked" => sample.size, "truncated" => total > sample.size, "states" => states,
          "valid_links" => valid.size, "feature_available" => feature_available
        }.merge(tally.sort.to_h)
        failed = %w[digest_malformed tenant_mismatch statement_unresolved unreachable_feature_off].any? { |name| tally[name].positive? }
        return result(key, "fail", detail) if failed
        return not_applicable(key, "no_valid_pre_cutover_link", detail) if tally["issued_before_boundary"].zero?

        result(key, "pass", detail)
      end

      def tally_link(link, tally)
        tally["issued_before_boundary"] += 1 if link.created_at < boundary_time
        tally["digest_malformed"] += 1 unless SHA256_PATTERN.match?(link.token_digest.to_s) && SHA256_PATTERN.match?(link.recipient_digest.to_s)
        tally["tenant_mismatch"] += 1 unless link_in_scope?(link)
        return tally["worker_no_longer_current"] += 1 unless link.employee && WorkerStatements.current_worker?(link.employee, @now)

        resolves = WorkerStatements.find_sendable(company.id, link.employee_id, link.statement_ref)
        tally[resolves ? "resolves_to_statement" : "statement_unresolved"] += 1
      end

      def link_in_scope?(link)
        link.employee&.company_id == company.id &&
          (link.request.nil? || (link.request.company_id == company.id && link.request.employee_id == link.employee_id))
      end

      # In the rolled-back savepoint: copies of one link that was issued
      # before the switch (same expiry, same download allowance, only the
      # token differs) go through the public path in its real order, resolve
      # outside any company scope, then serve their page inside it. The
      # active copy must resolve and keep its real allowance; an expired,
      # a used-up and a revoked copy are each refused. No download is made,
      # so no stored file is read and no use is spent.
      def link_resolution_check
        key = "issued_link_resolution"
        return not_applicable(key, "statements_feature_off") unless in_company { WorkerStatements.available?(company) }

        source = in_company { pre_cutover_link }
        return not_applicable(key, "no_pre_cutover_link_to_resolve") unless source

        tokens = LINK_VARIATIONS.index_with { WorkerStatementLink.generate_token }
        copies = in_company { tokens.to_h { |variation, token| [ variation, copy_link(source, token, variation) ] } }
        outcomes = tokens.to_h do |variation, token|
          copy = copies.fetch(variation)
          resolved = WorkerStatements::LinkAccess.resolve(token)
          page = resolved && in_company { WorkerStatements::LinkAccess.new(link_id: resolved.first).summary }
          [ variation, link_outcome(variation, source, copy, resolved, page) ]
        end
        passed = LINK_VARIATIONS.all? do |variation|
          outcomes.fetch(variation).values_at("resolved_to_company", "page_is_blind", "uses_unchanged", "state_as_expected").all?
        end && outcomes.fetch("active")["allowance_preserved"]
        result(key, passed ? "pass" : "fail", "source_issued_before_boundary" => true, "variations" => outcomes)
      end

      def pre_cutover_link
        links.includes(:employee).where("created_at < ?", boundary_time).order(id: :desc).limit(MAX_LINKS).detect do |link|
          link.state(@now) == "active" && link.employee && WorkerStatements.current_worker?(link.employee, @now) &&
            WorkerStatements.find_sendable(company.id, link.employee_id, link.statement_ref)
        end
      end

      def link_outcome(variation, source, copy, resolved, page)
        outcome = {
          "resolved_to_company" => resolved == [ copy.id, company.id ],
          "state" => page&.fetch(:state, nil),
          "state_as_expected" => page&.fetch(:state, nil) == variation,
          "page_is_blind" => page.present? && (page.keys - LINK_PAGE_KEYS).empty?,
          "uses_unchanged" => in_company { WorkerStatementLink.find(copy.id).use_count } == copy.use_count
        }
        if variation == "active"
          outcome["allowance_preserved"] = page.present? && copy.expires_at == source.expires_at && copy.max_uses == source.max_uses &&
            copy.use_count == source.use_count && page[:expires_at] == source.expires_at.iso8601 && page[:uses_left] == source.uses_left
        end
        outcome
      end

      # Everything but the token stays as issued, so the copy keeps the real
      # expiry and allowance; each refusal variation changes one thing.
      def copy_link(source, token, variation)
        attributes = source.attributes.except("id").merge("token_digest" => WorkerStatementLink.digest(token))
        case variation
        when "expired" then attributes["expires_at"] = source.created_at + 1.second
        when "used_up" then attributes["use_count"] = source.max_uses
        when "revoked" then attributes["revoked_at"] = Time.current
        end
        WorkerStatementLink.create!(attributes)
      end

      # --- (c) A kiosk-only worker, through the real services ---

      # In the rolled-back savepoint, through KioskStatementRehearsal: a
      # paired kiosk and a worker session, the kiosk statement request, the
      # staff view of it and the blind delivery contract. Sending itself is
      # not tried (the fence would refuse it); the check needs a sendable
      # statement and an address on file instead, so it can never pass
      # without something to send. No statement-path query writes a legacy
      # table or reads the live legacy clock (its source, imports or AIRE),
      # and the clock is unchanged.
      def kiosk_only_check
        key = "kiosk_only_path"
        return not_applicable(key, "statements_feature_off") unless in_company { WorkerStatements.available?(company) }

        kiosk = KioskStatementRehearsal.new(company: company, now: @now, label: REHEARSAL_DEVICE_NAME)
        worker, site_id, reason = in_company { kiosk.candidate }
        return not_applicable(key, reason) unless worker

        operator = in_company { kiosk.operator }
        return not_applicable(key, "no_operator_user") unless operator

        detail, clock_reads, history_reads, writes = in_company do
          clock_before = LegacyContinuityGuard.clock_fingerprint(company)
          session = kiosk.session!(worker, site_id, operator)
          path, *tables = kiosk.watching_legacy_tables { kiosk.statement_path!(worker, operator, session) }
          [ path.merge("clock_unchanged" => clock_before == LegacyContinuityGuard.clock_fingerprint(company)), *tables ]
        end
        detail["legacy_clock_tables_read"] = clock_reads
        detail["legacy_history_tables_read"] = history_reads
        detail["legacy_tables_written"] = writes
        detail["stored_shapes_are_blind"] = blind_shapes?
        passed = detail.values_at("request_recorded", "kiosk_response_blind", "second_request_refused", "request_visible_to_staff",
          "staff_views_blind", "statement_available_to_send", "email_on_file", "request_dismissible", "clock_unchanged",
          "stored_shapes_are_blind").all? && detail["legacy_clock_tables_read"].empty? && detail["legacy_tables_written"].empty?
        result(key, passed ? "pass" : "fail", detail)
      end

      def blind_shapes?
        unexpected_columns = WorkerStatementRequest.column_names - BLIND_REQUEST_COLUMNS
        link = WorkerStatementLink.new(origin: "staff", email_status: "sent", statement_ref: "1", pay_date: native_effective_on - 1,
          expires_at: Time.current, max_uses: WorkerStatements::USES_PER_LINK, use_count: 0)
        unexpected_columns.empty? && (WorkerStatements.serialize_link(link).keys - BLIND_LINK_KEYS).empty?
      end

      # --- (d) Archived evidence ---

      def archived_evidence_check
        key = "archived_evidence_checksums"
        snapshot = ExternalWorkforceSnapshot.where(company_id: company.id, status: "verified").order(:id).last
        return not_applicable(key, "no_verified_snapshot") unless snapshot

        verifier = ExternalWorkforceHistory::SnapshotVerifier.new
        counts = Hash.new(0)
        failures = []
        failed = 0
        ExternalWorkforceSnapshotRecord.where(snapshot_id: snapshot.id, company_id: company.id, record_type: PAY_DOCUMENT_RECORD_TYPES)
          .find_each(batch_size: 500) do |record|
          counts[record.record_type] += 1
          next if SHA256_PATTERN.match?(record.payload_sha256.to_s) && verifier.verify_record(record).fetch(:verified)

          failed += 1
          failures << { "record_id" => record.id, "record_type" => record.record_type } if failures.size < MAX_FAILURES
        end
        return not_applicable(key, "no_pay_document_records") if counts.empty?

        detail = { "snapshot_id" => snapshot.id, "bundle_sha256" => snapshot.bundle_sha256, "records" => counts.values.sum,
                   "records_by_type" => counts.sort.to_h, "failed" => failed }
        detail["failures"] = failures if failures.any?
        result(key, failed.zero? ? "pass" : "fail", detail)
      end
    end
  end
end
