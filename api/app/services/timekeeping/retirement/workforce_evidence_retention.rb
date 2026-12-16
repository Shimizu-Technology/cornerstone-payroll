# frozen_string_literal: true

module Timekeeping
  module Retirement
    # Retention and legal holds for retained workforce evidence (p5.01, #897).
    #
    # A records owner places a hold with a reason: on the whole company, one
    # snapshot, one worker (optionally within dates) or a range of work dates,
    # and releases it with a reason. Both are audited, and the database keeps
    # every hold and refuses any change but its one release.
    #
    # Expiration is a decision, made here and nowhere else: a snapshot (with
    # the statements, receipts, obligations and links converted from it) may
    # be cleared to expire only once its retention period has passed and no
    # active hold covers any of it. Any active hold refuses expiration
    # unconditionally. Clearing is audited; it deletes nothing, because the
    # retained evidence tables refuse every DELETE and TRUNCATE. Purging
    # cleared evidence would be a separate, named change that must call
    # expire! first.
    #
    # The retention period runs from the later of the snapshot's completion
    # and the end of the latest Guam day any of its records names (a future
    # pay date or leave day can outlast the export): 4 years, the longest of
    # the federal floors (IRS employment tax records, 4 years; FLSA payroll
    # records, 3; time cards, 2). See the runbook's review-later list.
    class WorkforceEvidenceRetention
      RETENTION_PERIOD = 4.years
      DATE_FORMAT = /\A\d{4}-\d{2}-\d{2}\z/
      # Where an original record names the worker it belongs to.
      WORKER_PATHS = [ "{user_id}", "{source_user_id}", "{snapshot,user_id}", "{snapshot,source_user_id}" ].freeze
      LOCK_NAMESPACE = "external_workforce_evidence_holds"
      PERIOD_OVERLAP = "(work_period_start IS NOT NULL AND work_period_end IS NOT NULL AND work_period_start <= :through " \
                       "AND work_period_end >= :from)"
      STATEMENT_DATE = "pay_date BETWEEN :from AND :through"
      OBLIGATION_DATE = "original_work_date BETWEEN :from AND :through"

      Error = ExternalWorkforceHistory::Error

      attr_reader :company

      def initialize(company:, now: Time.current, retention: RETENTION_PERIOD)
        @company = company
        @now = now
        @retention = retention
      end

      def place_hold!(authorize:, scope_kind:, reason:, snapshot_id: nil, employee_id: nil, covers_from: nil, covers_through: nil)
        attributes = hold_attributes(scope_kind, snapshot_id, employee_id, covers_from, covers_through)
        with_locked_company(authorize) do |locked, actor|
          hold = ExternalWorkforceEvidenceHold.create!(attributes.merge(
            company_id: locked.id, reason: reason.to_s.strip, placed_by_user: actor, placed_at: Time.current
          ))
          audit!(actor, locked, hold, "external_workforce_history#evidence_hold_placed")
          hold_payload(hold)
        end
      rescue ActiveRecord::RecordInvalid, ActiveRecord::CheckViolation, ActiveRecord::InvalidForeignKey, ActiveRecord::NotNullViolation
        raise Error.new("hold_invalid", "Give the hold a scope that matches this company and a reason of 10 to 2,000 characters.")
      end

      def release_hold!(authorize:, hold_id:, reason:)
        with_locked_company(authorize) do |locked, actor|
          hold = ExternalWorkforceEvidenceHold.lock.find_by(id: hold_id.to_s[/\A[1-9]\d*\z/], company_id: locked.id)
          raise Error.new("hold_not_found", "Hold not found.", status: :not_found) unless hold
          raise Error.new("hold_already_released", "This hold was already released.", status: :conflict) unless hold.active?

          hold.update!(released_at: Time.current, released_by_user: actor, release_reason: reason.to_s.strip)
          audit!(actor, locked, hold, "external_workforce_history#evidence_hold_released")
          hold_payload(hold)
        end
      rescue ActiveRecord::RecordInvalid, ActiveRecord::CheckViolation, ActiveRecord::InvalidForeignKey, ActiveRecord::NotNullViolation
        raise Error.new("hold_invalid", "Give a reason of 10 to 2,000 characters for releasing the hold.")
      end

      def holds(include_released: false)
        in_company do
          scope = ExternalWorkforceEvidenceHold.where(company_id: company.id).includes(:placed_by_user, :released_by_user)
          scope = scope.active unless include_released
          scope.order(placed_at: :desc, id: :desc).limit(200).map { |hold| hold_payload(hold) }
        end
      end

      def status(snapshot_id:)
        in_company do
          snapshot = find_snapshot!(snapshot_id)
          holding = covering_holds(snapshot)
          retain_until = retain_until(snapshot)
          {
            snapshot_id: snapshot.id,
            retain_until: retain_until.iso8601,
            past_retention: @now >= retain_until,
            covering_hold_ids: holding.map(&:id),
            expirable: @now >= retain_until && holding.empty?
          }
        end
      end

      # Clears a snapshot to expire, or refuses: any active hold over any of
      # its evidence first, then an unfinished retention period. Holds and
      # expiration share one per-company lock, so a hold placed at the same
      # moment either lands first and refuses, or waits.
      def expire!(authorize:, snapshot_id:)
        with_locked_company(authorize) do |locked, actor|
          snapshot = find_snapshot!(snapshot_id)
          holding = covering_holds(snapshot)
          if holding.any?
            raise Error.new("evidence_on_hold", "An active hold covers this evidence, so it cannot expire.", status: :conflict,
              details: { hold_ids: holding.map(&:id) })
          end
          retain_until = retain_until(snapshot)
          if @now < retain_until
            raise Error.new("retention_not_elapsed", "This evidence is still inside its retention period.", status: :conflict,
              details: { retain_until: retain_until.iso8601 })
          end

          AuditLog.record!(
            user: actor, organization_id: locked.organization_id, company_id: locked.id,
            action: "external_workforce_history#evidence_expiration_cleared", record_type: "ExternalWorkforceSnapshot",
            record_id: snapshot.id, event_category: "configuration",
            metadata: { snapshot_key: snapshot.snapshot_key, retain_until: retain_until.iso8601, deleted: false }
          )
          { snapshot_id: snapshot.id, retain_until: retain_until.iso8601, cleared_at: Time.current.iso8601, deleted: false }
        end
      end

      # Every active hold that reaches any evidence in the snapshot. A worker
      # hold reaches a snapshot holding anything of that worker's, whatever
      # its dates; a date hold reaches one holding anything dated within it.
      def covering_holds(snapshot)
        first_covering_holds(snapshot, limit: nil).first
      end

      # [the first `limit` covering holds by ID, how many cover in all]. The
      # active holds are read in batches, and only the first `limit` kept.
      def first_covering_holds(snapshot, limit:)
        kept = []
        total = 0
        in_company do
          ExternalWorkforceEvidenceHold.active.where(company_id: company.id).find_each(batch_size: 100) do |hold|
            next unless covers?(hold, snapshot)

            total += 1
            kept << hold if limit.nil? || kept.size < limit
          end
        end
        [ kept, total ]
      end

      def retain_until(snapshot)
        @retain_until ||= {}
        @retain_until[snapshot.id] ||= begin
          completed = snapshot.completed_at || snapshot.created_at
          latest = in_company do
            WorkforceEvidenceDates.latest_date(ExternalWorkforceSnapshotRecord.where(company_id: company.id, snapshot_id: snapshot.id))
          end
          anchor = latest ? [ completed, WorkforceEvidenceDates::Parsing.zone.local(latest.year, latest.month, latest.day).end_of_day ].max : completed
          anchor + @retention
        end
      end

      private

      def in_company(&)
        TenantScope.with_company(company.id, &)
      end

      # Organization and company FOR SHARE, the authorizer, then the records
      # owner check on the actor it returns, then the per-company hold lock.
      def with_locked_company(authorize)
        Current.prevent_view_as_side_effects!
        in_company do
          ExternalWorkforceEvidenceHold.transaction do
            ActiveRecord::Base.uncached do
              locked_org = OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
              locked = Company.lock("FOR SHARE").find(company.id)
              unless locked.organization_id == locked_org.id && locked_org.active? && !locked.practice_copy?
                raise Error.new("company_unavailable", "This company is unavailable.", status: :not_found)
              end

              locked.association(:organization).target = locked_org
              actor = WorkforceEvidenceOwner.require!(authorize.call(locked), locked)
              ActiveRecord::Base.connection.execute(
                "SELECT pg_advisory_xact_lock(hashtextextended(#{ActiveRecord::Base.connection.quote("#{LOCK_NAMESPACE}:#{locked.id}")}, 0))"
              )
              yield locked, actor
            end
          end
        end
      end

      def find_snapshot!(snapshot_id)
        snapshot = ExternalWorkforceSnapshot.find_by(id: snapshot_id.to_s[/\A[1-9]\d*\z/], company_id: company.id)
        raise Error.new("snapshot_not_found", "Snapshot not found.", status: :not_found) unless snapshot

        snapshot
      end

      def hold_attributes(scope_kind, snapshot_id, employee_id, covers_from, covers_through)
        kind = scope_kind.to_s
        raise Error.new("hold_invalid", "Choose company, snapshot, employee or date_range for the hold.") unless
          ExternalWorkforceEvidenceHold::SCOPE_KINDS.include?(kind)

        attributes = { scope_kind: kind, source_system: "aire" }
        in_company do
          case kind
          when "snapshot"
            attributes[:snapshot_id] = find_snapshot!(snapshot_id).id
          when "employee"
            employee = Employee.find_by(id: employee_id.to_s[/\A[1-9]\d*\z/], company_id: company.id)
            raise Error.new("employee_not_found", "Employee not found.", status: :not_found) unless employee

            attributes[:employee_id] = employee.id
            attributes.merge!(dates(covers_from, covers_through, required: false))
          when "date_range"
            attributes.merge!(dates(covers_from, covers_through, required: true))
          end
        end
        attributes
      end

      def dates(from, through, required:)
        return {} if !required && from.blank? && through.blank?

        first = parse_date(from)
        last = parse_date(through)
        raise Error.new("hold_dates_invalid", "Give both dates as YYYY-MM-DD, the first on or before the last.") unless
          first && last && first <= last

        { covers_from: first, covers_through: last }
      end

      def parse_date(value)
        value.is_a?(Date) ? value : (DATE_FORMAT.match?(value.to_s) && Date.iso8601(value.to_s))
      rescue Date::Error
        nil
      end

      def covers?(hold, snapshot)
        case hold.scope_kind
        when "company" then true
        when "snapshot" then hold.snapshot_id == snapshot.id
        when "employee" then worker_evidence?(snapshot, hold.employee_id, hold.covers_from, hold.covers_through)
        when "date_range" then dated_evidence?(snapshot, hold.covers_from, hold.covers_through)
        else true
        end
      end

      # A worker hold reaches any snapshot holding anything of that worker's:
      # a converted statement or obligation, or an original record naming any
      # AIRE worker ID mapped (or proposed) to the employee in any snapshot of
      # the company. Mappings are kept company-wide across imports
      # (IdentityMapper), so a later snapshot is held even before it is mapped
      # or converted.
      #
      # A worker hold with dates reaches only that worker's evidence within
      # them: converted rows in the dates, or the worker's original records
      # whose evidence touches them.
      def worker_evidence?(snapshot, employee_id, from = nil, through = nil)
        dated = from.present? && through.present?
        converted = [ ExternalWorkforceStatementRecord, ExternalWorkforcePayrollObligation ].any? do |model|
          scope = model.where(company_id: company.id, external_workforce_snapshot_id: snapshot.id, employee_id: employee_id)
          (dated ? within_dates(model, scope, from, through) : scope).exists?
        end
        return true if converted

        worker_ids = ExternalWorkforceIdentityMapping.where(company_id: company.id)
          .where("employee_id = :employee OR proposed_employee_id = :employee", employee: employee_id).distinct.pluck(:source_worker_id)
        return false if worker_ids.empty?

        named = WORKER_PATHS.map do |path|
          ActiveRecord::Base.sanitize_sql_array([ "canonical_payload::jsonb #>> ? IN (?)", path, worker_ids ])
        end
        worker = ActiveRecord::Base.sanitize_sql_array([ "(record_type = 'worker' AND source_id IN (?))", worker_ids ])
        records = ExternalWorkforceSnapshotRecord.where(company_id: company.id, snapshot_id: snapshot.id).where(([ worker ] + named).join(" OR "))
        dated ? touching?(records, from, through) : records.exists?
      end

      # Statements in the dates by their work period or pay date,
      # obligations by their work period or original work date.
      def within_dates(model, scope, from, through)
        fallback = model == ExternalWorkforceStatementRecord ? STATEMENT_DATE : OBLIGATION_DATE
        scope.where("#{PERIOD_OVERLAP} OR #{fallback}", from: from, through: through)
      end

      def touching?(records, from, through)
        records.where(WorkforceEvidenceDates.candidate_sql(from, through)).find_each(batch_size: 500) do |record|
          return true if WorkforceEvidenceDates.overlaps?(record.payload, from, through)
        rescue JSON::ParserError
          return true
        end
        false
      end

      # A date hold reaches any snapshot holding a converted statement or
      # obligation in its dates, or any original record whose evidence touches
      # them (WorkforceEvidenceDates: pay documents and periods, exclusions,
      # overnight work), converted or not.
      def dated_evidence?(snapshot, from, through)
        converted = [ ExternalWorkforceStatementRecord, ExternalWorkforcePayrollObligation ].any? do |model|
          within_dates(model, model.where(company_id: company.id, external_workforce_snapshot_id: snapshot.id), from, through).exists?
        end
        converted || touching?(ExternalWorkforceSnapshotRecord.where(company_id: company.id, snapshot_id: snapshot.id), from, through)
      end

      def audit!(actor, locked, hold, action)
        AuditLog.record!(
          user: actor, organization_id: locked.organization_id, company_id: locked.id, action: action,
          record_type: "ExternalWorkforceEvidenceHold", record_id: hold.id, event_category: "configuration",
          metadata: { scope_kind: hold.scope_kind, snapshot_id: hold.snapshot_id, employee_id: hold.employee_id,
                      covers_from: hold.covers_from&.iso8601, covers_through: hold.covers_through&.iso8601 }.compact
        )
      end

      def hold_payload(hold)
        {
          id: hold.id,
          active: hold.active?,
          scope_kind: hold.scope_kind,
          snapshot_id: hold.snapshot_id,
          employee_id: hold.employee_id,
          covers_from: hold.covers_from&.iso8601,
          covers_through: hold.covers_through&.iso8601,
          reason: hold.reason,
          placed_by: hold.placed_by_user&.name,
          placed_at: hold.placed_at.iso8601,
          released_by: hold.released_by_user&.name,
          released_at: hold.released_at&.iso8601,
          release_reason: hold.release_reason
        }
      end
    end
  end
end
