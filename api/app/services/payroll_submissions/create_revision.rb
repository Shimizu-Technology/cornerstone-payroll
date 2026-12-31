# frozen_string_literal: true

require "digest"

module PayrollSubmissions
  # A client sends (or corrects) a period's package. Every send is a new
  # numbered revision; earlier revisions and their files are kept. A retry
  # with the same key replays the saved revision, and an identical package
  # (same file checksums and answers) returns the current revision instead
  # of adding a duplicate.
  class CreateRevision
    # outcome: :created, :replayed, :duplicate. notices: what Cornerstone will
    # still check by hand on an accepted (or kept) hours workbook.
    NOTICES_UNAVAILABLE = "Your files were saved. Cornerstone couldn't finish checking the hours workbook just now and will check it by hand. You don't need to do anything."
    Result = Struct.new(:submission, :outcome, :notices, keyword_init: true) do
      def notices = self[:notices] || []
    end

    class Conflict < StandardError; end
    class Closed < StandardError; end

    def initialize(company:, actor:, entry:, catalog:, params:, request_context: {}, expected_organization_id: nil)
      @company = company
      @actor = actor
      @entry = entry
      @catalog = catalog
      @params = params
      @request_context = request_context
      @expected_organization_id = expected_organization_id
    end

    def call
      descriptor = portal_descriptor
      unless descriptor
        raise FileSet::Invalid, { "company" => [ "Payroll files are not enabled for this client" ] }
      end
      expected_format = @params[:intake_source_type].presence
      if expected_format && descriptor.key != expected_format
        raise Conflict, "The payroll file format changed. Reload to see the files you need to send."
      end
      raise Closed, "This period opens for files on #{@entry.end_date.strftime('%b %-d, %Y')}." unless @catalog.open_for_files?(@entry)

      key = @params[:idempotency_key].presence&.to_s
      raise FileSet::Invalid, { "idempotency_key" => [ "is too long" ] } if key && key.length > 128

      answers = normalized_answers
      files = FileSet.new(company_id: @company.id, files: incoming_files(descriptor), descriptor: descriptor).prepare!
      keep_ids = keep_document_ids
      request_answers = answers
      request_answers = answers.merge(excel_attachments_supporting: true) if ActiveModel::Type::Boolean.new.cast(@params[:excel_attachments_supporting])
      request_fingerprint = fingerprint(dates: [ @entry.start_date, @entry.end_date ], answers: request_answers, keep: keep_ids,
        files: files.prepared.map { |item| [ item.role, item.sha256, item.file.original_filename ] }, based_on: @params[:based_on_revision].presence)

      if key && @entry.record && (existing = @entry.record.submissions.find_by(submitted_by_id: @actor.id, idempotency_key: key))
        return replay(existing, request_fingerprint)
      end

      current = @entry.record&.current_submission
      kept = kept_documents(current, keep_ids)
      content = content_fingerprint(answers, kept.map { |doc| [ doc.role, doc.sha256 ] } + files.prepared.map { |item| [ item.role, item.sha256 ] })
      return Result.new(submission: current, outcome: :duplicate, notices: saved_workbook_notices(current)) if current && current.content_fingerprint == content

      validate_roles!(kept, files.prepared, answers: answers)
      notices = check_workbook!(descriptor, files.prepared)
      files.upload!
      submission = nil
      outcome = :created
      PlatformEntitlements.with_portal_write_locks(
        @company,
        actor: @actor,
        expected_organization_id: @expected_organization_id || @company.organization_id
      ) do |locked|
        @company = locked.fetch(:company)
        if @company.payroll_intake_primary_portal_source != descriptor.key
          raise Conflict, "The payroll file format changed. Reload to see the files you need to send."
        end
        unless normalized_answers == answers
          raise Conflict, "Every period defaults changed while you were sending. Reload and check your changes."
        end
        run = @catalog.live_pay_period(@entry)
        run&.lock!
        period = @catalog.materialize!(@entry)
        period.lock!
        if key && (existing = period.submissions.find_by(submitted_by_id: @actor.id, idempotency_key: key))
          submission = existing
          outcome = :replayed
          raise ActiveRecord::Rollback
        end
        raise PayrollSubmissionPeriod::TransitionError, "This period is paid. Send any correction as a message." if run ? run.client_finished? : period.status == "paid"

        latest = period.submissions.reload.first
        if latest && latest.content_fingerprint == content
          submission = latest
          outcome = :duplicate
          raise ActiveRecord::Rollback
        end
        # A correction must name the revision it replaces, so a client working
        # from an older revision cannot silently become current.
        if latest && latest.revision.to_s != @params[:based_on_revision].to_s
          raise Conflict, "A newer revision was sent while you were working. Reload to see it, then send your update."
        end
        kept = kept_documents(latest, keep_ids)

        submission = period.submissions.create!(
          company_id: @company.id, revision: (latest&.revision || 0) + 1, submitted_by: @actor,
          submitted_by_name_snapshot: @actor.name, submitted_at: Time.current,
          workbook_choice: answers[:workbook_choice], no_changes: answers[:no_changes], change_rows: answers[:change_rows], changes_link_url: answers[:changes_link_url],
          notes: answers[:notes], content_fingerprint: content, request_fingerprint: request_fingerprint, idempotency_key: key
        )
        # Descriptor portal roles first in declaration order, then supporting attachments.
        ordered_roles = (descriptor.portal_roles + [ "attachment" ]).uniq
        rank = ordered_roles.each_with_index.to_h
        entries = kept.map { |previous| [ :kept, previous ] } + files.prepared.map { |item| [ :new, item ] }
        new_documents = []
        entries.sort_by.with_index { |(_, item), index| [ rank.fetch(item.role, ordered_roles.length), index ] }.each.with_index(1) do |(kind, item), position|
          if kind == :kept
            submission.submission_documents.create!(company_id: @company.id, client_document_id: item.client_document_id,
              role: item.role, position: position, sha256: item.sha256,
              file_name_snapshot: item.file_name_snapshot, file_size_snapshot: item.file_size_snapshot)
          else
            document = files.create_document!(item, actor: @actor, title: title_for(item, period, submission.revision, descriptor),
              category: "payroll_source", visible_to_client: true)
            submission.submission_documents.create!(company_id: @company.id, client_document: document, role: item.role,
              position: position, sha256: item.sha256, file_name_snapshot: item.file.original_filename,
              file_size_snapshot: item.file.size)
            new_documents << document
          end
        end
        period.pay_period = run if run
        period.transition!("submit", actor: @actor, submission: submission)
        new_documents.each do |document|
          PortalActivity.record!(user: @actor, record: document, action: "client_documents#create",
            metadata: PortalActivity.document_metadata(document).merge(payroll_submission_id: submission.id), **@request_context)
        end
        Audit.record!(actor: @actor, period: period, action: "payroll_submissions#create", request_context: @request_context,
          metadata: Audit.submission_metadata(submission))
        PortalNotifications.payroll_submission_sent!(submission)
      end
      # Once a revision commits, its documents own the stored files; a later
      # failure must not delete them.
      committed = outcome == :created
      files.discard! unless committed
      if outcome == :created
        submission.submission_documents.each do |link|
          GenerateClientDocumentPreviewJob.perform_later(link.client_document_id) if link.client_document.preview_generation_required?
        rescue StandardError => error
          Rails.logger.warn("Submission preview enqueue failed: #{error.class.name}")
        end
      end
      return replay(submission, request_fingerprint) if outcome == :replayed

      Result.new(submission: submission, outcome: outcome, notices: notices && outcome == :created ? notices : saved_workbook_notices(submission))
    rescue StandardError
      files&.discard! unless committed
      raise
    end

    private

    def replay(existing, request_fingerprint)
      raise Conflict, "This retry key was used for a different submission" unless existing.request_fingerprint == request_fingerprint

      Result.new(submission: existing, outcome: :replayed, notices: saved_workbook_notices(existing))
    end

    # The revision is already saved, so a failed recheck is reported as a
    # notice rather than an error the client would retry into again.
    def saved_workbook_notices(submission)
      sent_workbook_notices(submission)
    rescue StandardError => error
      Rails.logger.warn("Saved workbook notices unavailable: #{error.class.name}")
      [ NOTICES_UNAVAILABLE ]
    end

    # A replayed send, or a revision that keeps the hours workbook, rechecks
    # what Cornerstone will check by hand instead of reporting a clean pass.
    def sent_workbook_notices(submission)
      descriptor = portal_descriptor
      return [] unless descriptor&.key == "cornerstone_workbook"

      role = descriptor.portal_role_for("cornerstone_workbook")
      return [] unless submission.submission_documents.any? { |link| link.role == role }

      WorkbookCheck.new(company: @company, entry: @entry, catalog: @catalog).notices
    end

    def extra_hours_config
      PayrollIntake::ExtraHoursPolicy.period_config(
        company: @company,
        start_date: @entry.start_date,
        end_date: @entry.end_date,
        pay_period: @catalog.live_pay_period(@entry),
        source_type: portal_descriptor&.key
      )
    end

    def normalized_answers
      no_changes = ActiveModel::Type::Boolean.new.cast(@params[:no_changes]) || false
      rows = ChangeRows.normalize!(
        @params[:changes],
        company_id: @company.id,
        rates_on: @entry.end_date,
        extra_hours_config: extra_hours_config,
        source_type: portal_descriptor&.key,
        actor: @actor,
        period_start: @entry.start_date,
        previous_rows: @entry.record&.current_submission&.change_rows
      )
      raise FileSet::Invalid, { "changes" => [ "You answered No to \"Anything else changed?\". Answer Yes to send these changes, or remove them." ] } if no_changes && rows.any? { |row| !row["skipped"] && !row["standing_change_id"] }

      raise FileSet::Invalid, { "changes" => [ 'Answer "Anything else changed?": choose No, or choose Yes and add what changed.' ] } unless no_changes || rows.any? { |row| ChangeRows.answered?(row) }

      link = @params[:changes_link_url].to_s.strip.presence
      if link
        uri = URI.parse(link) rescue nil
        raise FileSet::Invalid, { "changes_link_url" => [ "Enter a full https:// link" ] } unless uri.is_a?(URI::HTTPS) && uri.host.present? && link.length <= 2000
      end
      notes = @params[:notes].to_s.strip.presence
      raise FileSet::Invalid, { "notes" => [ "Keep notes under 5,000 characters" ] } if notes && notes.length > 5000

      { workbook_choice: @params[:workbook_choice].to_s.strip.presence, no_changes: no_changes, change_rows: rows, changes_link_url: link, notes: notes }
    end

    def keep_document_ids
      Array(@params[:keep_document_ids]).compact_blank.map { |id| Integer(id.to_s, 10) }.uniq.sort
    rescue ArgumentError
      raise FileSet::Invalid, { "keep_document_ids" => [ "Only files from the current revision can be carried forward" ] }
    end

    def portal_descriptor
      @portal_descriptor ||= @company.portal_submittable_intake_descriptor
    end

    def incoming_files(descriptor)
      files = []
      descriptor.portal_roles.each do |portal_role|
        upload = @params[portal_role] || @params[portal_role.to_sym]
        files << [ portal_role, upload ] if upload.present?
      end
      Array(@params[:attachments]).compact_blank.each { |file| files << [ "attachment", file ] }
      files
    end

    def kept_documents(current, keep_ids)
      return [] if keep_ids.empty?

      access = ClientDocumentAccess.new(company: @company, user: @actor)
      links = current ? current.submission_documents.includes(:client_document).select { |link| access.visible?(link.client_document) } : []
      available = links.index_by(&:client_document_id)
      missing = keep_ids.reject { |id| available.key?(id) }
      raise FileSet::Invalid, { "keep_document_ids" => [ "Only files from the current revision can be carried forward" ] } if missing.any?

      keep_ids.map { |id| available.fetch(id) }
    end

    # A new hours workbook is checked before it is saved, so the client fixes
    # wrong-period files and row mistakes themselves. Returns the notices for
    # an accepted workbook, or nil when no new workbook was uploaded.
    def check_workbook!(descriptor, prepared)
      return nil unless descriptor.key == "cornerstone_workbook"

      role = descriptor.portal_role_for("cornerstone_workbook")
      item = prepared.find { |candidate| candidate.role == role }
      return nil unless item

      check = WorkbookCheck.new(company: @company, entry: @entry, catalog: @catalog).call(item.file)
      return check.notices if check.problems.empty?

      # Row problems get a heading; a file-level refusal (wrong file) stands alone.
      rows = check.problems.any? { |problem| problem.start_with?("Row ") }
      raise FileSet::Invalid, { role => (rows ? [ "Fix these in your workbook, then upload it again:" ] : []) + check.problems }
    end

    def validate_roles!(kept, prepared, answers:)
      descriptor = portal_descriptor
      roles = kept.map(&:role) + prepared.map(&:role)
      errors = {}
      if (roles - descriptor.portal_roles - [ "attachment" ]).any?
        errors["keep_document_ids"] = [ "Keep only files that belong to the current payroll file format." ]
      end

      linkable_slot = descriptor.files.find { |slot| descriptor.portal_role_for(slot.role).present? && slot.supports_link }
      if linkable_slot
        workbook_role = descriptor.portal_role_for(linkable_slot.role)
        choice = answers[:workbook_choice]
        workbook = roles.include?(workbook_role)
        link = answers[:changes_link_url].present?
        unless %w[attach link none].include?(choice)
          errors["workbook_choice"] = [ "Choose: attach the Excel file, send a link, or no tips or loans this period" ]
        end
        errors[workbook_role] = [ workbook_role == "changes_workbook" ? "Attach the tips & loans Excel file" : "Attach the #{linkable_slot.portal_label || linkable_slot.label}" ] if choice == "attach" && !workbook
        errors["changes_link_url"] = [ "Enter a full https:// link" ] if choice == "link" && !link
        if (workbook && choice != "attach") || (link && choice != "link")
          errors["workbook_choice"] = [ "Choose exactly one: attach the Excel file, send a link, or no tips or loans" ]
        end
        new_excel = prepared.any? { |item| item.role == "attachment" && File.extname(item.file.original_filename).downcase.in?(%w[.xls .xlsx]) }
        new_workbook = prepared.any? { |item| item.role == workbook_role }
        supporting = ActiveModel::Type::Boolean.new.cast(@params[:excel_attachments_supporting])
        if new_excel && !new_workbook && !supporting
          errors["attachment"] = [ "Is this the tips & loans Excel file? Use it as the tips & loans Excel file, or confirm it is supporting material." ]
        end
      end

      descriptor.files.each do |slot|
        portal_role = descriptor.portal_role_for(slot.role)
        next if portal_role.blank?

        count = roles.count(portal_role)
        max_allowed = slot.max || 1
        # Client portal required slots come from the descriptor (never weakened
        # by staff-side intake.required_sources completeness overrides).
        required = portal_role == "revel_payroll" || (slot.required_by_default && !slot.supports_link && slot.waivable.blank?)

        if count.zero? && required
          errors[portal_role] = [
            portal_role == "revel_payroll" ? "Attach the Revel payroll PDF" : "Attach the #{slot.portal_label || slot.label}"
          ]
        elsif count > max_allowed
          errors[portal_role] = [
            case portal_role
            when "revel_payroll" then "Send one Revel payroll PDF per revision"
            when "changes_workbook" then "Send one tips & loans workbook per revision"
            else "Send at most #{max_allowed} #{slot.portal_label || slot.label} per revision"
            end
          ]
        end
      end
      raise FileSet::Invalid, errors if errors.any?
    end

    def content_fingerprint(answers, documents)
      fingerprint(answers: answers, documents: documents.sort)
    end

    def fingerprint(**parts)
      Digest::SHA256.hexdigest(JSON.generate(parts.transform_values { |value| value.is_a?(Hash) ? value.sort.to_h : value }))
    end

    def title_for(item, period, revision, descriptor = portal_descriptor)
      case item.role
      when "revel_payroll" then "Revel payroll · #{period.label} · revision #{revision}"
      when "changes_workbook" then "Payroll changes workbook · #{period.label} · revision #{revision}"
      else
        slot = descriptor&.file_slot_for_portal_role(item.role)
        slot ? "#{slot.label} · #{period.label} · revision #{revision}" : item.file.original_filename
      end
    end
  end
end
