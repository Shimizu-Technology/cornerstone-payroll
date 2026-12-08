# frozen_string_literal: true

module ExternalWorkforceHistory
  # Carries AIRE's cutoff history, effective cutoff state and cutoff
  # acknowledgments from a verified snapshot into the native p3.06 timekeeping
  # cutoff tables (p3.15, #888). It only reads the snapshot; it never touches
  # AIRE, never sends a notice or reminder, and never changes a pay period.
  #
  # What is carried, per pay period AIRE and Payroll share (the one regular run
  # with the same start, end and pay dates):
  # - every cutoff change (lock now, change, reset) becomes one append-only
  #   TimekeepingCutoffEvent with AIRE's values, reason, actor and original
  #   time, and the pay period's cutoff row takes the resulting cutoff and
  #   notice version;
  # - every manager and worker acknowledgment becomes one acknowledgment on the
  #   native notice (pay period, notice version, cutoff time) and stage it
  #   matches. Because a native acknowledgment is exactly that tuple, a manager
  #   or kiosk worker who acknowledged the notice AIRE had in effect still has
  #   acknowledged it, and a later change of notice or stage asks again.
  #
  # Nothing is guessed. An acknowledgment from someone without a matched
  # identity mapping (or, for a manager, without a verified Payroll sign-in),
  # a record for a pay period Payroll cannot match, or a notice that does not
  # match a native notice is recorded as unresolved in the run receipt and
  # retried by the next run. A change AIRE made after Payroll already has its
  # own change for that pay period is skipped, never merged: a rerun can never
  # overwrite a native change or acknowledgment.
  #
  # A source record is carried once. The ledger (one row per source record)
  # makes reruns, including reruns from a refreshed snapshot, no-ops for what
  # is already settled.
  class CutoffCarry
    RECORD_TYPES = %w[payroll_calendar_period payroll_calendar_period_revision payroll_cutoff_acknowledgement].freeze
    REVISION = "payroll_calendar_period_revision"
    ACKNOWLEDGEMENT = "payroll_cutoff_acknowledgement"
    MANIFEST_ITEM_LIMIT = 200
    REASON_LIMIT = TimekeepingCutoffEvent::REASON_MAX
    LABEL_LIMIT = 200
    SOURCE_SYSTEM = "aire"

    Resolution = Data.define(:user, :employee, :code, :detail)
    Notice = Data.define(:version, :cutoff_at, :effective_from)

    def initialize(company:, snapshot_id:, authorize:, now: Time.current)
      @company = company
      @snapshot_id = snapshot_id
      @authorize = authorize
      @now = now
    end

    # Computes exactly what an execute would do, inside a transaction that is
    # rolled back, so the preview and the run cannot disagree.
    def preview
      perform(execute: false)
    end

    def execute
      perform(execute: true)
    end

    private

    def perform(execute:)
      raise Error.new("module_switched_off", "Cutoff controls are switched off for this company.", status: :not_found) unless
        Timekeeping::Cutoff.enabled?(@company)

      Timekeeping::Cutoff.with_enabled_company(@company) do |locked_company|
        @company = locked_company
        @actor = @authorize.call(locked_company)
        ActiveRecord::Base.connection.execute(
          "SELECT pg_advisory_xact_lock(hashtextextended('external_workforce_cutoff_carry:#{locked_company.id}', 0))"
        )
        @snapshot = load_snapshot!
        @counts = Hash.new(0)
        @items = { "unresolved" => [], "skipped" => [], "conflicts" => [] }
        @truncated = Hash.new(false)
        @unmapped_actors = Set.new
        @created = Set.new
        @periods = []
        @run_id = reserve_run_id
        result = nil
        ApplicationRecord.transaction(requires_new: true) do
          result = carry!
          raise ActiveRecord::Rollback unless execute
        end
        result.merge(dry_run: !execute)
      end
    end

    def load_snapshot!
      snapshot = ExternalWorkforceSnapshot.where(company_id: @company.id, source_system: SOURCE_SYSTEM)
        .lock("FOR SHARE").find_by(id: @snapshot_id.to_s[/\A[1-9]\d{0,18}\z/])
      raise Error.new("snapshot_not_found", "That snapshot was not found.", status: :not_found) unless snapshot
      unless snapshot.status == "verified"
        raise Error.new("snapshot_not_verified", "Verify this snapshot's checksums before carrying its cutoff history.",
          status: :conflict)
      end

      snapshot
    end

    def reserve_run_id
      ApplicationRecord.connection.select_value(
        "SELECT nextval(pg_get_serial_sequence('external_workforce_cutoff_carry_runs', 'id'))"
      ).to_i
    end

    def carry!
      load_source!
      load_context!
      period_keys.each { |period_source_id| carry_period!(period_source_id) }

      run = create_run!
      audit!(run)
      summary(run)
    end

    # --- reading the snapshot ------------------------------------------------

    def load_source!
      @periods_by_source = {}
      @revisions_by_period = Hash.new { |hash, key| hash[key] = [] }
      @acks_by_period = Hash.new { |hash, key| hash[key] = [] }
      @input_lines = []
      ExternalWorkforceSnapshotRecord.where(company_id: @company.id, snapshot_id: @snapshot.id, record_type: RECORD_TYPES)
        .order(:record_type, :source_id).find_each do |record|
          unless record.checksum_verified?
            raise Error.new("record_checksum_mismatch", "#{record.record_type} #{record.source_id} no longer matches its stored checksum.",
              status: :conflict, details: { record_type: record.record_type, source_id: record.source_id })
          end

          @input_lines << "#{record.record_type}\t#{record.source_id}\t#{record.payload_sha256}\n"
          payload = record.payload
          case record.record_type
          when "payroll_calendar_period" then @periods_by_source[record.source_id] = payload
          when REVISION then @revisions_by_period[payload["payroll_calendar_period_id"].to_s] << [ record, payload ]
          when ACKNOWLEDGEMENT then @acks_by_period[payload["payroll_calendar_period_id"].to_s] << [ record, payload ]
          end
        end
    end

    def load_context!
      @ledger = ExternalWorkforceCutoffCarryRecord.where(company_id: @company.id, source_system: SOURCE_SYSTEM)
        .index_by { |row| [ row.record_type, row.source_id ] }
      @mappings = ExternalWorkforceIdentityMapping.where(company_id: @company.id, source_system: SOURCE_SYSTEM)
        .index_by(&:source_worker_id)
      @users_by_employee = {}
    end

    def period_keys
      (@periods_by_source.keys + @revisions_by_period.keys + @acks_by_period.keys).uniq.sort_by { |key| [ key.to_i, key ] }
    end

    # --- one pay period --------------------------------------------------------

    def carry_period!(period_source_id)
      revisions = @revisions_by_period.fetch(period_source_id, [])
      acks = @acks_by_period.fetch(period_source_id, [])
      return if revisions.empty? && acks.empty?

      if period_source_id.empty?
        (revisions + acks).each do |record, _payload|
          next if settled?(record, ledger_for(record))

          skipped!(record, "source_incomplete", "payroll_calendar_period_id is missing")
        end
        return
      end

      pay_period = pay_period_for(period_source_id)
      unless pay_period.is_a?(PayPeriod)
        code, detail = pay_period
        (revisions + acks).each do |record, _payload|
          next if settled?(record, ledger_for(record))

          unresolved!(record, code, detail)
        end
        return
      end

      @row = TimekeepingCutoff.where(company_id: @company.id, pay_period_id: pay_period.id).lock.first
      @events = @row ? @row.events.order(:notice_version).to_a : []
      @period_touched = false
      parsed_revisions(revisions).each { |record, revision| carry_revision!(record, revision, pay_period) }
      acks.sort_by { |record, _payload| [ record.source_id.to_i, record.source_id ] }
        .each { |record, payload| carry_acknowledgement!(record, payload, pay_period) }
      note_period!(pay_period) if @period_touched
    end

    # The Payroll pay period AIRE's calendar period stands for: the one regular
    # run with the same start, end and pay dates. Otherwise [code, detail].
    def pay_period_for(period_source_id)
      payload = @periods_by_source[period_source_id]
      return [ "period_not_in_snapshot", "AIRE calendar period #{period_source_id} is not in this snapshot." ] unless payload

      dates = Source.period_dates(payload)
      return [ "unmapped_period", "AIRE calendar period #{period_source_id} has no valid start, end and pay dates." ] unless dates

      matches = PayPeriod.where(company_id: @company.id).portal_submission_runs
        .where(start_date: dates[0], end_date: dates[1], pay_date: dates[2]).limit(2).to_a
      return matches.first if matches.one?

      detail = "#{dates[0].iso8601} to #{dates[1].iso8601}, paid #{dates[2].iso8601}"
      return [ "unmapped_period", "No Payroll pay period matches AIRE period #{detail}." ] if matches.empty?

      [ "ambiguous_period", "More than one Payroll pay period matches AIRE period #{detail}." ]
    end

    def parsed_revisions(revisions)
      parsed = revisions.filter_map do |record, payload|
        next if settled?(record, ledger_for(record))

        [ record, Source.revision(record.source_id, payload) ]
      rescue Source::Invalid => error
        skipped!(record, error.code, error.message)
        nil
      end
      parsed.sort_by { |record, revision| [ revision.schedule_version, record.source_id.to_i, record.source_id ] }
    end

    # --- cutoff changes ----------------------------------------------------------

    def carry_revision!(record, revision, pay_period)
      existing = ledger_for(record)
      change = revision.change
      return skipped!(record, "not_a_cutoff_change", "This calendar revision did not change the cutoff.", existing: existing) unless change

      if native_change_exists?
        return skipped!(record, "native_change_exists",
          "Payroll already has its own cutoff change for this pay period, so this AIRE change was not carried.",
          pay_period: pay_period, existing: existing)
      end

      ledger = ensure_ledger!(record, existing)
      row = @row ||= TimekeepingCutoff.create_or_find_by!(company_id: @company.id, pay_period_id: pay_period.id)
      row.lock!
      version = row.notice_version + 1
      reset = change.action == "reset"
      row.update!(cutoff_source: reset ? "policy" : "override", override_cutoff_at: reset ? nil : change.cutoff_at, notice_version: version)

      actor = event_actor(change)
      reason = change.reason.truncate(REASON_LIMIT, omission: "…")
      event = TimekeepingCutoffEvent.create!(
        company_id: @company.id, timekeeping_cutoff: row, pay_period: pay_period,
        actor_user_id: actor[:user]&.id, external_actor_label: actor[:label], external_carry_record_id: ledger.id,
        action: change.action, previous_cutoff_at: change.previous_cutoff_at, cutoff_at: change.cutoff_at,
        policy_cutoff_at: change.policy_cutoff_at, reason: reason, request_id: request_id_for(record), notice_version: version,
        created_at: change.set_at
      )
      @events << event
      notice_id = [ pay_period.id, version, change.cutoff_at.to_i ].join(".")
      detail = +"notice_id=#{notice_id}"
      detail << " reason_truncated" if reason != change.reason
      carried!(ledger, event, "carried", detail: detail, pay_period: pay_period, version: version, digest: digest(notice_id))
      @counts["carried_events"] += 1
      @period_touched = true
    end

    # AIRE changes are carried only while Payroll has none of its own for the
    # pay period: the cutoff row's notice version equals the carried changes.
    def native_change_exists?
      @events.any? { |event| !event.carried? } || (@row && @row.notice_version != @events.size)
    end

    # The Payroll user behind a change, or AIRE's own label for who made it.
    def event_actor(change)
      user = change.actor_source_id && staff_user_for(change.actor_source_id).user
      return { user: user, label: nil } if user

      origin = change.actor_system == "cornerstone_payroll" ? "Payroll" : "AIRE"
      label = "#{change.actor_name || 'Actor not recorded'} (#{[ change.actor_role, origin ].compact.join(', ')})"
      { user: nil, label: label.truncate(LABEL_LIMIT) }
    end

    # A deterministic request id, so a carried change is its own replay key and
    # can never collide with a request id an operator generates.
    def request_id_for(record)
      hex = Digest::SHA256.hexdigest("external_workforce_cutoff_carry:#{@company.id}:#{SOURCE_SYSTEM}:#{record.source_id}")
      "#{hex[0, 8]}-#{hex[8, 4]}-5#{hex[13, 3]}-a#{hex[17, 3]}-#{hex[20, 12]}"
    end

    # --- acknowledgments ---------------------------------------------------------

    def carry_acknowledgement!(record, payload, pay_period)
      existing = ledger_for(record)
      return if settled?(record, existing)

      ack = begin
        Source.acknowledgement(record.source_id, payload)
      rescue Source::Invalid => error
        return skipped!(record, error.code, error.message, existing: existing)
      end

      resolution = ack.audience == :manager ? staff_user_for(ack.user_source_id) : worker_for(ack.user_source_id)
      unless resolution.code.nil?
        @unmapped_actors << ack.user_source_id
        return unresolved!(record, resolution.code, resolution.detail, pay_period: pay_period, existing: existing)
      end

      notice = notice_for(pay_period, ack)
      unless notice
        return unresolved!(record, "notice_mismatch",
          "AIRE acknowledged a cutoff of #{ack.cutoff_at.iso8601} that matches no native notice for this pay period.",
          pay_period: pay_period, existing: existing)
      end

      identity = { company_id: @company.id, pay_period_id: pay_period.id, notice_version: notice.version,
                   cutoff_at: notice.cutoff_at, stage: ack.stage }
      identity = identity.merge(resolution.user ? { user_id: resolution.user.id } : { employee_id: resolution.employee.id })
      notice_id = [ pay_period.id, notice.version, notice.cutoff_at.to_i ].join(".")
      ledger = ensure_ledger!(record, existing)
      native = TimekeepingCutoffAcknowledgement.find_by(identity)
      code = "native_exists"
      unless native
        surface = resolution.user ? (resolution.user.time_supervisor? ? "supervisor" : "staff") : ack.surface
        native = TimekeepingCutoffAcknowledgement.create_or_find_by!(identity) do |row|
          row.surface = surface
          row.acknowledged_at = ack.acknowledged_at
        end
        code = "carried"
      end
      carried!(ledger, native, code, detail: "notice_id=#{notice_id} stage=#{ack.stage}", pay_period: pay_period,
        version: notice.version, digest: digest("#{notice_id}:#{ack.stage}"))
      @counts[code == "carried" ? "carried_acknowledgements" : "acknowledgements_already_native"] += 1
      @period_touched = true
    end

    # The native notice an acknowledgment belongs to: the one in effect when
    # AIRE recorded it if its cutoff matches, else the only notice with that
    # cutoff. Notice 0 is the pay schedule's own cutoff.
    def notice_for(pay_period, ack)
      notices = [ Notice.new(version: 0, cutoff_at: Timekeeping::Cutoff.policy_cutoff_at(pay_period), effective_from: nil) ]
      notices += @events.map { |event| Notice.new(version: event.notice_version, cutoff_at: event.cutoff_at, effective_from: event.created_at) }
      notices = notices.select(&:cutoff_at)
      same_cutoff = ->(notice) { notice.cutoff_at.to_i == ack.cutoff_at.to_i }
      in_effect = notices.select { |notice| notice.effective_from.nil? || notice.effective_from <= ack.acknowledged_at }.max_by(&:version)
      return in_effect if in_effect && same_cutoff.call(in_effect)

      matches = notices.select(&same_cutoff)
      matches.one? ? matches.first : nil
    end

    # --- who ---------------------------------------------------------------------

    def worker_for(source_id)
      mapping = @mappings[source_id]
      refusal = mapping_refusal(source_id, mapping)
      return refusal if refusal

      employee = Employee.where(company_id: @company.id).find_by(id: mapping.employee_id)
      return Resolution.new(user: nil, employee: employee, code: nil, detail: nil) if employee

      Resolution.new(user: nil, employee: nil, code: "unmapped_actor", detail: "The matched employee is no longer in this company.")
    end

    # A manager's acknowledgment lands on a Payroll user only when the AIRE
    # user is matched to an employee, an operator verified that person's
    # sign-in, and exactly one active staff sign-in who may review this
    # company's cutoff is linked to the employee.
    def staff_user_for(source_id)
      mapping = @mappings[source_id]
      refusal = mapping_refusal(source_id, mapping)
      return refusal if refusal

      unless mapping.login_link_status == "verified"
        return Resolution.new(user: nil, employee: nil, code: "login_link_unverified",
          detail: "AIRE user #{source_id} is matched but their Payroll sign-in is not verified.")
      end

      users = users_for_employee(mapping.employee_id)
      return Resolution.new(user: users.first, employee: nil, code: nil, detail: nil) if users.one?

      code = users.empty? ? "no_staff_login" : "ambiguous_staff_login"
      Resolution.new(user: nil, employee: nil, code: code,
        detail: "AIRE user #{source_id} has #{users.size} Payroll staff sign-ins that can review this company's cutoff.")
    end

    def mapping_refusal(source_id, mapping)
      if mapping.nil?
        return Resolution.new(user: nil, employee: nil, code: "unmapped_actor",
          detail: "AIRE user #{source_id} has no identity mapping in this company.")
      end
      return if mapping.disposition == "matched" && mapping.employee_id

      Resolution.new(user: nil, employee: nil, code: "unmapped_actor",
        detail: "AIRE user #{source_id} is #{mapping.disposition.tr('_', ' ')}, not matched to an employee.")
    end

    def users_for_employee(employee_id)
      @users_by_employee[employee_id] ||= EmployeeAccountLink.portal_eligible
        .where(company_id: @company.id, employee_id: employee_id, status: "active")
        .joins(:user).where(users: { active: true }).includes(:user).map(&:user).uniq
        .select { |user| Timekeeping::ShiftReview.can_review_company?(user: user, company: @company) }
    end

    # --- ledger and bookkeeping ---------------------------------------------------

    # A record already settled by an earlier run is left exactly as it is. A
    # source record whose bytes changed since is reported, never reprocessed.
    def settled?(record, existing)
      return false unless existing

      if existing.payload_sha256 != record.payload_sha256
        conflict!(record, existing)
        return true
      end
      return false if existing.unresolved?

      @counts["unchanged"] += 1
      true
    end

    def ledger_for(record)
      @ledger[[ record.record_type, record.source_id ]]
    end

    def ensure_ledger!(record, existing)
      return existing if existing

      created = ExternalWorkforceCutoffCarryRecord.create!(
        common_attrs(record).merge(disposition: "unresolved", reason_code: "pending_native_write", attempts: 1)
      )
      @created << created.id
      @ledger[[ record.record_type, record.source_id ]] = created
    end

    def common_attrs(record)
      { company_id: @company.id, source_system: SOURCE_SYSTEM, record_type: record.record_type, source_id: record.source_id,
        payload_sha256: record.payload_sha256, snapshot_id: @snapshot.id, snapshot_record_id: record.id,
        first_run_id: @run_id, last_run_id: @run_id }
    end

    def carried!(ledger, native, code, detail:, pay_period:, version:, digest:)
      settle!(ledger, "carried", code, detail: detail, pay_period: pay_period, native: native, version: version, digest: digest)
    end

    def skipped!(record, code, detail, pay_period: nil, existing: nil)
      settle!(ensure_ledger!(record, existing || ledger_for(record)), "skipped", code, detail: detail, pay_period: pay_period)
      @counts["skipped"] += 1
      note_item!("skipped", record, code, detail)
    end

    def unresolved!(record, code, detail, pay_period: nil, existing: nil)
      settle!(ensure_ledger!(record, existing || ledger_for(record)), "unresolved", code, detail: detail, pay_period: pay_period)
      @counts["unresolved"] += 1
      note_item!("unresolved", record, code, detail)
    end

    # A row created in this run is on its first attempt; a retried one counts
    # another.
    def settle!(ledger, disposition, code, detail:, pay_period:, native: nil, version: nil, digest: nil)
      attempts = @created.include?(ledger.id) ? ledger.attempts : ledger.attempts + 1
      ledger.update!(
        disposition: disposition, reason_code: code, reason_detail: detail&.truncate(500), pay_period_id: pay_period&.id,
        native_type: native&.class&.name, native_id: native&.id, notice_version: version, notice_digest: digest,
        last_run_id: @run_id, attempts: attempts
      )
      ledger
    end

    def conflict!(record, existing)
      @counts["conflicts"] += 1
      note_item!("conflicts", record, "source_changed",
        "Source bytes changed since this record was first carried (was #{existing.payload_sha256.first(12)}, now #{record.payload_sha256.first(12)}). " \
        "The first result stands; nothing was overwritten.")
    end

    def note_item!(bucket, record, code, detail)
      list = @items.fetch(bucket)
      if list.size >= MANIFEST_ITEM_LIMIT
        @truncated[bucket] = true
        return
      end

      list << { "record_type" => record.record_type, "source_id" => record.source_id, "reason_code" => code,
                "detail" => detail.to_s.truncate(300) }
    end

    def note_period!(pay_period)
      row = @row
      @periods << {
        "pay_period_id" => pay_period.id, "notice_version" => row&.notice_version.to_i,
        "cutoff_source" => row&.cutoff_source || "policy",
        "cutoff_at" => (row&.override? ? row.override_cutoff_at : Timekeeping::Cutoff.policy_cutoff_at(pay_period))&.iso8601
      }
    end

    def digest(text)
      Digest::SHA256.hexdigest(text)
    end

    def counts_json
      keys = %w[carried_events carried_acknowledgements acknowledgements_already_native unchanged skipped unresolved conflicts]
      keys.index_with { |key| @counts[key] }.merge("unmapped_actors" => @unmapped_actors.size)
    end

    def manifest_json
      {
        "snapshot_key" => @snapshot.snapshot_key, "bundle_sha256" => @snapshot.bundle_sha256,
        "items" => @items, "truncated" => @truncated.select { |_bucket, value| value }.keys,
        "periods" => @periods
      }
    end

    def create_run!
      ExternalWorkforceCutoffCarryRun.create!(
        id: @run_id, company_id: @company.id, source_system: SOURCE_SYSTEM, snapshot: @snapshot, actor_user: @actor,
        input_sha256: Digest::SHA256.hexdigest(@input_lines.sort.join), counts: counts_json, manifest: manifest_json,
        created_at: @now
      )
    end

    def audit!(run)
      AuditLog.record!(
        user: @actor, company_id: @company.id, action: "external_workforce_history#cutoff_carry_executed",
        record_type: "ExternalWorkforceCutoffCarryRun", record_id: run.id,
        subject_name: "Cutoff carry from snapshot #{@snapshot.snapshot_key}", event_category: "configuration",
        metadata: { snapshot_id: @snapshot.id, snapshot_key: @snapshot.snapshot_key, bundle_sha256: @snapshot.bundle_sha256,
                    input_sha256: run.input_sha256, counts: run.counts }
      )
    end

    def summary(run)
      {
        run_id: run.id,
        snapshot: { id: @snapshot.id, snapshot_key: @snapshot.snapshot_key, bundle_sha256: @snapshot.bundle_sha256 },
        input_sha256: run.input_sha256, counts: run.counts, manifest: run.manifest
      }
    end
  end
end
