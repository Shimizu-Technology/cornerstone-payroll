# frozen_string_literal: true

module TaxReturns
  # Which return or letter a person should open next (Tax Home, "Your next
  # one"). The order is decided here and nowhere else, from what NextStep says
  # each return needs.
  #
  # What waits on this person:
  # - a return or letter they have, when the next step is ours, when it is
  #   late, or when the client just sent a paper. One that only waits for the
  #   client, or for somebody else's review, isn't theirs to do.
  # - one they are asked to review. A Tax admin also gets those with nobody
  #   set as the reviewer, since only an admin can approve them.
  # - a letter nobody has, once its answer-by date is near, so it isn't missed.
  #
  # The order: letters with a near answer-by date, returns with a new paper,
  # late ones, ones waiting for their review, then the rest they have. Inside
  # each, the earliest due date first and no date last.
  class NextUp
    NEAR_DAYS = TaxReturnListQuery::DUE_SOON_DAYS
    # How long a paper counts as just sent, if nobody has touched the return.
    NEW_PAPER_DAYS = 7
    ORDER = %w[letter new_paper late review own].freeze
    REVIEW_KEYS = %w[review set_preparer needs_review].freeze

    Result = Data.define(:items, :total, :skipped)
    Item = Data.define(:tax_return, :next_step, :reason, :new_paper)

    # steps: a NextStep for the same person. load_rows: turns a scope into
    # returns with their bill, client, stage and people (TaxReturnRows).
    def initialize(query:, steps:, actor:, admin:, load_rows:)
      @query = query
      @steps = steps
      @actor = actor
      @admin = admin
      @load_rows = load_rows
    end

    # The first `limit` that aren't in skip (return IDs), and how many wait in all.
    def call(limit:, skip: [])
      waiting = items
      left = waiting.reject { |item| skip.include?(item.tax_return.id) }
      Result.new(items: left.first(limit), total: waiting.size, skipped: waiting.size - left.size)
    end

    private

    attr_reader :query, :steps, :actor, :admin

    def items
      returns = @load_rows.call(candidates)
      return [] if returns.empty?

      next_steps = steps.for(returns)
      new_papers = new_papers(returns)
      returns.filter_map do |tax_return|
        item(tax_return, next_steps.fetch(tax_return.id), new_papers.include?(tax_return.id))
      end.sort_by do |item|
        due = item.tax_return.due_on
        [ ORDER.index(item.reason), due ? 0 : 1, due ? due.jd : 0, item.tax_return.id ]
      end
    end

    # A few more than what waits on this person; NextStep decides the rest.
    def candidates
      open = query.state(query.base, "open")
      open.where(assigned_to_id: actor.id)
        .or(open.where(tax_workflow_stage_id: query.stage_ids(:review_queue), review_approval_event_id: nil,
          reviewed_by_id: admin ? [ actor.id, nil ] : actor.id))
        .or(open.where(assigned_to_id: nil, return_type: "notice").where(due_on: ..near_date))
    end

    def item(tax_return, step, new_paper)
      mine = tax_return.assigned_to_id == actor.id
      new_paper &&= mine
      reason = if near_letter?(tax_return) && (mine || tax_return.assigned_to_id.nil?) then "letter"
      elsif new_paper then "new_paper"
      elsif mine && tax_return.late?(query.today) && step[:key] != "with_reviewer" then "late"
      elsif for_my_review?(tax_return, step) then "review"
      elsif mine && step[:waiting_on] == "us" && step[:key] != "with_reviewer" then "own"
      end
      Item.new(tax_return: tax_return, next_step: step, reason: reason, new_paper: new_paper) if reason
    end

    # Being in the review stage isn't enough: one sent back, rejected or exempt
    # needs something else next. A letter is never told it needs a review, but
    # until it's answered the person set as its reviewer has it to check.
    def for_my_review?(tax_return, step)
      return false if query.stage_ids(:review_queue).exclude?(tax_return.tax_workflow_stage_id) || tax_return.review_approval_event_id
      return REVIEW_KEYS.include?(step[:key]) || step[:key] == "letter" if tax_return.reviewed_by_id == actor.id

      admin && tax_return.reviewed_by_id.nil? && REVIEW_KEYS.include?(step[:key])
    end

    def near_letter?(tax_return)
      tax_return.notice? && tax_return.still_to_file? && tax_return.due_on.present? && tax_return.due_on <= near_date
    end

    def near_date
      query.today + NEAR_DAYS
    end

    # Returns whose client sent a file in the last week that no virus check has
    # refused, with no move and no change by staff since.
    def new_papers(returns)
      ids = returns.map(&:id)
      sent = TaxReturnDocument.for_organization(query.organization).live
        .where(tax_return_id: ids, upload_source: "portal", created_at: NEW_PAPER_DAYS.days.ago..)
        .where.not(scan_status: DocumentsIn::BLOCKED_STATUSES).group(:tax_return_id).maximum(:created_at)
      return Set.new if sent.empty?

      touched = TaxReturnWorkflowEvent.for_organization(query.organization).where(tax_return_id: sent.keys, actor_type: "staff")
        .group(:tax_return_id).maximum(:occurred_at)
      returns.select do |tax_return|
        at = sent[tax_return.id]
        at && DocumentsIn.since_move?(tax_return, at) && (touched[tax_return.id].nil? || at > touched[tax_return.id])
      end.to_set(&:id)
    end
  end
end
