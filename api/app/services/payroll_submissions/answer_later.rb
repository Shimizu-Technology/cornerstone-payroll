# frozen_string_literal: true

module PayrollSubmissions
  # The client fills in one entry they had marked "I'll send this later".
  # It is saved as an ordinary new version of what they sent: the same files,
  # and every other answer exactly as it was. Only this answer is checked, so
  # an earlier one that couldn't be sent again now (a raise already on
  # payroll, say) never stands in the way. The one thing it's compared with
  # the others for is paying the same hours or pay twice.
  class AnswerLater < CreateRevision
    CHANGED = "Something newer was sent for this payday. Reload to see it, then add this."
    FILES_CHANGED = "Your earlier files can't be sent again on their own. Use Send an update instead."

    def initialize(answer:, params:, **options)
      super(params: params, **options)
      @answer = answer.stringify_keys
    end

    def call
      key = @params[:idempotency_key].presence&.to_s
      sent = key && @entry.record&.submissions&.find_by(submitted_by_id: @actor.id, idempotency_key: key)
      return Result.new(submission: sent, outcome: :replayed) if sent

      latest = base
      raise Conflict, CHANGED unless latest && latest.revision.to_s == @params[:based_on_revision].to_s && waiting_row(latest)

      @params = @params.merge(keep_document_ids: latest.submission_documents.pluck(:client_document_id))
      super
    rescue FileSet::Invalid
      raise Conflict, FILES_CHANGED
    end

    private

    def base = @entry.record&.submissions&.reload&.first

    def waiting_row(submission)
      submission.change_rows.find { |row| row["later"] && row["standing_change_id"].to_s == @answer["standing_change_id"].to_s }
    end

    # Read again under the locks by CreateRevision, which refuses the send if
    # anything moved in between.
    def normalized_answers
      latest = base
      waiting = latest && waiting_row(latest)
      raise Conflict, CHANGED unless waiting

      answer = ChangeRows.normalize!([ @answer.merge(waiting.slice("kind", "employee_id", "employee_wage_rate_id")) ],
        company_id: @company.id, rates_on: @entry.end_date, extra_hours_config: extra_hours_config,
        source_type: portal_descriptor&.key, whole_form: false).sole
      refuse_paying_twice!(answer, latest.change_rows)
      { workbook_choice: latest.workbook_choice, no_changes: latest.no_changes, changes_link_url: latest.changes_link_url, notes: latest.notes,
        change_rows: latest.change_rows.map { |row| row == waiting ? answer : row } }
    end

    def refuse_paying_twice!(answer, others)
      sent = ChangeRows.pays_for(answer) && others.find { |row| ChangeRows.pays_for(row) == ChangeRows.pays_for(answer) }
      return unless sent

      name = Employee.find_by(id: sent["employee_id"], company_id: @company.id)&.full_name
      what = sent["kind"] == "owner_pay" ? "$#{sent['amount']} for #{name}" : "#{sent['hours']} hours for #{name}, #{sent['wage_rate_label']}"
      raise ChangeRows::Invalid, { "changes" => [ "You already sent #{what}, this payday, so this could be paid twice. " \
        "Choose Send an update and keep one line with the right #{sent['kind'] == 'owner_pay' ? 'amount' : 'hours'}." ] }
    end
  end
end
