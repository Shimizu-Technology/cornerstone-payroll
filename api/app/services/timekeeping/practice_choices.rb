# frozen_string_literal: true

module Timekeeping
  # Client, category and task choices for Cornerstone practice time.
  #
  # Cornerstone Tax is the one place those lists are edited (see Tax's
  # docs/PAYROLL_WORK_CHOICES_FEED.md). Payroll mirrors them read-only
  # (Sync), offers the active ones for new time (staff_payload), checks each
  # pick against the stored status before time starts under it
  # (validate_selection!), and records the choice with its names so work
  # already recorded never changes when Tax later renames, archives or merges
  # (TimekeepingWorkAttribution, serialize_attribution).
  module PracticeChoices
    SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY
    SOURCE = TimekeepingPracticeChoice::DEFAULT_SOURCE
    BUSINESS_TIMEZONE = "Pacific/Guam"

    class Error < StandardError
      attr_reader :code, :status, :details

      def initialize(code, message, status:, details: {})
        @code = code
        @status = status
        @details = details
        super(message)
      end
    end

    # The pick can't be used as sent; fix the request.
    class ValidationError < Error
      def initialize(code, message, details: {})
        super(code, message, status: :unprocessable_entity, details: details)
      end
    end

    # The pick was valid when the worker saw it but Tax has since retired it.
    # Nothing was recorded; the worker chooses again from the refreshed list.
    class ConflictError < Error
      def initialize(code, message, details: {})
        super(code, message, status: :conflict, details: details)
      end
    end

    Selection = Data.define(:client, :category, :task, :catalog_revision)

    class << self
      # What the clock offers a worker for new time, or nil when this company
      # has no catalog yet. Only choices that are active right now.
      def staff_payload(company:, now: Time.current)
        sync = TimekeepingPracticeChoiceSync.for(company)
        return nil unless sync&.last_succeeded_at

        rows = TimekeepingPracticeChoice.active.where(company_id: company.id, source_instance: SOURCE).ordered.to_a
        categories = rows.select(&:category?)
        category_ids = categories.map(&:source_id)
        {
          "catalog" => catalog_summary(sync, now),
          "clients" => rows.select(&:client?).map { |row| { "id" => row.id.to_s, "name" => row.name, "internal" => row.internal_client? } },
          "categories" => categories.map { |row| { "id" => row.id.to_s, "name" => row.name, "internal" => row.internal } },
          "tasks" => rows.select { |row| row.task? && category_ids.include?(row.parent_source_id) }.map do |row|
            category = categories.find { |candidate| candidate.source_id == row.parent_source_id }
            { "id" => row.id.to_s, "category_id" => category.id.to_s, "name" => row.name }
          end
        }
      end

      # Everything mirrored, every status, for the staff console. Read-only.
      def admin_payload(company:, now: Time.current)
        sync = TimekeepingPracticeChoiceSync.for(company)
        rows = TimekeepingPracticeChoice.where(company_id: company.id, source_instance: SOURCE).ordered.to_a
        uses = TimekeepingWorkAttribution.where(company_id: company.id).group(:client_choice_id).count
        {
          "catalog" => sync ? catalog_summary(sync, now).merge(
            "status" => sync.status,
            "last_attempted_at" => sync.last_attempted_at.iso8601,
            "last_error_code" => sync.last_error_code,
            "last_error_message" => sync.last_error_message,
            "counts" => sync.counts
          ) : nil,
          "master" => { "name" => "Cornerstone Tax", "note" => "Add, rename, archive and merge clients, categories and tasks in Cornerstone Tax. Payroll only reads them." },
          "choices" => rows.map { |row| serialize_choice(row, uses) }
        }
      end

      # Checks a worker's pick against the stored choices and returns the rows
      # to record. Raises rather than ever swapping or dropping a choice.
      def validate_selection!(company:, client_id:, category_id: nil, task_id: nil)
        return nil if client_id.nil? && category_id.nil? && task_id.nil?

        raise ValidationError.new("client_required", "Choose a client for this work.") if client_id.nil?
        raise ValidationError.new("category_required_for_task", "Choose a category before choosing a task.") if task_id && category_id.nil?

        sync = TimekeepingPracticeChoiceSync.for(company)
        unless sync&.last_succeeded_at
          raise ConflictError.new("work_choices_unavailable", "Client choices aren't available for this company yet. Ask an administrator to refresh them from Cornerstone Tax.")
        end

        client = fetch_choice!(company, client_id, "client")
        category = category_id && fetch_choice!(company, category_id, "category")
        task = task_id && fetch_choice!(company, task_id, "task")
        [ client, category, task ].compact.each { |row| require_current!(row) }
        require_task_in_category!(task, category)
        require_category_fits_client!(client, category)

        Selection.new(client: client, category: category, task: task, catalog_revision: sync.catalog_revision)
      end

      def create_attribution!(company:, subject:, employee:, shift:, punch:, selection:, recorded_at:, work_date:)
        TimekeepingWorkAttribution.create!(
          company: company, clock_subject: subject, employee: employee, shift: shift, punch: punch,
          client_choice: selection.client, category_choice: selection.category, task_choice: selection.task,
          client_name_snapshot: selection.client.name, category_name_snapshot: selection.category&.name, task_name_snapshot: selection.task&.name,
          internal_client: selection.client.internal_client?,
          client_source_id: selection.client.source_id, category_source_id: selection.category&.source_id, task_source_id: selection.task&.source_id,
          catalog_revision: selection.catalog_revision, recorded_at: recorded_at, work_date: work_date, created_at: recorded_at
        )
      end

      # What the work was recorded under, with each choice's status today so
      # a screen can mark one Tax has since archived or merged. The names are
      # the recorded ones, never the current ones.
      def serialize_attribution(attribution)
        return nil unless attribution

        {
          "id" => attribution.id.to_s,
          "client_id" => attribution.client_choice_id.to_s,
          "client_name" => attribution.client_name_snapshot,
          "client_status" => attribution.client_choice&.status,
          "internal" => attribution.internal_client,
          "category_id" => attribution.category_choice_id&.to_s,
          "category_name" => attribution.category_name_snapshot,
          "category_status" => attribution.category_choice&.status,
          "task_id" => attribution.task_choice_id&.to_s,
          "task_name" => attribution.task_name_snapshot,
          "task_status" => attribution.task_choice&.status,
          "catalog_revision" => attribution.catalog_revision,
          "recorded_at" => attribution.recorded_at.in_time_zone(BUSINESS_TIMEZONE).iso8601,
          "work_date" => attribution.work_date.iso8601
        }
      end

      private

      def catalog_summary(sync, now)
        {
          "revision" => sync.catalog_revision,
          "synced_at" => sync.last_succeeded_at&.iso8601,
          "stale" => sync.stale?(now: now)
        }
      end

      def serialize_choice(row, uses)
        {
          "id" => row.id.to_s,
          "kind" => row.kind,
          "name" => row.name,
          "status" => row.status,
          "internal" => row.kind == "client" ? row.internal_client? : row.internal,
          "category_id" => row.task? ? row.parent_category&.id&.to_s : nil,
          "merged_into" => row.status == "merged" ? row.current_replacement&.then { |target| { "id" => target.id.to_s, "name" => target.name } } : nil,
          "status_effective_at" => row.status_effective_at&.iso8601,
          "clock_ins" => row.client? ? uses.fetch(row.id, 0) : nil
        }
      end

      def fetch_choice!(company, id, kind)
        row = TimekeepingPracticeChoice.where(company_id: company.id, source_instance: SOURCE, kind: kind, id: id).lock("FOR SHARE").first
        raise ValidationError.new("invalid_work_choice", "That #{kind} isn't one of this company's choices.") unless row

        row
      end

      def require_current!(row)
        return if row.active?

        details = { "kind" => row.kind, "id" => row.id.to_s, "name" => row.name, "status" => row.status }
        if row.status == "merged"
          replacement = row.current_replacement
          details["replacement"] = { "id" => replacement.id.to_s, "name" => replacement.name } if replacement
          raise ConflictError.new("work_choice_merged", "#{row.name} was merged into another client. Choose the current client; your time was not started.", details: details)
        end

        raise ConflictError.new("work_choice_retired", "#{row.name} is no longer available (archived in Cornerstone Tax). Choose again; your time was not started.", details: details)
      end

      def require_task_in_category!(task, category)
        return unless task && task.parent_source_id != category.source_id

        raise ValidationError.new("invalid_work_choice", "That task doesn't belong to the chosen category.")
      end

      # Tax's rule: Internal – Cornerstone takes the internal categories and
      # every other client takes the client-work ones.
      def require_category_fits_client!(client, category)
        return unless category && client.internal_client? != category.internal

        raise ValidationError.new("category_not_for_client", client.internal_client? ? "Internal work takes an internal category." : "Choose a client-work category for a client.")
      end
    end
  end
end
