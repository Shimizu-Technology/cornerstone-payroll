# frozen_string_literal: true

require "digest"
require "json"
require "uri"

module Timekeeping
  module Retirement
    # Proves retained workforce evidence stays whole, findable and held once
    # the prior timekeeping service (AIRE) is detached (p5.01, #897):
    # - every finished snapshot restores intact from what Payroll stores, and
    #   a changed or re-serialized record is caught;
    # - an authorized records owner finds representative historical evidence
    #   by worker and date and by type and ID, and opens it with its source
    #   revisions, conversions, receipts and audit trail;
    # - a staff member without records access, a turned-off login and another
    #   company are refused;
    # - an active hold refuses expiration (and the database refuses deleting
    #   held evidence or the hold itself), and once released with a reason,
    #   past-retention evidence may be cleared to expire.
    #
    # Dark. The starting inventory reads in a READ ONLY transaction, always
    # rolled back. Everything else runs in a savepoint that is always rolled
    # back, only in a non-production environment or a validated
    # DEPLOYMENT_ENV=rehearsal production build, with the company's legacy
    # time sources turned off inside it and every outbound path refused before
    # it leaves (Isolation for mail, jobs and portal transport;
    # StatementSupportVerifier::NetworkFence for any HTTP connection or legacy
    # time tracking client), which fails the isolation check by name.
    #
    # A report passes only on positive evidence for every mandatory check.
    # It carries IDs, codes, counts, dates and a digest, never a payload, a
    # name or an amount.
    class WorkforceEvidenceVerifier
      CONTRACT = "timekeeping_retirement_workforce_evidence.v1"
      REHEARSAL_CHECKS = %w[
        evidence_restore_and_checksums authorized_search_and_retrieval unauthorized_denial active_hold_blocks_expiration
      ].freeze
      ISOLATION_CHECK = "detached_legacy_isolation_and_rollback"
      MANDATORY_CHECKS = (REHEARSAL_CHECKS + [ ISOLATION_CHECK ]).freeze
      OWNER_ROLES = StaffRolePolicy::CAPABILITY_ROLES.fetch(WorkforceEvidenceOwner::CAPABILITY)
      NON_OWNER_ROLES = (StaffRolePolicy::CAPABILITY_ROLES.fetch(:staff_workspace) - OWNER_ROLES).freeze
      REFUSALS = %w[records_owner_required record_not_found].freeze
      HOLD_REASON = "Retirement rehearsal: proving an active hold blocks expiration."
      RELEASE_REASON = "Retirement rehearsal: releasing the rehearsal hold."
      HOLD_SCOPES = %w[company snapshot worker date_range].freeze
      # The database guards each refused write must hit, by their own message.
      EVIDENCE_GUARD = /External workforce snapshot records are append-only original evidence/
      HOLD_DELETE_GUARD = /Workforce evidence holds are retained and cannot be deleted/
      HOLD_ACTIVE_GUARD = /An active workforce evidence hold can only be released/
      HOLD_RELEASED_GUARD = /A released workforce evidence hold cannot change/

      Isolation = Cutover::LegacyContinuityGuard::Isolation
      NetworkFence = StatementSupportVerifier::NetworkFence
      Error = ExternalWorkforceHistory::Error

      attr_reader :company

      def initialize(company:, now: Time.current)
        @company = company
        @now = now
      end

      def verify
        problem = WorkforceEvidenceGate.containment_problem
        checks = []
        Isolation.silence_sql do
          checks << read_only("starting_inventory") { inventory_check }
          checks.concat(problem ? not_run_checks(problem) : rehearsal_checks)
        end
        build_report(checks, rehearsed: problem.nil?)
      end

      def self.digest(report)
        Cutover::StatementContinuityVerifier.digest(report)
      end

      private

      def build_report(checks, rehearsed:)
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

      # Each check in its own savepoint inside the outer one, always rolled
      # back; an error fails that check by class name only.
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

      def probe
        outcome = nil
        ActiveRecord::Base.transaction(requires_new: true) do
          outcome = yield
          raise ActiveRecord::Rollback
        end
        outcome
      end

      # "refused" when the call is turned away with an expected code, else
      # "opened"; any other error names its class.
      def refusal
        yield
        "opened"
      rescue Error => error
        REFUSALS.include?(error.code) ? "refused" : "error:#{error.code}"
      end

      def snapshots
        ExternalWorkforceSnapshot.where(company_id: company.id, status: %w[completed verified]).order(:id)
      end

      # --- The starting inventory (read-only) ---

      def inventory_check
        detail = in_company do
          sources = TimeTrackingSource.where(company_id: company.id)
          {
            "archive_flag_on" => WorkforceEvidenceGate.flag_on?,
            "legacy_sources" => sources.count,
            "legacy_sources_active" => sources.where(active: true).count,
            "snapshots_finished" => snapshots.count,
            "snapshots_verified" => snapshots.where(status: "verified").count,
            "original_records" => ExternalWorkforceSnapshotRecord.where(company_id: company.id, snapshot_id: snapshots.select(:id)).count,
            "statement_records" => ExternalWorkforceStatementRecord.where(company_id: company.id).count,
            "payroll_obligations" => ExternalWorkforcePayrollObligation.where(company_id: company.id).count,
            "identity_mappings" => ExternalWorkforceIdentityMapping.where(company_id: company.id).count,
            "entry_acknowledgements" => AirePayrollEntryAcknowledgement.where(company_id: company.id).count,
            "rollout_receipts" => AireVerifiedHistoryRolloutReceipt.where(company_id: company.id).count,
            "active_holds" => ExternalWorkforceEvidenceHold.active.where(company_id: company.id).count
          }
        end
        result("starting_inventory", "pass", detail)
      end

      # --- The rehearsal (rolled back, prior service detached) ---

      def rehearsal_checks
        before = fingerprints
        detached = nil
        network = nil
        rehearsals, proof = Isolation.run(company) do
          detached = detach_legacy_sources
          outcome, network = NetworkFence.run(detached.delete(:hosts)) do
            [
              rehearsal("evidence_restore_and_checksums") { restore_check },
              rehearsal("authorized_search_and_retrieval") { search_check },
              rehearsal("unauthorized_denial") { denial_check },
              rehearsal("active_hold_blocks_expiration") { hold_check }
            ]
          end
          outcome
        end
        rehearsals + [ isolation_check(before, fingerprints, detached, network, proof) ]
      end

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

      def fingerprints
        in_company do
          {
            "legacy_sources" => TimeTrackingSource.where(company_id: company.id).order(:id).pluck(:id, :active, :updated_at),
            "snapshots" => ExternalWorkforceSnapshot.where(company_id: company.id).order(:id).pluck(:id, :status, :verified_at, :updated_at),
            "holds" => ExternalWorkforceEvidenceHold.where(company_id: company.id).order(:id).pluck(:id, :released_at, :updated_at),
            "audit_logs" => AuditLog.where(company_id: company.id).pluck(Arel.sql("count(*)"), Arel.sql("max(id)")),
            "users" => User.where(organization_id: company.organization_id).order(:id).pluck(:id, :active, :role, :updated_at)
          }.transform_values { |rows| Digest::SHA256.hexdigest(JSON.generate(rows.as_json)) }
        end
      end

      def isolation_check(before, after, detached, network, proof)
        unchanged = before.to_h { |name, digest| [ name, after[name] == digest ] }
        network ||= {}
        detail = proof.merge(
          "legacy_sources" => detached || {},
          "legacy_network_attempts" => network,
          "rows_unchanged" => unchanged
        )
        passed = proof.fetch("clean") && detached.is_a?(Hash) && detached["active_after"]&.zero? && !detached.key?("error_class") &&
          network.any? && network.values.all?(&:zero?) && unchanged.values.all?
        result(ISOLATION_CHECK, passed ? "pass" : "fail", detail)
      end

      # --- (1) Restore and checksums ---

      def restore_check
        key = "evidence_restore_and_checksums"
        restorer = WorkforceEvidenceRestorer.new(company: company)
        ids = in_company { snapshots.pluck(:id) }
        return not_applicable(key, "no_finished_snapshot") if ids.empty?

        reports = ids.map { |id| restorer.restore(snapshot_id: id) }
        sample = in_company { ExternalWorkforceSnapshotRecord.where(company_id: company.id, snapshot_id: ids).order(:id).first }
        detail = {
          "snapshots_restored" => reports.size,
          "snapshots_intact" => reports.count { |report| report.fetch("intact") },
          "failed_sections" => reports.flat_map { |report| report.fetch("failed_sections") }.tally.sort.to_h,
          "original_records" => reports.sum { |report| report.dig("sections", "original_records", "record_total") },
          "source_revisions_linked" => reports.sum { |report| report.dig("sections", "source_revisions", "linked") },
          "statements" => reports.sum { |report| report.dig("sections", "statements", "total") },
          "obligations" => reports.sum { |report| report.dig("sections", "obligations", "total") },
          "restore_digests" => reports.map { |report| report.fetch("digest_sha256") }
        }
        return result(key, "fail", detail) unless detail["snapshots_intact"] == reports.size
        return not_applicable(key, "no_original_records", detail) unless sample

        detail.merge!(tamper_probes(restorer, sample))
        result(key, detail.values_at("changed_bytes_caught", "non_canonical_caught").all?(true) ? "pass" : "fail", detail)
      end

      # Copies of a stored record, never saved: one with a byte changed, one
      # re-serialized under a checksum that matches its new bytes. Both must
      # be caught.
      def tamper_probes(restorer, record)
        changed = record.canonical_payload.sub(/\}\z/, ',"x":1}')
        pretty = JSON.pretty_generate(record.payload)
        attributes = record.attributes.except("id", "created_at")
        tampered = ExternalWorkforceSnapshotRecord.new(attributes.merge("canonical_payload" => changed))
        reformatted = ExternalWorkforceSnapshotRecord.new(attributes.merge("canonical_payload" => pretty,
          "payload_sha256" => Digest::SHA256.hexdigest(pretty.b), "payload_bytesize" => pretty.bytesize))
        { "changed_bytes_caught" => restorer.record_problem(tampered) == "checksum_mismatch",
          "non_canonical_caught" => restorer.record_problem(reformatted) == "not_canonical" }
      end

      # --- (2) An authorized records owner finds and opens evidence ---

      def owner
        @owner ||= in_company do
          User.where(organization_id: company.organization_id, role: OWNER_ROLES, active: true).order(:id).limit(200)
            .detect { |user| WorkforceEvidenceOwner.allowed?(user, company) }
        end
      end

      # Representative wage and time evidence: a time entry, one with source
      # revisions if there is one. Nothing else stands in for it.
      def representative_record
        in_company do
          scope = ExternalWorkforceSnapshotRecord.where(company_id: company.id, snapshot_id: snapshots.select(:id))
          revised = scope.where(record_type: "time_entry_revision").order(:id)
            .pick(Arel.sql("canonical_payload::jsonb ->> 'source_time_entry_id'"), :snapshot_id)
          (revised && scope.find_by(record_type: "time_entry", source_id: revised.first.to_s, snapshot_id: revised.last)) ||
            scope.where(record_type: "time_entry").order(:id).first
        end
      end

      # An original pay statement converted from a record in a finished
      # snapshot. A batch, receipt, exclusion or late correction row is not a
      # statement and never stands in for one.
      def representative_statement
        in_company do
          originals = ExternalWorkforceSnapshotRecord.where(company_id: company.id, snapshot_id: snapshots.select(:id)).select(:id)
          ExternalWorkforceStatementRecord.where(company_id: company.id, record_kind: "original_statement", snapshot_record_id: originals)
            .order(:id).first
        end
      end

      # The Payroll employee mapped to the time entry's worker.
      def mapped_employee_id(record)
        worker_id = record.payload["user_id"]&.to_s
        worker_id.presence && in_company do
          ExternalWorkforceIdentityMapping.where(company_id: company.id, source_worker_id: worker_id,
            disposition: WorkforceEvidenceSearch::MAPPED).where.not(employee_id: nil).pick(:employee_id)
        end
      end

      # Needs a time entry, its mapped worker and its work date, and a
      # converted statement: a copy missing any of them is incomplete, never
      # passed on something less.
      def search_check
        key = "authorized_search_and_retrieval"
        return not_applicable(key, "no_records_owner") unless owner

        record = representative_record
        return not_applicable(key, "no_wage_time_evidence") unless record

        statement = representative_statement
        return not_applicable(key, "no_statement_evidence") unless statement

        employee_id = mapped_employee_id(record)
        return not_applicable(key, "no_mapped_worker") unless employee_id

        work_date = record.payload["work_date"].to_s[0, 10]
        return not_applicable(key, "no_work_date") unless WorkforceEvidenceRetention::DATE_FORMAT.match?(work_date)

        search = WorkforceEvidenceSearch.new(company: company)
        audits_before = retrieval_audits(record)
        # Within the record's own snapshot and type, so a source ID or worker
        # repeated across snapshots, or other records of that worker on that
        # day, can't push it off page 1.
        by_id = search.search(actor: owner, filters: { record_type: record.record_type, source_id: record.source_id,
                                                       snapshot_id: record.snapshot_id })
        by_worker = search.search(actor: owner, filters: { employee_id: employee_id, work_from: work_date, work_through: work_date,
                                                           snapshot_id: record.snapshot_id, record_type: record.record_type })
        opened = search.retrieve(actor: owner, record_id: record.id)
        revisions = opened.dig(:source_revisions, :revisions)
        expected_revisions = in_company do
          ExternalWorkforceSnapshotRecord.where(company_id: company.id, snapshot_id: record.snapshot_id, record_type: "time_entry_revision")
            .where("canonical_payload::jsonb ->> 'source_time_entry_id' = ?", record.source_id).count
        end
        from_statement = search.retrieve(actor: owner, record_id: statement.snapshot_record_id)
        detail = {
          "record_id" => record.id,
          "statement_id" => statement.id,
          "found_by_type_and_id" => by_id[:records].any? { |row| row[:id] == record.id },
          "found_by_worker_and_date" => by_worker[:records].any? { |row| row[:id] == record.id },
          "original_bytes_served" => opened.dig(:record, :canonical_payload) == record.canonical_payload,
          "checksum_verified" => opened.dig(:record, :verified) == true && opened.dig(:record, :computed_sha256) == record.payload_sha256,
          "source_revisions_linked" => revisions.is_a?(Array) && opened.dig(:source_revisions, :revisions_total) == expected_revisions &&
            revisions.size == [ expected_revisions, WorkforceEvidenceSearch::MAX_LINKED ].min,
          "audit_trail_readable" => opened[:audit_trail].is_a?(Array) && opened[:audit_trail].any?,
          "retrieval_audited" => retrieval_audits(record) == audits_before + 1,
          "statement_found_from_original" => from_statement[:statements].any? { |row| row[:id] == statement.id }
        }
        result(key, detail.except("record_id", "statement_id").values.all?(true) ? "pass" : "fail",
          detail.merge("source_revisions" => opened.dig(:source_revisions, :revisions_total) || 0))
      end

      def retrieval_audits(record)
        in_company do
          AuditLog.where(company_id: company.id, action: "external_workforce_history#evidence_retrieved",
            record_type: "ExternalWorkforceSnapshotRecord", record_id: record.id).count
        end
      end

      # --- (3) Everyone else is refused ---

      def denial_check
        key = "unauthorized_denial"
        return not_applicable(key, "no_records_owner") unless owner

        record = representative_record
        return not_applicable(key, "no_wage_time_evidence") unless record

        search = WorkforceEvidenceSearch.new(company: company)
        staff = in_company do
          User.where(organization_id: company.organization_id, role: NON_OWNER_ROLES, active: true).order(:id).limit(200)
            .detect { |user| user.can_access_company?(company.id) }
        end
        other_id = TenantScope.as_system(reason: "Find a second company for the workforce evidence rehearsal") do
          Company.where.not(id: company.id).order(:id).pick(:id)
        end
        probes = {
          "role_without_records_access" => staff ? refusal { search.retrieve(actor: staff, record_id: record.id) } : "not_run",
          "hold_by_role_without_records_access" => staff ? hold_refusal(staff) : "not_run",
          "login_inactive" => probe do
            User.where(id: owner.id).update_all(active: false)
            refusal { search.retrieve(actor: owner, record_id: record.id) }
          end,
          "unknown_record" => refusal { search.retrieve(actor: owner, record_id: (record.id + 1_000_000_000).to_s) },
          "wrong_company" => other_id ? wrong_company(other_id, record) : "not_run"
        }
        detail = { "probes" => probes }
        return result(key, "fail", detail) if probes.values.any? { |verdict| !%w[refused not_run].include?(verdict) }
        return not_applicable(key, "no_staff_without_records_access", detail) if probes["role_without_records_access"] == "not_run"
        return not_applicable(key, "no_second_company_for_wrong_company_probe", detail) if probes["wrong_company"] == "not_run"

        result(key, "pass", detail)
      end

      def hold_refusal(staff)
        probe do
          WorkforceEvidenceRetention.new(company: company).place_hold!(authorize: ->(_locked) { staff }, scope_kind: "company",
            reason: HOLD_REASON)
          "opened"
        rescue Error => error
          REFUSALS.include?(error.code) ? "refused" : "error:#{error.code}"
        end
      end

      # From another company's tenant scope, this record is neither found by
      # ID nor listed, whoever asks.
      def wrong_company(other_id, record)
        other = TenantScope.as_system(reason: "Load a second company for the workforce evidence rehearsal") { Company.find(other_id) }
        TenantScope.with_company(other.id) do
          search = WorkforceEvidenceSearch.new(company: other)
          opened = refusal { search.retrieve(actor: owner, record_id: record.id) }
          listed = refusal do
            found = search.search(actor: owner, filters: { source_id: record.source_id })
            raise Error.new("record_not_found", "Not listed.") if found[:records].none? { |row| row[:id] == record.id }
          end
          opened == "refused" && listed == "refused" ? "refused" : "opened"
        end
      end

      # --- (4) An active hold blocks expiration ---

      # On one snapshot no real hold covers: each hold scope (company,
      # snapshot, worker, work dates) is placed on its own, with no other
      # hold active, and must be the one covering hold that refuses
      # clearance. Then a company hold proves the database refuses deleting
      # held evidence and the hold, and that once released with a reason, the
      # past-retention snapshot may be cleared. A snapshot without a mapped
      # worker or dated evidence to hold is incomplete.
      def hold_check
        key = "active_hold_blocks_expiration"
        return not_applicable(key, "no_records_owner") unless owner

        current = WorkforceEvidenceRetention.new(company: company, now: @now)
        snapshot = in_company { snapshots.to_a.detect { |candidate| current.covering_holds(candidate).empty? } }
        return not_applicable(key, in_company { snapshots.exists? } ? "every_snapshot_already_held" : "no_finished_snapshot") unless snapshot

        scopes = hold_scopes(snapshot)
        missing = HOLD_SCOPES - scopes.keys
        return not_applicable(key, "no_#{missing.first}_evidence_to_hold", "snapshot_id" => snapshot.id) if missing.any?

        held_record = in_company { ExternalWorkforceSnapshotRecord.where(company_id: company.id, snapshot_id: snapshot.id).order(:id).first }
        later = WorkforceEvidenceRetention.new(company: company, now: current.retain_until(snapshot) + 1.day)
        authorize = ->(_locked) { owner }
        detail = { "snapshot_id" => snapshot.id }
        if @now < current.retain_until(snapshot)
          detail["inside_retention_refused"] = expire_refusal(current, authorize, snapshot).first == "retention_not_elapsed"
        end
        detail["scopes_block_alone"] = scopes.transform_values { |scope| scope_blocks_alone?(later, authorize, snapshot, scope) }

        hold = later.place_hold!(authorize: authorize, scope_kind: "company", reason: HOLD_REASON)
        detail["status_not_expirable"] = later.status(snapshot_id: snapshot.id)[:expirable] == false
        detail["held_record_delete_refused"] = write_refused(EVIDENCE_GUARD) do
          ExternalWorkforceSnapshotRecord.where(id: held_record.id).delete_all
        end
        detail["hold_delete_refused"] = write_refused(HOLD_DELETE_GUARD) { ExternalWorkforceEvidenceHold.where(id: hold[:id]).delete_all }
        detail["active_hold_touch_refused"] = write_refused(HOLD_ACTIVE_GUARD) do
          ExternalWorkforceEvidenceHold.where(id: hold[:id]).update_all(updated_at: Time.current + 1.second)
        end

        released = later.release_hold!(authorize: authorize, hold_id: hold[:id], reason: RELEASE_REASON)
        detail["hold_released"] = released[:active] == false && released[:release_reason] == RELEASE_REASON
        detail["released_hold_immutable"] = write_refused(HOLD_RELEASED_GUARD) do
          ExternalWorkforceEvidenceHold.where(id: hold[:id]).update_all(released_at: nil)
        end
        cleared = later.expire!(authorize: authorize, snapshot_id: snapshot.id)
        detail["expirable_after_release"] = cleared[:snapshot_id] == snapshot.id && cleared[:deleted] == false
        detail["audited"] = in_company do
          AuditLog.where(company_id: company.id, record_type: "ExternalWorkforceEvidenceHold", record_id: hold[:id])
            .pluck(:action).sort == %w[external_workforce_history#evidence_hold_placed external_workforce_history#evidence_hold_released] &&
            AuditLog.where(company_id: company.id, action: "external_workforce_history#evidence_expiration_cleared",
              record_type: "ExternalWorkforceSnapshot", record_id: snapshot.id).exists?
        end
        passed = detail.except("snapshot_id", "scopes_block_alone").values.all?(true) && detail["scopes_block_alone"].values.all?(true)
        result(key, passed ? "pass" : "fail", detail)
      end

      # One hold per scope over this snapshot's own evidence: a worker mapped
      # to a Payroll employee and a time entry's work date.
      def hold_scopes(snapshot)
        in_company do
          originals = ExternalWorkforceSnapshotRecord.where(company_id: company.id, snapshot_id: snapshot.id)
          workers = originals.where(record_type: "worker").pluck(:source_id)
          employee_id = ExternalWorkforceIdentityMapping.where(company_id: company.id, source_worker_id: workers)
            .where.not(employee_id: nil).order(:id).pick(:employee_id)
          date = originals.where(record_type: "time_entry").order(:id).pick(Arel.sql("left(canonical_payload::jsonb ->> 'work_date', 10)"))
          scopes = { "company" => { scope_kind: "company" }, "snapshot" => { scope_kind: "snapshot", snapshot_id: snapshot.id } }
          scopes["worker"] = { scope_kind: "employee", employee_id: employee_id } if employee_id
          scopes["date_range"] = { scope_kind: "date_range", covers_from: date, covers_through: date } if
            WorkforceEvidenceRetention::DATE_FORMAT.match?(date.to_s)
          scopes
        end
      end

      def scope_blocks_alone?(retention, authorize, snapshot, scope)
        probe do
          hold = retention.place_hold!(authorize: authorize, reason: HOLD_REASON, **scope)
          code, hold_ids = expire_refusal(retention, authorize, snapshot)
          retention.covering_holds(snapshot).map(&:id) == [ hold[:id] ] && code == "evidence_on_hold" && hold_ids == [ hold[:id] ]
        end
      end

      # [refusal code and the holds it named], or ["cleared", nil].
      def expire_refusal(retention, authorize, snapshot)
        probe do
          retention.expire!(authorize: authorize, snapshot_id: snapshot.id)
          [ "cleared", nil ]
        rescue Error => error
          [ error.code, error.details[:hold_ids] ]
        end
      end

      # The write, inside the company's tenant scope and its own rolled-back
      # savepoint, must be refused by the named database guard. Any other
      # database error is not a refusal, and fails the check by class.
      def write_refused(guard)
        in_company { probe { yield } }
        false
      rescue ActiveRecord::StatementInvalid => error
        raise unless guard.match?(error.message)

        true
      end
    end
  end
end
