# frozen_string_literal: true

module ExternalWorkforceHistory
  # Carries AIRE's cutoff history, effective cutoff state and cutoff
  # acknowledgments from a verified snapshot into the native p3.06 timekeeping
  # cutoff tables (p3.15, #888). It only reads the snapshot; it never touches
  # AIRE, never sends a notice or reminder, and never changes a pay period.
  #
  # What is carried, per pay period AIRE and Payroll share (the one regular run
  # with the same start, end and pay dates). AIRE publications are walked in
  # schedule version order, tracking the override each one carries:
  # - a publication that brings a new override (lock now or change) becomes one
  #   append-only TimekeepingCutoffEvent with AIRE's values, reason, actor and
  #   original time, and the pay period's cutoff row takes the resulting cutoff
  #   and notice version;
  # - a policy publication while a carried override is active is AIRE's reset:
  #   one "reset" event, and the cutoff row returns to the policy cutoff;
  # - a publication that repeats the active override (or a policy publication
  #   with nothing to reset) changes no cutoff. It is skipped, but still maps to
  #   the notice in effect so an acknowledgment of it is carried accurately;
  # - every acknowledgment names the publication it acknowledged. It becomes
  #   one acknowledgment on the native notice that publication maps to (pay
  #   period, notice version, cutoff time) and AIRE's stage. AIRE records no
  #   surface, so the audience comes from the AIRE user: owners, admins and
  #   managers acknowledge as managers (a Payroll user), employees at the kiosk
  #   (an employee), and a manager who also clocks in acknowledged on both, so
  #   one AIRE row carries to both.
  #
  # Nothing is guessed. An acknowledgment from someone without a matched
  # identity mapping (or, for a manager, without a verified Payroll sign-in),
  # a record for a pay period Payroll cannot match, or a publication whose
  # cutoff does not match its native notice is recorded as unresolved in the run
  # receipt and retried by the next run. A change AIRE made after Payroll
  # already has its own change for that pay period is skipped, never merged: a
  # rerun can never overwrite a native change or acknowledgment.
  #
  # An older revision never overtakes a newer one. A revision is carried only
  # when its schedule version is above every revision of that pay period the
  # ledger already settled, from this snapshot or any earlier one, so a
  # snapshot that turns up late with a revision nobody has seen cannot push the
  # effective cutoff back; it is skipped as superseded_revision. An
  # acknowledgment of the period's current publication is carried only when its
  # publication_version is the period's current lock_version, as in AIRE, where
  # the version is part of the acknowledgment's identity; a stale one stays
  # unresolved instead of becoming current.
  #
  # A source record is carried once. The ledger (one row per source record)
  # makes reruns, including reruns from a refreshed snapshot, no-ops for what
  # is already settled.
  class CutoffCarry
    RECORD_TYPES = %w[worker payroll_calendar_period payroll_calendar_period_revision payroll_cutoff_acknowledgement].freeze
    WORKER = "worker"
    REVISION = "payroll_calendar_period_revision"
    ACKNOWLEDGEMENT = "payroll_cutoff_acknowledgement"
    STAFF_ROLES = %w[owner admin manager].freeze
    RESET_ACTOR_LABEL = "AIRE calendar (no actor recorded)"
    MANIFEST_ITEM_LIMIT = 200
    REASON_LIMIT = TimekeepingCutoffEvent::REASON_MAX
    LABEL_LIMIT = 200
    SOURCE_SYSTEM = "aire"

    Resolution = Data.define(:user, :employee, :code, :detail)
    Notice = Data.define(:version, :cutoff_at)
    # What the walk learned about one AIRE publication: the native notice it
    # maps to (nil when that notice was not carried) and the cutoff AIRE had.
    Publication = Data.define(:source_id, :schedule_version, :notice_version, :cutoff_at)
    # Where the walk of one pay period's publications stands.
    WalkState = Struct.new(:override_id, :cutoff_at, :notice_version)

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
        Timekeeping::Cutoff.controls_enabled?(@company)

      Timekeeping::Cutoff.with_controls_enabled_company(@company) do |locked_company|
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
        result = result.merge(dry_run: !execute)
        # A preview writes no run receipt, so there is no run to point at.
        execute ? result : result.merge(run_id: nil)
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
      @workers_by_source = {}
      @periods_by_source = {}
      @revisions_by_period = Hash.new { |hash, key| hash[key] = [] }
      @acks_by_period = Hash.new { |hash, key| hash[key] = [] }
      @input_lines = []
      ExternalWorkforceSnapshotRecord.where(company_id: @company.id, snapshot_id: @snapshot.id, record_type: RECORD_TYPES)
        .find_each do |record|
          unless record.checksum_verified?
            raise Error.new("record_checksum_mismatch", "#{record.record_type} #{record.source_id} no longer matches its stored checksum.",
              status: :conflict, details: { record_type: record.record_type, source_id: record.source_id })
          end

          @input_lines << "#{record.record_type}\t#{record.source_id}\t#{record.payload_sha256}\n"
          payload = record.payload
          case record.record_type
          when WORKER then @workers_by_source[record.source_id] = payload
          when "payroll_calendar_period" then @periods_by_source[record.source_id] = payload
          when REVISION then @revisions_by_period[payload["payroll_calendar_period_id"].to_s.strip] << [ record, payload ]
          when ACKNOWLEDGEMENT then @acks_by_period[payload["payroll_calendar_period_id"].to_s.strip] << [ record, payload ]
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
      walk_revisions!(revisions, pay_period)
      acks.sort_by { |record, _payload| [ record.source_id.to_i, record.source_id ] }
        .each { |record, payload| carry_acknowledgement!(record, payload, pay_period, period_source_id) }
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

    # --- cutoff changes ----------------------------------------------------------

    # Walks the period's publications in schedule version order, tracking the
    # override in effect. Every publication, carried or not, is remembered with
    # the native notice it maps to so an acknowledgment of it can be placed.
    def walk_revisions!(revisions, pay_period)
      @publications = {}
      # Read before anything this run writes, so only earlier runs count.
      highest_settled_version(pay_period)
      state = WalkState.new(nil, nil, 0)
      entries = revisions.filter_map do |record, payload|
        [ record, Source.revision(record.source_id, payload) ]
      rescue Source::Invalid => error
        existing = ledger_for(record)
        skipped!(record, error.code, error.message, existing: existing) unless settled?(record, existing)
        nil
      end
      entries.sort_by { |record, revision| [ revision.schedule_version, record.source_id.to_i, record.source_id ] }
        .each { |record, revision| walk_revision!(record, revision, pay_period, state) }
      @walk_end = state
    end

    def walk_revision!(record, revision, pay_period, state)
      existing = ledger_for(record)
      settled = settled?(record, existing)
      # A superseded revision stays out of the walk for good: it maps to no
      # notice and moves no state, on this run and on every rerun, so neither
      # it nor an acknowledgment of it can ever land on a native notice.
      if superseded_before?(existing) || (!settled && superseded?(revision, pay_period))
        unless settled
          skipped!(record, "superseded_revision",
            "Payroll already settled a newer AIRE revision of this pay period (schedule version #{highest_settled_version(pay_period)}), " \
            "so schedule version #{revision.schedule_version} cannot change the effective cutoff.",
            pay_period: pay_period, existing: existing)
        end
        @publications[revision.publication_id] = Publication.new(
          source_id: record.source_id, schedule_version: revision.schedule_version, notice_version: nil, cutoff_at: revision.cutoff_at
        )
        return
      end

      kind = revision_kind(revision, state)
      if %i[change reset].include?(kind)
        state.notice_version = if settled
          existing.carried? ? existing.notice_version : nil
        else
          carry_revision!(record, revision, kind, pay_period, state, existing)
        end
        state.override_id = kind == :change ? revision.override.override_id : nil
        state.cutoff_at = kind == :change ? revision.cutoff_at : nil
      elsif !settled
        skipped!(record, "not_a_cutoff_change", "This calendar revision did not change the cutoff.",
          pay_period: pay_period, existing: existing, version: state.notice_version)
      end
      @publications[revision.publication_id] = Publication.new(
        source_id: record.source_id, schedule_version: revision.schedule_version, notice_version: state.notice_version,
        cutoff_at: revision.cutoff_at
      )
    end

    # True when an earlier run already skipped this record as superseded.
    def superseded_before?(existing)
      existing.present? && existing.disposition == "skipped" && existing.reason_code == "superseded_revision"
    end

    # True when the ledger already settled (carried, or skipped as a repeat) a
    # revision of this pay period at or above this schedule version, whichever
    # snapshot it came from.
    def superseded?(revision, pay_period)
      highest = highest_settled_version(pay_period)
      highest.present? && revision.schedule_version <= highest
    end

    # The highest AIRE schedule version of this pay period's revisions that an
    # earlier run settled, read once per pay period before this run writes.
    def highest_settled_version(pay_period)
      @highest_settled ||= {}
      return @highest_settled[pay_period.id] if @highest_settled.key?(pay_period.id)

      ids = @ledger.values.select do |row|
        row.record_type == REVISION && row.pay_period_id == pay_period.id && !row.unresolved? && !@created.include?(row.id)
      end.map(&:snapshot_record_id)
      versions = ExternalWorkforceSnapshotRecord.where(company_id: @company.id, id: ids).map { |row| row.payload["schedule_version"] }
      @highest_settled[pay_period.id] = versions.grep(Integer).max
    end

    # A publication brings a new override (change), drops the active one back
    # to the pay schedule's cutoff (reset), or changes nothing about the cutoff:
    # a calendar republish repeating the same override_id, or a policy
    # publication with no override to reset.
    def revision_kind(revision, state)
      if revision.override
        revision.override.override_id == state.override_id ? :republish : :change
      else
        state.override_id ? :reset : :policy
      end
    end

    # Returns the native notice version the publication became, or nil when it
    # was not carried.
    def carry_revision!(record, revision, kind, pay_period, state, existing)
      row = lock_cutoff_row!(pay_period)
      if native_change_exists?
        skipped!(record, "native_change_exists",
          "Payroll already has its own cutoff change for this pay period, so this AIRE change was not carried.",
          pay_period: pay_period, existing: existing)
        return nil
      end

      ledger = ensure_ledger!(record, existing)
      version = row.notice_version + 1
      reset = kind == :reset
      row.update!(cutoff_source: reset ? "policy" : "override", override_cutoff_at: reset ? nil : revision.cutoff_at, notice_version: version)

      values = reset ? reset_values(revision, state) : change_values(revision, state)
      reason = values[:reason].truncate(REASON_LIMIT, omission: "…")
      event = TimekeepingCutoffEvent.create!(
        company_id: @company.id, timekeeping_cutoff: row, pay_period: pay_period, actor_user_id: nil,
        external_actor_label: values[:label], external_carry_record_id: ledger.id, action: values[:action],
        previous_cutoff_at: values[:previous_cutoff_at], cutoff_at: revision.cutoff_at, policy_cutoff_at: values[:policy_cutoff_at],
        reason: reason, request_id: request_id_for(record), notice_version: version, created_at: values[:created_at]
      )
      @events << event
      notice_id = [ pay_period.id, version, (native_notice_cutoff(pay_period, version) || revision.cutoff_at).to_i ].join(".")
      detail = +"notice_id=#{notice_id}"
      detail << " reason_truncated" if reason != values[:reason]
      carried!(ledger, event, "carried", detail: detail, pay_period: pay_period, version: version, digest: digest(notice_id))
      @counts["carried_events"] += 1
      @period_touched = true
      version
    end

    def change_values(revision, state)
      override = revision.override
      # Native cutoffs have no reopen: it moved the cutoff later, which is a
      # change. The reason keeps that it was a reopen.
      reopen = override.action == "reopen"
      { action: reopen ? "change" : override.action, reason: reopen ? "Lock reopened: #{override.reason}" : override.reason,
        label: override_label(override), created_at: override.set_at,
        previous_cutoff_at: override.previous_cutoff_at || state.cutoff_at || revision.policy_cutoff_at,
        policy_cutoff_at: revision.policy_cutoff_at }
    end

    # AIRE shows a reset as a policy publication: no override, no actor. The
    # event says so, and records the cutoff the override had been holding.
    def reset_values(revision, state)
      { action: "reset", label: RESET_ACTOR_LABEL, created_at: revision.published_at,
        reason: "Cutoff reset to the pay schedule's policy cutoff (AIRE schedule version #{revision.schedule_version}).",
        previous_cutoff_at: state.cutoff_at || revision.cutoff_at, policy_cutoff_at: revision.cutoff_at }
    end

    # The cutoff row Payroll holds for the pay period, created and locked
    # before anything is decided about it, so a native change made at the same
    # time is seen (or waited for) rather than missed.
    def lock_cutoff_row!(pay_period)
      return @row if @row

      row = TimekeepingCutoff.create_or_find_by!(company_id: @company.id, pay_period_id: pay_period.id)
      row.lock!
      @events = row.events.order(:notice_version).to_a
      @row = row
    end

    # AIRE changes are carried only while Payroll has none of its own for the
    # pay period: the cutoff row's notice version equals the carried changes.
    def native_change_exists?
      @events.any? { |event| !event.carried? } || (@row && @row.notice_version != @events.size)
    end

    # AIRE's own label for who set an override: AIRE records a name, a role and
    # the system that set it, never a Payroll user.
    def override_label(override)
      origin = override.actor_system == "cornerstone_payroll" ? "Payroll" : "AIRE"
      "#{override.actor_name || 'Actor not recorded'} (#{[ override.actor_role, origin ].compact.join(', ')})".truncate(LABEL_LIMIT)
    end

    # A deterministic request id, so a carried change is its own replay key and
    # can never collide with a request id an operator generates.
    def request_id_for(record)
      hex = Digest::SHA256.hexdigest("external_workforce_cutoff_carry:#{@company.id}:#{SOURCE_SYSTEM}:#{record.source_id}")
      "#{hex[0, 8]}-#{hex[8, 4]}-5#{hex[13, 3]}-a#{hex[17, 3]}-#{hex[20, 12]}"
    end

    # The cutoff a native notice resolves to. Notice 0 and a reset are the pay
    # schedule's own cutoff; any other notice is its event's cutoff.
    def native_notice_cutoff(pay_period, version)
      event = version.zero? ? nil : @events.find { |candidate| candidate.notice_version == version }
      return if !version.zero? && event.nil?
      return Timekeeping::Cutoff.policy_cutoff_at(pay_period) if event.nil? || event.action == "reset"

      event.cutoff_at
    end

    # --- acknowledgments ---------------------------------------------------------

    def carry_acknowledgement!(record, payload, pay_period, period_source_id)
      existing = ledger_for(record)
      return if settled?(record, existing)

      ack = begin
        Source.acknowledgement(record.source_id, payload)
      rescue Source::Invalid => error
        return skipped!(record, error.code, error.message, existing: existing)
      end

      audiences = audiences_for(ack.user_source_id)
      if audiences.is_a?(Resolution)
        @unmapped_actors << ack.user_source_id
        return unresolved!(record, audiences.code, audiences.detail, pay_period: pay_period, existing: existing)
      end

      resolutions = audiences.index_with { |audience| audience == :manager ? staff_user_for(ack.user_source_id) : worker_for(ack.user_source_id) }
      usable = resolutions.select { |_audience, resolution| resolution.code.nil? }
      refused = resolutions.reject { |_audience, resolution| resolution.code.nil? }.values
      @unmapped_actors << ack.user_source_id if refused.any?
      if usable.empty?
        return unresolved!(record, refused.first.code, refused.first.detail, pay_period: pay_period, existing: existing)
      end

      notice, code, detail = notice_for(pay_period, ack, period_source_id)
      return unresolved!(record, code, detail, pay_period: pay_period, existing: existing) unless notice

      written = usable.map { |audience, resolution| write_acknowledgement!(audience, resolution, notice, ack, pay_period) }
      written.each { |_native, created| @counts[created ? "carried_acknowledgements" : "acknowledgements_already_native"] += 1 }
      @period_touched = true
      natives = written.map(&:first)
      notice_id = [ pay_period.id, notice.version, notice.cutoff_at.to_i ].join(".")
      surfaces = natives.map(&:surface).join(",")

      if refused.any?
        # One AIRE row can stand for two people's worth of acknowledgments (a
        # manager who also clocks in). What carried stays carried; the record
        # stays open until the rest can, and a retry never repeats what exists.
        return unresolved!(record, refused.first.code, "#{refused.first.detail} Carried so far: #{surfaces}.",
          pay_period: pay_period, existing: existing)
      end

      ledger = ensure_ledger!(record, existing)
      carried!(ledger, natives.first, written.any? { |_native, created| created } ? "carried" : "native_exists",
        detail: "notice_id=#{notice_id} stage=#{ack.stage} surfaces=#{surfaces}", pay_period: pay_period,
        version: notice.version, digest: digest("#{notice_id}:#{ack.stage}"))
    end

    # Who an AIRE acknowledgment belongs to: AIRE has one acknowledgment row
    # whichever screen it came from, so the audience follows the AIRE user. An
    # employee acknowledges at the kiosk. An owner, admin or manager
    # acknowledges as a manager and, when time tracking is on for them, also at
    # the kiosk. Returns the audiences, or a Resolution naming why not.
    def audiences_for(source_id)
      worker = @workers_by_source[source_id]
      worker ||= ExternalWorkforceSnapshotRecord.where(company_id: @company.id, id: @mappings[source_id]&.worker_record_id).first&.payload
      unless worker.is_a?(Hash)
        return Resolution.new(user: nil, employee: nil, code: "unmapped_actor",
          detail: "AIRE user #{source_id} has no worker record, so who acknowledged cannot be told.")
      end

      role = worker["role"].to_s
      return [ :worker ] if role == "employee"
      return clocks_in?(worker) ? %i[manager worker] : [ :manager ] if STAFF_ROLES.include?(role)

      Resolution.new(user: nil, employee: nil, code: "unmapped_actor",
        detail: "AIRE user #{source_id} has role #{role.presence || 'none'}, which is not a manager or an employee.")
    end

    def clocks_in?(worker)
      worker["kiosk_enabled"] == true || worker["time_tracking_enabled"] == true
    end

    # The native acknowledgment for one audience: [row, created]. An identical
    # one that already exists is left exactly as it is.
    def write_acknowledgement!(audience, resolution, notice, ack, pay_period)
      identity = { company_id: @company.id, pay_period_id: pay_period.id, notice_version: notice.version,
                   cutoff_at: notice.cutoff_at, stage: ack.stage }
      identity = identity.merge(audience == :manager ? { user_id: resolution.user.id } : { employee_id: resolution.employee.id })
      surface = audience == :manager ? (resolution.user.time_supervisor? ? "supervisor" : "staff") : "kiosk"
      created = false
      native = TimekeepingCutoffAcknowledgement.create_or_find_by!(identity) do |row|
        created = true
        row.surface = surface
        row.acknowledged_at = ack.acknowledged_at
      end
      # create_or_find_by! hands back the existing row when it lost the race.
      [ native, created && native.previously_new_record? ]
    end

    # The native notice an acknowledgment belongs to: the one the AIRE
    # publication it names became. [notice, nil, nil] or [nil, code, detail].
    def notice_for(pay_period, ack, period_source_id)
      publication = @publications[ack.publication_id] || current_publication(period_source_id, ack)
      unless publication
        return [ nil, "publication_not_found",
                 "AIRE acknowledged publication #{ack.publication_id}, which is not among this snapshot's publications of the period." ]
      end
      if (stale = stale_publication_version(period_source_id, ack))
        return [ nil, *stale ]
      end
      unless publication.notice_version
        return [ nil, "notice_not_carried",
                 "AIRE publication #{ack.publication_id} (schedule version #{publication.schedule_version}) did not become a native notice." ]
      end

      cutoff = native_notice_cutoff(pay_period, publication.notice_version)
      unless cutoff && cutoff.to_i == publication.cutoff_at.to_i
        return [ nil, "notice_mismatch",
                 "AIRE acknowledged a cutoff of #{publication.cutoff_at.iso8601} that does not match native notice " \
                 "#{publication.notice_version} (#{cutoff&.iso8601 || 'no cutoff'})." ]
      end

      [ Notice.new(version: publication.notice_version, cutoff_at: cutoff), nil, nil ]
    end

    # AIRE counts an acknowledgment only while its publication_id and its
    # publication_version (the period's lock_version) are both the period's
    # current ones. The period row names the current publication, so an
    # acknowledgment of it must carry the row's lock_version; any other version
    # is stale there and must not become current here. Acknowledgments of
    # earlier publications are placed on their own notice. [code, detail] or nil.
    def stale_publication_version(period_source_id, ack)
      payload = @periods_by_source[period_source_id]
      return unless payload && payload["publication_id"].to_s.strip.downcase == ack.publication_id

      current = payload["lock_version"]
      return if current.is_a?(Integer) && current == ack.publication_version

      [ "publication_version_mismatch",
        "AIRE acknowledged publication #{ack.publication_id} at version #{ack.publication_version}, but the period's current version is " \
        "#{current.is_a?(Integer) ? current : 'not in the snapshot'}, so AIRE does not count it as current." ]
    end

    # The period row is AIRE's current publication. It has a revision row too,
    # so this is only the fallback for one that does not: usable when its
    # override is the one the walk ended on.
    def current_publication(period_source_id, ack)
      payload = @periods_by_source[period_source_id]
      return unless payload && payload["publication_id"].to_s.downcase == ack.publication_id

      override = payload["cutoff_override"]
      return unless (override.is_a?(Hash) ? override["override_id"].to_s.downcase : nil) == @walk_end.override_id

      cutoff = Source.time!(payload["cutoff_at"], "cutoff_at")
      Publication.new(source_id: period_source_id, schedule_version: payload["schedule_version"], notice_version: @walk_end.notice_version,
        cutoff_at: cutoff)
    rescue Source::Invalid
      nil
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

    def skipped!(record, code, detail, pay_period: nil, existing: nil, version: nil)
      settle!(ensure_ledger!(record, existing || ledger_for(record)), "skipped", code, detail: detail, pay_period: pay_period,
        version: version)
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
