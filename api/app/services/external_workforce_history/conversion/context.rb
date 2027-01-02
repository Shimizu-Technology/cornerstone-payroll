# frozen_string_literal: true

module ExternalWorkforceHistory
  module Conversion
    # Everything one conversion batch reads, loaded once: the snapshot's
    # records by type, the operator's worker mappings, and the outcomes of this
    # and earlier runs. Nothing here is written.
    class Context
      WorkerRef = Data.define(:mapping, :employee, :subject)

      # How child record types hang off the top-level record that converts them.
      CHILD_RELATIONS = {
        "worker_time_category" => { parent: "worker", key: "user_id" },
        "worker_approval_group" => { parent: "worker", key: "user_id" },
        "time_entry_break" => { parent: "time_entry", key: "time_entry_id" },
        "time_entry_revision" => { parent: "time_entry", key: "source_time_entry_id" },
        "review_batch_item" => { parent: "time_entry", key: "time_entry_id" },
        "audit_log" => { parent: "leave_request", key: "auditable_id", where: { "auditable_type" => "LeaveRequest" } }
      }.freeze
      LOCATION_SETTING_KEY = /\A(?:site|location|clock_in_location)_/

      attr_reader :company, :actor, :activation, :run, :snapshot, :now

      # `shared` holds what is the same for every batch of one snapshot (parsed payloads and child indexes).
      def initialize(company:, actor:, activation:, run:, snapshot:, shared: {})
        @company = company
        @actor = actor
        @activation = activation
        @run = run
        @snapshot = snapshot
        @now = Time.current.floor(6)
        @items = nil
        @done = {}
        @workers = {}
        @shared = shared
        @payloads = shared[:payloads] ||= {}
        @records = {}
      end

      def zone = Parsing.zone

      # This run's items by source record id.
      def items
        @items ||= ExternalWorkforceConversionItem.where(company_id: company.id, run_id: run.id).index_by(&:source_record_id)
      end

      def remember_item(item)
        items[item.source_record_id] = item
        @done[[ item.record_type, item.source_id ]] = item if item.done?
      end

      # Reloads cached outcomes for records whose unit rolled back, so the cache
      # matches what the database kept (an earlier attempt's row, or nothing).
      def forget_items(record_ids)
        record_ids.each do |id|
          item = items.delete(id)
          @done.delete([ item.record_type, item.source_id ]) if item
        end
        ExternalWorkforceConversionItem.where(company_id: company.id, run_id: run.id, source_record_id: record_ids).each { |item| remember_item(item) }
      end

      # The converted (or skipped-existing) outcome for a source record from
      # this or any earlier run, or nil.
      def converted(record_type, source_id)
        key = [ record_type, source_id.to_s ]
        return @done[key] if @done.key?(key)

        @done[key] = ExternalWorkforceConversionItem.where(
          company_id: company.id, source_system: snapshot.source_system, record_type: record_type, source_id: source_id.to_s,
          disposition: ExternalWorkforceConversionItem::DONE_DISPOSITIONS
        ).order(:id).first
      end

      def payload(record)
        @payloads[record.id] ||= record.payload
      end

      def record(record_type, source_id)
        @records[[ record_type, source_id.to_s ]] ||= ExternalWorkforceSnapshotRecord.find_by(
          snapshot_id: snapshot.id, company_id: company.id, record_type: record_type, source_id: source_id.to_s
        )
      end

      # Child records of one parent: { "time_entry_break" => [record, ...] }.
      def children_of(parent_type, parent_source_id)
        child_index(parent_type).fetch(parent_source_id.to_s, {})
      end

      def child_index(parent_type)
        @shared[:children] ||= {}
        @shared[:children][parent_type] ||= begin
          index = Hash.new { |hash, key| hash[key] = Hash.new { |inner, type| inner[type] = [] } }
          CHILD_RELATIONS.select { |_type, relation| relation[:parent] == parent_type }.each do |type, relation|
            ExternalWorkforceSnapshotRecord.where(snapshot_id: snapshot.id, company_id: company.id, record_type: type)
              .order(:id).each do |child|
                data = payload(child)
                next if relation[:where] && relation[:where].any? { |field, value| data[field] != value }

                index[data[relation[:key]].to_s][type] << child
              end
          end
          index
        end
      end

      # The review batch items of one AIRE review batch (indexed once per snapshot).
      def review_batch_items(review_batch_id)
        @shared[:review_batch_items] ||= ExternalWorkforceSnapshotRecord.where(snapshot_id: snapshot.id, company_id: company.id, record_type: "review_batch_item")
          .order(:id).group_by { |item| payload(item)["review_batch_id"].to_s }
        @shared[:review_batch_items].fetch(review_batch_id.to_s, [])
      end

      # Whether the snapshot schedules this AIRE worker on or after a date.
      def scheduled_since?(source_user_id, date)
        @shared[:last_scheduled_on] ||= ExternalWorkforceSnapshotRecord.where(snapshot_id: snapshot.id, company_id: company.id, record_type: "schedule")
          .order(:id).each_with_object({}) do |schedule, last|
            row = payload(schedule)
            work_date = Parsing.date(row["work_date"])
            last[row["user_id"].to_s] = [ last[row["user_id"].to_s], work_date ].compact.max if work_date
          end
        last = @shared[:last_scheduled_on][source_user_id.to_s]
        last.present? && last >= date
      end

      def location_settings
        @shared[:location_settings] ||= ExternalWorkforceSnapshotRecord.where(snapshot_id: snapshot.id, company_id: company.id, record_type: "setting")
          .order(:id).select { |record| payload(record)["key"].to_s.match?(LOCATION_SETTING_KEY) }
      end

      # The matched employee for an external worker, or the reason there is none.
      def worker!(source_user_id)
        @workers[source_user_id.to_s] ||= resolve_worker(source_user_id.to_s)
      end

      def mapping(source_user_id)
        @mappings ||= ExternalWorkforceIdentityMapping.where(company_id: company.id, source_system: snapshot.source_system)
          .index_by(&:source_worker_id)
        @mappings[source_user_id.to_s]
      end

      # The Payroll login (if any) that belongs to an employee. A converted
      # record never creates, binds or changes one.
      def login_user_id(employee_id)
        @logins ||= {}
        return @logins[employee_id] if @logins.key?(employee_id)

        @logins[employee_id] = EmployeeAccountLink.portal_eligible.where(company_id: company.id, employee_id: employee_id, status: "active")
          .joins(:user).where(users: { active: true }).order(:id).pick(:user_id)
      end

      # The review group a worker's time is reviewed in: their active native
      # assignment's group, else the native group named like their AIRE
      # approval_group. Nil when neither exists.
      def review_group_for(worker, source_user_id)
        @groups ||= {}
        return @groups[source_user_id.to_s] if @groups.key?(source_user_id.to_s)

        assignment = TimekeepingWorkerAssignment.active.where(company_id: company.id, clock_subject_id: worker.subject.id).first
        group = assignment&.review_group
        unless group
          name = Parsing.text(payload(record("worker", source_user_id))&.fetch("approval_group", nil), 120) if record("worker", source_user_id)
          group = TimekeepingReviewGroup.where(company_id: company.id, status: "active").where("lower(btrim(name)) = ?", name.downcase).first if name
        end
        @groups[source_user_id.to_s] = group
      end

      # Find, insert (naming the partial unique index, so a conflict on any
      # other index still raises), then find again uncached: another writer
      # holding Company FOR SHARE may be creating the same subject.
      def clock_subject!(employee)
        find = -> { TimekeepingClockSubject.find_by(company_id: company.id, subject_kind: "employee", employee_id: employee.id) }
        find.call || begin
          insert_clock_subjects!([ employee.id ])
          ActiveRecord::Base.uncached { find.call } ||
            raise(ActiveRecord::RecordNotFound, "Clock subject for employee #{employee.id} was not created")
        end
      end

      # Before a batch's first write (W-F design 2.5, lock order): create any
      # missing clock subject for the employees matched to this batch's
      # workers, in ascending employee ID, then lock all of them FOR UPDATE in
      # ascending ID. Organization, Company, the switch, the snapshots and the
      # run are already held, so subjects come last, as for native writers.
      def lock_batch_subjects!(records)
        source_ids = records.filter_map do |record|
          record.record_type == "worker" ? record.source_id : payload(record).to_h["user_id"]
        end.map(&:to_s).uniq
        employee_ids = source_ids.filter_map do |source_id|
          row = mapping(source_id)
          row.employee_id if row&.disposition == "matched" && row.employee_id
        end
        # Read through this company: a bulk insert skips model validations.
        employee_ids = Employee.where(company_id: company.id, id: employee_ids).order(:id).pluck(:id)
        return [] if employee_ids.empty?

        existing = TimekeepingClockSubject.where(company_id: company.id, employee_id: employee_ids).pluck(:employee_id)
        missing = employee_ids - existing
        insert_clock_subjects!(missing) if missing.any?
        TimekeepingClockSubject.where(company_id: company.id, employee_id: employee_ids).order(:id).lock("FOR UPDATE").to_a
      end

      private

      def insert_clock_subjects!(employee_ids)
        now = Time.current
        rows = employee_ids.sort.map do |employee_id|
          { company_id: company.id, subject_kind: "employee", employee_id: employee_id, created_at: now, updated_at: now }
        end
        TimekeepingClockSubject.insert_all(rows, unique_by: :idx_timekeeping_clock_subjects_company_employee)
      end

      def resolve_worker(source_user_id)
        mapping = mapping(source_user_id)
        unless mapping
          raise Unmatched.new("worker_unmapped", "AIRE worker #{source_user_id} has no identity mapping. Import a snapshot that includes the worker, then map them.",
            owner: "worker_mapping")
        end
        case mapping.disposition
        when "matched"
          employee = Employee.where(company_id: company.id).find_by(id: mapping.employee_id)
          raise Unmatched.new("worker_employee_missing", "The matched Payroll employee for AIRE worker #{source_user_id} no longer exists.", owner: "worker_mapping") unless employee

          WorkerRef.new(mapping: mapping, employee: employee, subject: clock_subject!(employee))
        when "former_worker_archive_only"
          raise Unmatched.new("worker_archive_only", "AIRE worker #{source_user_id} was decided \"archive only\", so their history stays as evidence and is not converted.",
            owner: "operator")
        else
          raise Unmatched.new("worker_not_matched", "AIRE worker #{source_user_id} is #{mapping.disposition.tr('_', ' ')}. Match them to a Payroll employee in Workforce history, then run the conversion again.",
            owner: "worker_mapping", details: { mapping_disposition: mapping.disposition })
        end
      end
    end
  end
end
