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
    # - the two that need a row (a link variation, a kiosk request) run in a
    #   savepoint that is always rolled back, with per-table row counts
    #   compared afterwards and every outbound path counted (Isolation).
    #
    # The report carries IDs, codes, counts and a digest. It never carries a
    # name, an address, a token, a pay amount or a file's bytes.
    class StatementContinuityVerifier
      CONTRACT = "timekeeping_cutover_statement_continuity.v1"
      MAX_WORKERS = 500
      MAX_PAGES = WorkerStatements::SENDABLE_MAX_PAGES
      MAX_LINKS = 500
      MAX_FAILURES = 20
      PAY_DOCUMENT_RECORD_TYPES = %w[pay_document_request pay_document_delivery pay_document_item pay_document_download].freeze
      SHA256_PATTERN = /\A[0-9a-f]{64}\z/

      # What a sender or a kiosk may learn: facts about a request and a send,
      # never pay, a file, a token or an address (WorkerStatements).
      BLIND_REQUEST_COLUMNS = %w[
        id company_id employee_id source scope status resolved_by_user_id resolved_at resolution_reason created_at updated_at
      ].freeze
      BLIND_LINK_KEYS = %i[
        id statement_id pay_date period_start period_end origin email_status state sent_at expires_at max_uses uses_left
      ].freeze
      LINK_PAGE_KEYS = %i[state message employer first_name pay_date period_start period_end expires_at uses_left].freeze
      LEGACY_TABLE_PATTERN = /\b(?:FROM|JOIN|INTO|UPDATE)\s+"?((?:time_tracking|aire)_\w+)"?/i

      attr_reader :company, :native_effective_on

      def initialize(company:, native_effective_on:, now: Time.current)
        @company = company
        @native_effective_on = native_effective_on.is_a?(Date) ? native_effective_on : Date.iso8601(native_effective_on.to_s)
        @now = now
      end

      def verify
        checks = []
        ActiveRecord::Base.while_preventing_writes do
          checks << statements_check
          checks << link_inventory_check
          checks << archived_evidence_check
        end
        rehearsals, proof = LegacyContinuityGuard::Isolation.run(company) do
          [ rehearsal("issued_link_resolution") { link_resolution_check }, rehearsal("kiosk_only_path") { kiosk_only_check } ]
        end
        checks.concat(rehearsals)
        checks << { "key" => "rollback_isolation", "status" => proof.fetch("clean") ? "pass" : "fail", "detail" => proof }

        summary = checks.map { |check| check.fetch("status") }.tally
        report = {
          "contract" => CONTRACT,
          "company_id" => company.id,
          "native_effective_on" => native_effective_on.iso8601,
          "checks" => checks,
          "summary" => { "pass" => 0, "fail" => 0, "not_applicable" => 0 }.merge(summary),
          "passed" => !summary.key?("fail")
        }
        report.merge("digest_sha256" => self.class.digest(report))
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

      def boundary_time
        native_effective_on.in_time_zone(PayrollBusinessClock::TIME_ZONE).beginning_of_day
      end

      def result(key, status, detail = {})
        { "key" => key, "status" => status }.merge(detail.empty? ? {} : { "detail" => detail })
      end

      # Each rehearsal gets its own savepoint, always rolled back, so one
      # failing query can't poison the next. An error fails that check by
      # class name only.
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

      def not_applicable(key, reason)
        result(key, "not_applicable", "reason" => reason)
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
          workers_history_capped statements statements_before_boundary statements_on_or_after_boundary withdrawn covers_boundary
          scope_violations round_trip_failures access_bound_violations
        ].index_with { |name| tally[name] }
        detail["error_classes"] = errors.sort.to_h if errors.any?

        failed = %w[scope_violations round_trip_failures access_bound_violations].any? { |name| tally[name].positive? } || errors.any?
        status = if failed then "fail"
        elsif tally["statements"].zero? then "not_applicable"
        else "pass"
        end
        result("current_and_historical_statements", status, detail)
      end

      def tally_worker(employee, tally, errors)
        former = !WorkerStatements.current_worker?(employee, @now)
        access = EmployeeAccountLink.where(company_id: company.id, employee_id: employee.id, status: "former").order(:id).last if former
        tally[former ? "former_workers" : "current_workers"] += 1
        tally["former_workers_bounded"] += 1 if access&.former_access_until
        statements = access ? EmployeeStatements.new(link: access) : WorkerStatements.statements_for(company.id, employee.id)
        listed, capped = list_statements(statements)
        tally["workers_history_capped"] += 1 if capped
        tally["workers_with_statements"] += 1 if listed.any?
        listed.each { |statement| tally_statement(statement, employee, access, tally) }
        [ listed.first, listed.last ].compact.uniq.each do |statement|
          tally["round_trip_failures"] += 1 unless statements.find(statement.id)
        end
      rescue StandardError => error
        errors[error.class.name] += 1
      end

      def list_statements(statements)
        listed = []
        page_number = 1
        while page_number && page_number <= MAX_PAGES
          page = statements.page(page: page_number)
          listed.concat(page.statements)
          page_number = page.next_page
        end
        [ listed, page_number.present? ]
      end

      def tally_statement(statement, employee, access, tally)
        pay_date = pay_date_for(statement)
        tally["statements"] += 1
        tally[pay_date < native_effective_on ? "statements_before_boundary" : "statements_on_or_after_boundary"] += 1
        tally["withdrawn"] += 1 if statement.withdrawn?
        tally["scope_violations"] += 1 unless in_scope?(statement, employee)
        bound = access&.former_access_until&.in_time_zone(PayrollBusinessClock::TIME_ZONE)&.to_date
        tally["access_bound_violations"] += 1 if bound && pay_date > bound
      end

      def pay_date_for(statement)
        if statement.kind == :payroll
          item = statement.document.payroll_item
          item.check_date || item.pay_period.pay_date
        else
          statement.check.pay_date
        end
      end

      # Every row behind a statement belongs to this company and this worker.
      def in_scope?(statement, employee)
        rows = statement.kind == :payroll ? [ statement.document, statement.document.payroll_item ] : [ statement.check ]
        rows.all? do |row|
          (!row.respond_to?(:company_id) || row.company_id == company.id) &&
            (!row.respond_to?(:employee_id) || row.employee_id == employee.id)
        end
      end

      # --- (b) A link issued before the switch ---

      def links
        WorkerStatementLink.where(company_id: company.id)
      end

      def link_inventory_check
        total = links.count
        return not_applicable("issued_link_continuity", "no_links") if total.zero?

        sample = links.includes(:employee, :request).order(id: :desc).limit(MAX_LINKS).to_a
        states = sample.map { |link| link.state(@now) }.tally.sort.to_h
        valid = sample.select { |link| link.state(@now) == "active" }
        feature_available = WorkerStatements.available?(company)
        tally = Hash.new(0)
        valid.each do |link|
          tally["issued_before_boundary"] += 1 if link.created_at < boundary_time
          tally["digest_malformed"] += 1 unless SHA256_PATTERN.match?(link.token_digest.to_s) && SHA256_PATTERN.match?(link.recipient_digest.to_s)
          tally["tenant_mismatch"] += 1 unless link_in_scope?(link)
          next tally["worker_no_longer_current"] += 1 unless link.employee && WorkerStatements.current_worker?(link.employee, @now)

          resolves = WorkerStatements.find_sendable(company.id, link.employee_id, link.statement_ref)
          tally[resolves ? "resolves_to_statement" : "statement_unresolved"] += 1
        end
        tally["unreachable_feature_off"] = valid.size unless feature_available

        detail = {
          "links_total" => total, "links_checked" => sample.size, "truncated" => total > sample.size, "states" => states,
          "valid_links" => valid.size, "feature_available" => feature_available
        }.merge(tally.sort.to_h)
        failed = %w[digest_malformed tenant_mismatch statement_unresolved unreachable_feature_off].any? { |name| tally[name].positive? }
        result("issued_link_continuity", failed ? "fail" : "pass", detail)
      end

      def link_in_scope?(link)
        link.employee&.company_id == company.id &&
          (link.request.nil? || (link.request.company_id == company.id && link.request.employee_id == link.employee_id))
      end

      # In the rolled-back savepoint: copies of one valid link (new token)
      # prove the active copy resolves and serves its page, and an expired, a
      # used-up and a revoked copy are each refused. No download is made, so
      # no stored file is read and no use is spent.
      def link_resolution_check
        key = "issued_link_resolution"
        return not_applicable(key, "statements_feature_off") unless WorkerStatements.available?(company)

        source = links.includes(:employee).order(id: :desc).limit(MAX_LINKS).detect do |link|
          link.state(@now) == "active" && link.employee && WorkerStatements.current_worker?(link.employee, @now) &&
            WorkerStatements.find_sendable(company.id, link.employee_id, link.statement_ref)
        end
        return not_applicable(key, "no_valid_link_to_resolve") unless source

        outcomes = {}
        expected = { "active" => "active", "expired" => "expired", "used_up" => "used_up", "revoked" => "revoked" }
        expected.each_key do |variation|
          token = WorkerStatementLink.generate_token
          copy = copy_link(source, token, variation)
          resolved = WorkerStatements::LinkAccess.resolve(token)
          page = WorkerStatements::LinkAccess.new(link_id: copy.id).summary
          outcomes[variation] = {
            "resolved_to_company" => resolved == [ copy.id, company.id ],
            "state" => page.fetch(:state),
            "page_is_blind" => (page.keys - LINK_PAGE_KEYS).empty?,
            "uses_unchanged" => copy.reload.use_count == (variation == "used_up" ? copy.max_uses : 0)
          }
        end
        matches = expected.all? do |variation, state|
          outcome = outcomes.fetch(variation)
          outcome["resolved_to_company"] && outcome["state"] == state && outcome["page_is_blind"] && outcome["uses_unchanged"]
        end
        result(key, matches ? "pass" : "fail", "variations" => outcomes)
      end

      def copy_link(source, token, variation)
        now = Time.current
        attributes = source.attributes.except("id").merge(
          "request_id" => nil, "token_digest" => WorkerStatementLink.digest(token), "use_count" => 0, "revoked_at" => nil,
          "email_status" => "captured", "created_at" => now, "updated_at" => now, "emailed_at" => now, "expires_at" => now + 1.hour
        )
        case variation
        when "expired" then attributes.merge!("created_at" => now - 2.hours, "emailed_at" => now - 2.hours, "expires_at" => now - 1.hour)
        when "used_up" then attributes["use_count"] = source.max_uses
        when "revoked" then attributes["revoked_at"] = now
        end
        WorkerStatementLink.create!(attributes)
      end

      # --- (c) A kiosk-only worker ---

      # In the rolled-back savepoint: the request a kiosk makes is recorded
      # and a second is refused, the statement staff would send is there, the
      # request can be fulfilled, the stored shapes carry no pay or address,
      # and not one statement touched the legacy time tables or the clock.
      def kiosk_only_check
        key = "kiosk_only_path"
        return not_applicable(key, "statements_feature_off") unless WorkerStatements.available?(company)

        worker = kiosk_only_worker
        return not_applicable(key, "no_kiosk_only_worker_available") unless worker

        legacy_tables = Set.new
        clock_before = LegacyContinuityGuard.clock_fingerprint(company)
        detail = {}
        subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
          payload[:sql].to_s.scan(LEGACY_TABLE_PATTERN) { |(table)| legacy_tables << table.downcase }
        end
        begin
          request = WorkerStatementRequest.create!(company: company, employee: worker, source: "kiosk", scope: "latest")
          detail["request_recorded"] = request.open?
          detail["second_open_request_refused"] = second_request_refused?(worker)
          sendable = WorkerStatements.sendable(company.id, worker.id, limit: 1).first
          detail["statement_available_to_send"] = sendable.present?
          detail["request_fulfillable"] = fulfil_request(request, sendable)
        ensure
          ActiveSupport::Notifications.unsubscribe(subscriber)
        end
        detail["stored_shapes_are_blind"] = blind_shapes?
        detail["legacy_tables_touched"] = legacy_tables.to_a.sort
        detail["clock_unchanged"] = clock_before == LegacyContinuityGuard.clock_fingerprint(company)

        passed = detail["request_recorded"] && detail["second_open_request_refused"] && detail["stored_shapes_are_blind"] &&
          detail["legacy_tables_touched"].empty? && detail["clock_unchanged"] && detail["request_fulfillable"] != false
        result(key, passed ? "pass" : "fail", detail)
      end

      # A current worker with no employee app login (and no open request).
      def kiosk_only_worker
        with_login = EmployeeAccountLink.where(company_id: company.id, status: %w[invited active]).select(:employee_id)
        with_request = WorkerStatementRequest.open.where(company_id: company.id).select(:employee_id)
        Employee.where(company_id: company.id).where.not(id: with_login).where.not(id: with_request).order(:id).limit(MAX_WORKERS)
          .detect { |employee| WorkerStatements.current_worker?(employee, @now) }
      end

      def second_request_refused?(worker)
        ActiveRecord::Base.transaction(requires_new: true) do
          WorkerStatementRequest.create!(company: company, employee: worker, source: "kiosk", scope: "latest")
        end
        false
      rescue ActiveRecord::RecordNotUnique
        true
      end

      # true or false when it could be tried; nil when there is no statement or
      # no staff user to resolve it (not a failure).
      def fulfil_request(request, sendable)
        resolver = User.where(organization_id: company.organization_id).order(:id).first
        return unless sendable && resolver

        request.update!(status: "fulfilled", resolved_by_user: resolver, resolved_at: Time.current)
        request.reload.status == "fulfilled"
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
