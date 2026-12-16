# frozen_string_literal: true

require "digest"
require "json"
require "uri"

module Timekeeping
  module Retirement
    # Proves that worker pay stubs and the help around them keep working once
    # the prior timekeeping service (AIRE) is detached (p5.03, #899):
    # - an authorized former worker still opens their eligible statements in
    #   the employee app, and an ineligible one (access ended, login revoked
    #   or turned off, another login, another company) is refused;
    # - a kiosk-only worker still asks for a pay stub at the kiosk, and staff
    #   still see and resolve the request;
    # - a live emailed link keeps its remaining downloads, and a wrong-worker,
    #   unknown, expired, revoked, used-up or former-worker link is refused;
    # - the native phone clock, the kiosk and the client portal's pay stub and
    #   timekeeping reads stay reachable.
    #
    # Dark. One read-only pass (a transaction set READ ONLY, always rolled
    # back) takes the starting inventory. Everything else runs in a savepoint
    # that is always rolled back, only where Isolation allows it (never on a
    # live production build): the company's legacy time sources are turned
    # off inside it, and every outbound path is refused before it leaves:
    # mail, jobs and portal transport (Isolation), and any HTTP connection or
    # legacy time tracking client (NetworkFence), which fails its check by
    # name.
    #
    # A report passes only on positive evidence: every mandatory check must
    # pass. A mandatory check that had nothing to check, or could not run,
    # leaves the report incomplete and not passed.
    #
    # The report carries IDs, codes, counts, dates and a digest. It never
    # carries a name, an address, a token, a pay amount or a file's bytes.
    class StatementSupportVerifier
      CONTRACT = "timekeeping_retirement_statement_support.v1"
      REHEARSAL_CHECKS = %w[
        former_worker_statement_access kiosk_only_statement_support preexisting_link_allowance_and_denials
        active_clock_and_client_portal_reachability
      ].freeze
      ISOLATION_CHECK = "detached_legacy_isolation_and_rollback"
      MANDATORY_CHECKS = (REHEARSAL_CHECKS + [ ISOLATION_CHECK ]).freeze
      MAX_FORMER_LINKS = 200
      MAX_LINKS = 500
      MAX_CLIENT_ITEMS = 50
      SHA256_PATTERN = /\A[0-9a-f]{64}\z/
      LABEL = "Retirement rehearsal"
      LINK_PAGE_KEYS = Cutover::StatementContinuityVerifier::LINK_PAGE_KEYS
      FORMER_PROBES = %w[access_ended login_revoked login_inactive wrong_login wrong_company].freeze
      # Each refused link variation and the code its download must refuse with.
      LINK_DENIALS = {
        "unknown_token" => "link_not_found",
        "wrong_worker" => "link_statement_unavailable",
        "expired" => "link_expired",
        "revoked" => "link_revoked",
        "used_up" => "link_used_up",
        "former_worker" => "link_inactive"
      }.freeze

      Isolation = Cutover::LegacyContinuityGuard::Isolation
      StatementReads = Cutover::StatementReads

      # Refuses every HTTP connection and every legacy time tracking client
      # before it opens, while a rehearsal runs on this thread. Inert
      # otherwise. Counts each attempt, and those aimed at the company's
      # legacy source host, so the isolation check fails by name.
      module NetworkFence
        THREAD_KEY = :timekeeping_retirement_network_fence

        class LegacyNetworkAttempt < StandardError; end

        # Prepended once to Net::HTTP.
        module HttpFence
          def start(...)
            NetworkFence.refuse!(:network, address)
            super
          end

          def request(...)
            NetworkFence.refuse!(:network, address)
            super
          end
        end

        # Prepended once to TimeTracking::Client.
        module ClientFence
          def initialize(...)
            NetworkFence.refuse!(:legacy_client, nil)
            super
          end
        end

        module_function

        def refuse!(kind, host)
          counters = Thread.current[THREAD_KEY]
          return unless counters

          counters[kind] += 1
          counters[:legacy_source_host] += 1 if host && counters[:legacy_hosts].include?(host.to_s.downcase)
          raise LegacyNetworkAttempt, "Outbound network access is forbidden while the prior timekeeping service is detached."
        end

        # [block result, attempt counts]
        def run(legacy_hosts)
          install!
          counters = { network: 0, legacy_client: 0, legacy_source_host: 0, legacy_hosts: legacy_hosts.to_set }
          previous = Thread.current[THREAD_KEY]
          Thread.current[THREAD_KEY] = counters
          begin
            outcome = yield
          ensure
            Thread.current[THREAD_KEY] = previous
          end
          [ outcome, counters.except(:legacy_hosts).transform_keys(&:to_s) ]
        end

        def install!
          [ [ ::Net::HTTP, HttpFence ], [ ::TimeTracking::Client, ClientFence ] ].each do |target, mod|
            target.prepend(mod) unless target.ancestors.include?(mod)
          end
        end
      end

      attr_reader :company

      def initialize(company:, now: Time.current)
        @company = company
        @now = now
      end

      def verify
        problem = Isolation.containment_problem
        checks = []
        Isolation.silence_sql do
          checks << read_only("starting_inventory") { inventory_check }
          checks.concat(problem ? not_run_checks(problem) : rehearsal_checks)
        end
        build_report(checks, rehearsed: problem.nil?)
      end

      # SHA-256 of the report's canonical form: keys sorted at every depth.
      def self.digest(report)
        Cutover::StatementContinuityVerifier.digest(report)
      end

      private

      def build_report(checks, rehearsed:)
        # A mandatory check that is missing altogether counts as one that did not run.
        present = checks.map { |check| check.fetch("key") }
        unproven = checks.select { |check| MANDATORY_CHECKS.include?(check.fetch("key")) && !%w[pass fail].include?(check.fetch("status")) }
          .map { |check| check.fetch("key") }
        incomplete = (unproven + (MANDATORY_CHECKS - present)).uniq
        summary = checks.map { |check| check.fetch("status") }.tally
        report = {
          "contract" => CONTRACT,
          "company_id" => company.id,
          "as_of" => PayrollBusinessClock.date_for(@now).iso8601,
          "rehearsal_ran" => rehearsed,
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

      def result(key, status, detail = {})
        { "key" => key, "status" => status }.merge(detail.empty? ? {} : { "detail" => detail })
      end

      def not_applicable(key, reason, detail = {})
        result(key, "not_applicable", detail.merge("reason" => reason))
      end

      def not_run_checks(problem)
        MANDATORY_CHECKS.map { |key| result(key, "not_run", "reason" => problem) }
      end

      # The reads run in a transaction the database itself holds read-only,
      # with Rails refusing writes too, and it is rolled back either way. A
      # read that raises fails its own check, by class name only.
      def read_only(key)
        outcome = nil
        ActiveRecord::Base.while_preventing_writes do
          ActiveRecord::Base.transaction(requires_new: true) do
            ActiveRecord::Base.connection.execute("SET TRANSACTION READ ONLY")
            outcome = yield
            raise ActiveRecord::Rollback
          end
        end
        outcome
      rescue StandardError => error
        result(key, "fail", "error_class" => error.class.name)
      end

      # Each rehearsal gets its own savepoint inside the outer one, always
      # rolled back, so one failing query can't poison the next; an error
      # fails that check by class name only.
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

      # A probe inside a check, rolled back on its own so the next probe
      # starts from the same rows.
      def probe
        outcome = nil
        ActiveRecord::Base.transaction(requires_new: true) do
          outcome = yield
          raise ActiveRecord::Rollback
        end
        outcome
      end

      # --- The starting inventory (read-only) ---

      def inventory_check
        key = "starting_inventory"
        detail = in_company do
          sources = TimeTrackingSource.where(company_id: company.id)
          former = EmployeeAccountLink.where(company_id: company.id, status: "former")
          sample = links.includes(:employee, :request).order(id: :desc).limit(MAX_LINKS).to_a
          {
            "legacy_sources" => sources.count,
            "legacy_sources_active" => sources.where(active: true).count,
            "phone_clock_on" => ModuleSwitch.on?(company, Timekeeping::PhoneClock::SWITCH_KEY),
            "statement_links_available" => WorkerStatements.available?(company),
            "employee_app_pay_stubs_on" => CompanyFeatures.for(company).employee_portal_feature?(:stubs),
            "former_logins" => former.count,
            "former_logins_open" => former.where("former_access_until > ?", @now).count,
            "revoked_logins" => EmployeeAccountLink.where(company_id: company.id, status: "revoked").count,
            "links_total" => links.count,
            "links_checked" => sample.size,
            "link_states" => sample.map { |link| link.state(@now) }.tally.sort.to_h,
            "links_digest_malformed" => sample.count { |link| !digests_well_formed?(link) },
            "links_tenant_mismatch" => sample.count { |link| !link_in_scope?(link) },
            "open_kiosk_requests" => WorkerStatementRequest.open.where(company_id: company.id).count
          }
        end
        failed = detail.values_at("links_digest_malformed", "links_tenant_mismatch").any?(&:positive?)
        result(key, failed ? "fail" : "pass", detail)
      end

      def links
        WorkerStatementLink.where(company_id: company.id)
      end

      def digests_well_formed?(link)
        SHA256_PATTERN.match?(link.token_digest.to_s) && SHA256_PATTERN.match?(link.recipient_digest.to_s)
      end

      def link_in_scope?(link)
        link.employee&.company_id == company.id &&
          (link.request.nil? || (link.request.company_id == company.id && link.request.employee_id == link.employee_id))
      end

      # --- The rehearsal (rolled back, prior service detached) ---

      def rehearsal_checks
        before = fingerprints
        detached = nil
        network = nil
        legacy = nil
        watcher = Cutover::KioskStatementRehearsal.new(company: company, now: @now, label: LABEL)
        rehearsals, proof = Isolation.run(company) do
          detached = detach_legacy_sources
          outcome, network = NetworkFence.run(detached.delete(:hosts)) do
            checks, *legacy = watcher.watching_legacy_tables do
              [
                rehearsal("former_worker_statement_access") { former_worker_check },
                rehearsal("kiosk_only_statement_support") { kiosk_only_check },
                rehearsal("preexisting_link_allowance_and_denials") { link_check },
                rehearsal("active_clock_and_client_portal_reachability") { clock_and_portal_check }
              ]
            end
            checks
          end
          outcome
        end
        rehearsals + [ isolation_check(before, fingerprints, detached, network, legacy, proof) ]
      end

      # Turns off every legacy time source the company has, inside the
      # rehearsal savepoint only. The source hosts go to the network fence
      # and never into the report.
      def detach_legacy_sources
        in_company do
          sources = TimeTrackingSource.where(company_id: company.id)
          hosts = sources.pluck(:base_url).filter_map { |url| host_of(url) }
          active_before = sources.where(active: true).count
          deactivated = sources.where(active: true).update_all(active: false, updated_at: Time.current)
          { "sources" => sources.count, "active_before" => active_before, "deactivated" => deactivated,
            "active_after" => sources.where(active: true).count, hosts: hosts }
        end
      rescue StandardError => error
        { "error_class" => error.class.name, hosts: [] }
      end

      def host_of(url)
        URI.parse(url.to_s).host&.downcase
      rescue URI::InvalidURIError
        nil
      end

      # What the rehearsal must leave exactly as it found it, as digests.
      def fingerprints
        in_company do
          {
            "legacy_sources" => TimeTrackingSource.where(company_id: company.id).order(:id).pluck(:id, :active, :updated_at),
            "statement_links" => links.order(:id).pluck(:id, :use_count, :revoked_at, :expires_at, :email_status, :updated_at),
            "employee_logins" => EmployeeAccountLink.where(company_id: company.id).order(:id)
              .pluck(:id, :status, :user_id, :former_access_until, :updated_at),
            "employees" => Employee.where(company_id: company.id).order(:id).pluck(:id, :status, :termination_date, :updated_at),
            "users" => User.where(organization_id: company.organization_id).order(:id).pluck(:id, :active, :updated_at),
            "clock" => Cutover::LegacyContinuityGuard.clock_fingerprint(company)
          }.transform_values { |rows| Digest::SHA256.hexdigest(JSON.generate(rows.as_json)) }
        end
      end

      # The legacy clock's tables (its source, imports and AIRE) may be read
      # while the source is off, and are reported; none may be written.
      def isolation_check(before, after, detached, network, legacy, proof)
        unchanged = before.to_h { |name, digest| [ name, after[name] == digest ] }
        network ||= {}
        clock_reads, _history_reads, writes = legacy || [ [], [], nil ]
        detail = proof.merge(
          "legacy_sources" => detached || {},
          "legacy_network_attempts" => network,
          "legacy_clock_tables_read" => clock_reads,
          "legacy_tables_written" => writes,
          "rows_unchanged" => unchanged
        )
        passed = proof.fetch("clean") && detached.is_a?(Hash) && detached["active_after"]&.zero? && !detached.key?("error_class") &&
          network.values.all?(&:zero?) && network.any? && writes&.empty? && unchanged.values.all?
        result(ISOLATION_CHECK, passed ? "pass" : "fail", detail)
      end

      # --- (1) Former workers in the employee app ---

      # Each former login is opened the way the employee app opens it. An
      # eligible one must list its statements (none dated after its access
      # ends) and find each again; an ineligible one must not open. Then,
      # one eligible login at a time, each refusal is rehearsed on its own:
      # access ended, login revoked, login turned off, another login asking
      # for it, and the same worker's statements asked for under another
      # company.
      def former_worker_check
        key = "former_worker_statement_access"
        return not_applicable(key, "employee_app_pay_stubs_off") unless in_company { CompanyFeatures.for(company).employee_portal_feature?(:stubs) }

        logins = in_company do
          EmployeeAccountLink.where(company_id: company.id, status: "former").includes(:user, :employee).order(:id).limit(MAX_FORMER_LINKS).to_a
        end
        return not_applicable(key, "no_former_worker_login") if logins.empty?

        tally = Hash.new(0)
        errors = Hash.new(0)
        probe_login = nil
        logins.each do |login|
          unless portal_opens?(login.user, login.id)
            tally["ineligible_refused"] += 1
            next
          end

          tally["eligible_opened"] += 1
          listed = tally_former_statements(login, tally, errors)
          probe_login ||= login if listed&.any?
        end
        detail = %w[
          eligible_opened ineligible_refused eligible_with_statements statements history_capped scope_violations
          round_trip_failures access_bound_violations
        ].index_with { |name| tally[name] }
        detail["error_classes"] = errors.sort.to_h if errors.any?
        detail["truncated"] = logins.size == MAX_FORMER_LINKS
        return result(key, "fail", detail) if errors.any? ||
          %w[scope_violations round_trip_failures access_bound_violations].any? { |name| tally[name].positive? }
        return not_applicable(key, "no_eligible_former_worker_with_statements", detail) unless probe_login

        probes = former_probes(probe_login)
        detail["probe_login_id"] = probe_login.id
        detail["probes"] = probes
        refused = probes.values.all? { |outcome| outcome == "refused" }
        return not_applicable(key, "no_second_login_for_wrong_login_probe", detail) if probes["wrong_login"] == "not_run"

        result(key, refused ? "pass" : "fail", detail)
      end

      # The employee app's own gates for a login, in its order: an active
      # login with payroll access, the link found among that login's
      # portal-eligible links under a system read (require_employee_link!),
      # the link openable from the company's own web address
      # (EmployeeLinks.openable?), and the company's pay stubs switch
      # (StatementsController#require_stubs!).
      def portal_opens?(user, link_id)
        TenantScope.as_system(reason: "Open an employee link for the retirement statement rehearsal") do
          next false unless user&.active? && user.payroll_access_allowed?(deactivate_closed_practice: false)

          link = user.employee_account_links.portal_eligible.find_by(id: link_id)
          next false unless link

          origin = EmployeeLinks::AppUrl.origin_for(link.company)
          EmployeeLinks.openable?(user, link, azp: origin, origin: origin) &&
            CompanyFeatures.for(link.company).employee_portal_feature?(:stubs)
        end
      end

      # The statements the employee app lists for this login, each found
      # again by its ID, none dated after the login's access ends.
      def tally_former_statements(login, tally, errors)
        in_company do
          statements = EmployeeStatements.new(link: login)
          listed, capped = StatementReads.list(statements)
          bound = login.former_access_until&.in_time_zone(PayrollBusinessClock::TIME_ZONE)&.to_date
          tally["history_capped"] += 1 if capped
          tally["eligible_with_statements"] += 1 if listed.any?
          tally["statements"] += listed.size
          listed.each do |statement|
            tally["scope_violations"] += 1 unless StatementReads.in_scope?(statement, company.id, login.employee_id)
            tally["access_bound_violations"] += 1 if bound.nil? || StatementReads.pay_date(statement) > bound
          end
          [ listed.first, listed.last ].compact.uniq.each do |statement|
            tally["round_trip_failures"] += 1 unless statements.find(statement.id)
          end
          listed
        end
      rescue StandardError => error
        errors[error.class.name] += 1
        nil
      end

      # "refused" when the employee app turns the request away, "opened" when
      # it lets it through, "not_run" when there was no one to ask as. Each
      # change is made to the stored row and read back fresh, so nothing a
      # probe changes is still in memory for the next one.
      def former_probes(login)
        user_id = login.user_id
        other = User.where(organization_id: company.organization_id).where.not(id: user_id).order(:id).first
        logins = -> { EmployeeAccountLink.where(company_id: company.id, id: login.id) }
        FORMER_PROBES.index_with do |name|
          case name
          when "access_ended"
            probe do
              in_company { logins.call.update_all(former_access_until: @now - 1.second) }
              verdict(!portal_opens?(User.find(user_id), login.id))
            end
          when "login_revoked"
            probe do
              in_company { logins.call.update_all(status: "revoked") }
              verdict(!portal_opens?(User.find(user_id), login.id))
            end
          when "login_inactive"
            probe do
              User.where(id: user_id).update_all(active: false)
              verdict(!portal_opens?(User.find(user_id), login.id))
            end
          when "wrong_login"
            other ? verdict(!portal_opens?(other, login.id)) : "not_run"
          when "wrong_company"
            verdict(wrong_company_sees_nothing?(login))
          end
        end
      end

      def verdict(refused)
        refused ? "refused" : "opened"
      end

      # The same worker's statements asked for under a company that is not
      # theirs: nothing is listed, and none of their own statement IDs is found.
      def wrong_company_sees_nothing?(login)
        in_company do
          own = StatementReads.list(EmployeeStatements.new(link: login)).first.map(&:id)
          elsewhere = WorkerStatements.statements_for(company.id + 1, login.employee_id)
          StatementReads.list(elsewhere).first.empty? && own.none? { |id| elsewhere.find(id) }
        end
      end

      # --- (2) A kiosk-only worker and the staff who help them ---

      def kiosk_only_check
        key = "kiosk_only_statement_support"
        return not_applicable(key, "statement_links_unavailable") unless in_company { WorkerStatements.available?(company) }

        kiosk = Cutover::KioskStatementRehearsal.new(company: company, now: @now, label: LABEL)
        worker, site_id, reason = in_company { kiosk.candidate }
        return not_applicable(key, reason) unless worker

        operator = kiosk.operator
        return not_applicable(key, "no_operator_user") unless operator

        detail, clock_reads, _history_reads, writes = in_company do
          session = kiosk.session!(worker, site_id, operator)
          kiosk.watching_legacy_tables { kiosk.statement_path!(worker, operator, session) }
        end
        detail["legacy_clock_tables_read"] = clock_reads
        detail["legacy_tables_written"] = writes
        passed = detail.values_at("request_recorded", "kiosk_response_blind", "second_request_refused", "request_visible_to_staff",
          "staff_views_blind", "statement_available_to_send", "email_on_file", "request_dismissible").all? &&
          clock_reads.empty? && writes.empty?
        result(key, passed ? "pass" : "fail", detail)
      end

      # --- (3) A live emailed link and the links that must be refused ---

      # The newest live link (a current worker's, its statement still there)
      # is served by its own ID with its remaining downloads untouched. A copy
      # of it (same expiry and allowance, only the token differs) resolves
      # through the public path, outside any company scope, and serves its
      # page inside it, with its PDF still found. Then each refusal: an
      # unknown token, a copy bound to another worker, expired, revoked and
      # used-up copies, and a copy whose worker has left. Each refused
      # download names its reason before any file is read or any use spent.
      # The live link's own file is never downloaded, so no use is spent.
      def link_check
        key = "preexisting_link_allowance_and_denials"
        return not_applicable(key, "statement_links_unavailable") unless in_company { WorkerStatements.available?(company) }

        source = in_company { live_link }
        return not_applicable(key, "no_preexisting_active_link") unless source

        other = in_company do
          Employee.where(company_id: company.id).where.not(id: source.employee_id).order(:id).limit(MAX_LINKS).detect do |employee|
            WorkerStatements.current_worker?(employee, @now)
          end
        end
        return not_applicable(key, "no_second_worker_for_wrong_worker_probe") unless other

        detail = { "link_id" => source.id, "uses_left_before" => source.uses_left, "own_page" => own_page(source),
                   "active_copy" => active_copy_outcome(source) }
        detail["denials"] = LINK_DENIALS.keys.index_with { |variation| probe { denial_outcome(variation, source, other) } }
        detail["uses_left_after"] = in_company { WorkerStatementLink.find(source.id).uses_left }

        passed = detail["own_page"].values.all? && detail["active_copy"].values.all? &&
          detail["denials"].values.all? { |outcome| outcome.values_at("denied_as_expected", "uses_unchanged", "page_is_blind", "no_file").all? } &&
          detail["uses_left_after"] == source.uses_left && source.uses_left.positive?
        result(key, passed ? "pass" : "fail", detail)
      end

      def live_link
        links.includes(:employee).order(id: :desc).limit(MAX_LINKS).detect do |link|
          link.state(@now) == "active" && link.employee && WorkerStatements.current_worker?(link.employee, @now) &&
            WorkerStatements.find_sendable(company.id, link.employee_id, link.statement_ref)
        end
      end

      def own_page(source)
        page = in_company { WorkerStatements::LinkAccess.new(link_id: source.id).summary }
        {
          "state_active" => page[:state] == "active",
          "allowance_preserved" => page[:uses_left] == source.uses_left && page[:expires_at] == source.expires_at.iso8601,
          "page_is_blind" => (page.keys - LINK_PAGE_KEYS).empty?,
          "uses_unchanged" => in_company { WorkerStatementLink.find(source.id).use_count } == source.use_count
        }
      end

      def active_copy_outcome(source)
        token = WorkerStatementLink.generate_token
        copy = in_company { copy_link(source, token) }
        resolved = WorkerStatements::LinkAccess.resolve(token)
        page = resolved && in_company { WorkerStatements::LinkAccess.new(link_id: resolved.first).summary }
        {
          "resolved_to_company" => resolved == [ copy.id, company.id ],
          "state_active" => page&.fetch(:state, nil) == "active",
          "allowance_preserved" => page.present? && page[:uses_left] == source.uses_left && page[:expires_at] == source.expires_at.iso8601,
          "page_is_blind" => page.present? && (page.keys - LINK_PAGE_KEYS).empty?,
          "file_still_found" => in_company { file_found?(copy) },
          "uses_unchanged" => in_company { WorkerStatementLink.find(copy.id).use_count } == source.use_count
        }
      end

      # The PDF a download would serve, found the way LinkAccess finds it,
      # without reading storage.
      def file_found?(link)
        entry = WorkerStatements.find_sendable(link.company_id, link.employee_id, link.statement_ref)
        entry.present? && WorkerStatements.statements_for(link.company_id, link.employee_id).pdf_document(entry.id).present?
      end

      def denial_outcome(variation, source, other)
        token = WorkerStatementLink.generate_token
        copy = in_company { copy_link(source, token, variation, other) } unless variation == "unknown_token"
        in_company { source.employee.update_columns(termination_date: PayrollBusinessClock.date_for(@now) - 1) } if variation == "former_worker"
        resolved = WorkerStatements::LinkAccess.resolve(token)
        page = resolved && in_company { WorkerStatements::LinkAccess.new(link_id: resolved.first).summary }
        code, served = resolved ? attempt_download(resolved.first) : [ "link_not_found", false ]
        {
          "resolved" => resolved.present?,
          "state" => page&.fetch(:state, nil),
          "denial_code" => code,
          "denied_as_expected" => code == LINK_DENIALS.fetch(variation),
          "uses_unchanged" => copy.nil? || in_company { WorkerStatementLink.find(copy.id).use_count } == copy.use_count,
          "page_is_blind" => page.nil? || (page.keys - LINK_PAGE_KEYS).empty?,
          "no_file" => !served
        }
      end

      # [the refusal code, whether a file came back]. A refusal is raised
      # before storage is read or a use is spent.
      def attempt_download(link_id)
        in_company { WorkerStatements::LinkAccess.new(link_id: link_id).download! }
        [ nil, true ]
      rescue Timekeeping::Kiosk::Error => error
        [ error.code, false ]
      end

      # Everything but the token stays as issued, so the copy keeps the real
      # expiry and allowance; each refusal variation changes one thing.
      def copy_link(source, token, variation = "active", other = nil)
        attributes = source.attributes.except("id").merge("token_digest" => WorkerStatementLink.digest(token))
        case variation
        when "wrong_worker" then attributes.merge!("employee_id" => other.id, "request_id" => nil)
        when "expired" then attributes["expires_at"] = @now - 1.second
        when "revoked" then attributes["revoked_at"] = Time.current
        when "used_up" then attributes["use_count"] = source.max_uses
        end
        WorkerStatementLink.create!(attributes)
      end

      # --- (4) The native clock and the client portal ---

      # The phone clock's status for a worker with an active login, a kiosk
      # session started for a worker assigned to a site, and the client
      # portal's Who's Working board and pay stub list for a client manager.
      def clock_and_portal_check
        key = "active_clock_and_client_portal_reachability"
        return not_applicable(key, "phone_clock_off") unless in_company { ModuleSwitch.on?(company, Timekeeping::PhoneClock::SWITCH_KEY) }

        phone = phone_clock_proof
        return not_applicable(key, phone) if phone.is_a?(String)

        kiosk = kiosk_clock_proof
        return not_applicable(key, kiosk, "phone" => phone) if kiosk.is_a?(String)

        client = client_portal_proof
        return not_applicable(key, client, "phone" => phone, "kiosk" => kiosk) if client.is_a?(String)

        detail = { "phone" => phone, "kiosk" => kiosk, "client_portal" => client }
        passed = detail.values.all? { |proof| proof.values.all? { |value| value == true || (value.is_a?(Integer) && value.positive?) } }
        result(key, passed ? "pass" : "fail", detail)
      end

      def phone_clock_proof
        login = in_company do
          EmployeeAccountLink.where(company_id: company.id, status: "active").includes(:user, :employee, :company).order(:id).limit(MAX_LINKS)
            .detect { |candidate| candidate.user && Timekeeping::PhoneClock.can_clock?(link: candidate, user: candidate.user) }
        end
        return "no_phone_clock_worker" unless login

        status = in_company { Timekeeping::PhoneClock.new(context: login, actor: login.user, link: login).status_payload }
        { "can_clock" => true, "status_served" => status.is_a?(Hash) && status["status"].is_a?(String) && status.key?("can_clock") }
      end

      def kiosk_clock_proof
        kiosk = Cutover::KioskStatementRehearsal.new(company: company, now: @now, label: LABEL)
        operator = kiosk.operator
        return "no_operator_user" unless operator

        worker, site_id = in_company do
          Employee.where(company_id: company.id).order(:id).limit(Cutover::KioskStatementRehearsal::MAX_CANDIDATES).lazy
            .select { |employee| WorkerStatements.current_worker?(employee, @now) }
            .map { |employee| [ employee, kiosk.site_id(employee) ] }.detect { |_employee, site| site }
        end
        return "no_kiosk_site_assignment" unless worker

        session = in_company { kiosk.session!(worker, site_id, operator) }
        { "session_started" => session[:session_token].present? }
      end

      def client_portal_proof
        manager = in_company do
          User.where(organization_id: company.organization_id, role: :client, client_access_level: "manager", active: true).order(:id)
            .detect { |user| Timekeeping::ClientAccess.manager?(user, company) }
        end
        return "no_client_manager" unless manager

        in_company do
          board = Timekeeping::TeamActivity.new(audience: :client).whos_working_payload(company: company, actor: manager)
          {
            "timekeeping_available" => Timekeeping::ClientAccess.available?(manager, company),
            "whos_working_served" => board.is_a?(Hash),
            "printable_pay_stubs" => client_printable_pay_stubs
          }
        end
      end

      # The pay stubs Client::PayStubsController#index lists, across the
      # company's workers: finished runs, reportable items, printable ones.
      def client_printable_pay_stubs
        finished = PayPeriod.client_finished.where(company_id: company.id)
        PayrollItem.financially_reportable.reportable
          .where(company_id: company.id, pay_period_id: finished.select(:id))
          .where(employee_id: Employee.where(company_id: company.id).select(:id))
          .includes(:pay_period).newest_printed_first.limit(MAX_CLIENT_ITEMS).to_a
          .count { |item| EarningsStatementEligibility.printable?(item) }
      end
    end
  end
end
