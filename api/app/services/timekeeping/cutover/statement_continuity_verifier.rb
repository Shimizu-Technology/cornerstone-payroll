# frozen_string_literal: true

require "digest"
require "json"
require "securerandom"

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
      MAX_PAGES = WorkerStatements::SENDABLE_MAX_PAGES
      MAX_LINKS = 500
      MAX_CANDIDATES = 50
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
      KIOSK_RESPONSE_KEYS = %w[status message].freeze
      STAFF_REQUEST_KEYS = %i[id employee_id full_name source status requested_at resolved_at].freeze
      STAFF_WORKER_KEYS = %i[employee_id full_name email_on_file open_request_id].freeze
      STAFF_STATEMENT_KEYS = %i[id pay_date period_start period_end sent_today sent_total can_send].freeze
      LEGACY_READ_PATTERN = /\b(?:FROM|JOIN)\s+"?((?:time_tracking|aire)_\w+)"?/i
      LEGACY_WRITE_PATTERN = /\b(?:INSERT\s+INTO|UPDATE|DELETE\s+FROM)\s+"?((?:time_tracking|aire)_\w+)"?/i
      # The live legacy clock: its connection, its imports and everything
      # AIRE. Frozen paid-hours history (allocations) is payroll data a pay
      # stub's own reads may touch; nothing may write any legacy table.
      LEGACY_CLOCK_TABLES = /\A(?:time_tracking_sources|time_tracking_imports|aire_\w+)\z/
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
        listed, capped = list_statements(statements)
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

      # Every row behind a statement belongs to this company, and its pay
      # belongs to this worker (as EmployeeStatements itself scopes it).
      def in_scope?(statement, employee)
        if statement.kind == :payroll
          item = statement.document.payroll_item
          statement.document.company_id == company.id && item.company_id == company.id && item.employee_id == employee.id
        else
          check = statement.check
          (!check.respond_to?(:company_id) || check.company_id == company.id) &&
            (!check.respond_to?(:employee_id) || check.employee_id == employee.id)
        end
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

      # In the rolled-back savepoint: a paired kiosk and a worker session are
      # made the way a real one is, then the kiosk statement request, the
      # staff view of it and the blind delivery contract run through
      # Timekeeping::KioskStatementRequests and WorkerStatements::Delivery.
      # Sending itself is not tried (the fence would refuse it); the check
      # needs a sendable statement and an address on file instead, so it can
      # never pass without something to send. No statement-path query
      # writes a legacy table or reads the live legacy clock (its source,
      # imports or AIRE), and the clock is unchanged.
      def kiosk_only_check
        key = "kiosk_only_path"
        return not_applicable(key, "statements_feature_off") unless in_company { WorkerStatements.available?(company) }

        worker, site_id, reason = in_company { kiosk_candidate }
        return not_applicable(key, reason) unless worker

        operator = User.where(organization_id: company.organization_id).order(:id).first
        return not_applicable(key, "no_operator_user") unless operator

        legacy = { clock_reads: Set.new, history_reads: Set.new, writes: Set.new }
        detail = in_company do
          clock_before = LegacyContinuityGuard.clock_fingerprint(company)
          session = kiosk_session(worker, site_id, operator)
          subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| scan_legacy_tables(payload[:sql].to_s, legacy) }
          begin
            kiosk_statement_path(worker, operator, session)
          ensure
            ActiveSupport::Notifications.unsubscribe(subscriber)
          end.merge("clock_unchanged" => clock_before == LegacyContinuityGuard.clock_fingerprint(company))
        end
        detail["legacy_clock_tables_read"] = legacy[:clock_reads].to_a.sort
        detail["legacy_history_tables_read"] = legacy[:history_reads].to_a.sort
        detail["legacy_tables_written"] = legacy[:writes].to_a.sort
        detail["stored_shapes_are_blind"] = blind_shapes?
        passed = detail.values_at("request_recorded", "kiosk_response_blind", "second_request_refused", "request_visible_to_staff",
          "staff_views_blind", "statement_available_to_send", "email_on_file", "request_dismissible", "clock_unchanged",
          "stored_shapes_are_blind").all? && detail["legacy_clock_tables_read"].empty? && detail["legacy_tables_written"].empty?
        result(key, passed ? "pass" : "fail", detail)
      end

      def scan_legacy_tables(sql, legacy)
        sql.scan(LEGACY_READ_PATTERN) do |(table)|
          name = table.downcase
          legacy[LEGACY_CLOCK_TABLES.match?(name) ? :clock_reads : :history_reads] << name
        end
        sql.scan(LEGACY_WRITE_PATTERN) { |(table)| legacy[:writes] << table.downcase }
      end

      # The first current worker with no employee app login, assigned to an
      # active site, with an address on file and a statement to send.
      def kiosk_candidate
        with_login = EmployeeAccountLink.where(company_id: company.id, status: %w[invited active]).select(:employee_id)
        with_request = WorkerStatementRequest.open.where(company_id: company.id).select(:employee_id)
        candidates = Employee.where(company_id: company.id).where.not(id: with_login).where.not(id: with_request).order(:id)
          .limit(MAX_CANDIDATES).to_a.select { |employee| WorkerStatements.current_worker?(employee, @now) }
        return [ nil, nil, "no_kiosk_only_worker_available" ] if candidates.empty?

        sited = candidates.filter_map { |employee| [ employee, kiosk_site_id(employee) ] }.reject { |_employee, site_id| site_id.nil? }
        return [ nil, nil, "no_kiosk_site_assignment" ] if sited.empty?

        with_email = sited.select { |employee, _site_id| WorkerStatements.on_file_email(employee, verified: false) }
        return [ nil, nil, "no_kiosk_worker_with_email_on_file" ] if with_email.empty?

        found = with_email.detect { |employee, _site_id| WorkerStatements.sendable(company.id, employee.id, limit: 1).any? }
        return [ nil, nil, "no_kiosk_worker_with_sendable_statement" ] unless found

        [ found.first, found.last, nil ]
      end

      def kiosk_site_id(employee)
        assignment = TimekeepingWorkerAssignment.active.where(company_id: company.id, employee_id: employee.id).first
        assignment&.sites&.merge(TimekeepingSite.active)&.order(:id)&.first&.id
      end

      def kiosk_session(worker, site_id, operator)
        kiosk = Timekeeping::Kiosk.new
        authorize = ->(_locked) { operator }
        created = kiosk.create_device!(company: company, site_id: site_id, name: REHEARSAL_DEVICE_NAME, authorize: authorize)
        device_id = created.dig(:device, :id)
        paired = kiosk.pair_device!(company_id: company.id, device_id: device_id, pairing_code: created.fetch(:pairing_code))
        device_token = paired.fetch("device_token")
        started = if Timekeeping::KioskSettings.for(company).pin_only?
          pin = kiosk.assign_worker_pin!(company: company, employee_id: worker.id, authorize: authorize, mode: "generate").fetch(:pin)
          kiosk.start_worker_session!(company_id: company.id, device_id: device_id, device_token: device_token, pin: pin)
        else
          code = "CONT-#{worker.id}"
          pin = format("%06d", SecureRandom.random_number(900_000) + 100_000)
          kiosk.configure_worker_credential!(company: company, employee_id: worker.id, worker_code: code, pin: pin, authorize: authorize)
          kiosk.start_worker_session!(company_id: company.id, device_id: device_id, device_token: device_token, pin: pin, worker_code: code)
        end
        { device_id: device_id, device_token: device_token, session_token: started.fetch("session_token") }
      end

      def kiosk_statement_path(worker, operator, session)
        requests = Timekeeping::KioskStatementRequests.new
        ask = -> { requests.request_statement!(company_id: company.id, **session) }
        first = ask.call
        request = WorkerStatementRequest.open.find_by(company_id: company.id, employee_id: worker.id)
        again = ask.call

        delivery = WorkerStatements::Delivery.new
        help = delivery.help_payload(company: company, actor: operator, scope: WorkerStatements::STAFF_SCOPE)
        row = help.fetch(:requests).detect { |item| request && item[:id] == request.id.to_s }
        listed = delivery.worker_statements(company: company, actor: operator, scope: WorkerStatements::STAFF_SCOPE, employee_id: worker.id)
        dismissed = delivery.dismiss_request!(company: company, request_id: request.id, reason: "Continuity rehearsal",
          scope: WorkerStatements::STAFF_SCOPE, authorize: ->(_locked) { operator })

        {
          "request_recorded" => first["status"] == "requested" && request&.open? == true,
          "kiosk_response_blind" => first.keys.sort == KIOSK_RESPONSE_KEYS.sort && again.keys.sort == KIOSK_RESPONSE_KEYS.sort,
          "second_request_refused" => again["status"] == "already_requested",
          "request_visible_to_staff" => row.present?,
          "staff_views_blind" => staff_views_blind?(row, help, listed),
          "statement_available_to_send" => listed.fetch(:statements).any? { |entry| entry[:can_send] },
          "sendable_statements" => listed.fetch(:statements).size,
          "email_on_file" => listed.dig(:worker, :email_on_file) == true,
          "request_dismissible" => dismissed.dig(:request, :status) == "dismissed" && request.reload.status == "dismissed"
        }
      end

      def staff_views_blind?(row, help, listed)
        return false unless row

        (row.keys - STAFF_REQUEST_KEYS).empty? &&
          help.fetch(:workers).all? { |worker| (worker.keys - STAFF_WORKER_KEYS).empty? } &&
          (listed.fetch(:worker).keys - STAFF_WORKER_KEYS).empty? &&
          listed.fetch(:statements).all? { |entry| (entry.keys - STAFF_STATEMENT_KEYS).empty? }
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
