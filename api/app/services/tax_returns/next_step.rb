# frozen_string_literal: true

module TaxReturns
  # What each return needs next, in the words staff read on the Returns list,
  # the return page, Tax Home and the Board. It is worked out once, here, from
  # what is recorded (papers asked for, review, signature, filing, balance) and
  # what kind of stage the return is in. Firms rename, add, reorder and turn
  # off stages, so a stage's name never decides anything.
  #
  # Each answer is { key:, waiting_on:, text:, detail: }:
  # - waiting_on: "us", "client" or "done".
  # - text: one short sentence for a list.
  # - detail: a little more for the return's own page.
  #
  # It never says something is done that isn't recorded; where a fact is
  # missing it says less. A letter (Notice Response) is never told it needs a
  # review or a signature.
  #
  # Call #for once per list with the returns already loaded (client, stage,
  # people). It reads what else it needs in a fixed number of queries.
  class NextStep
    # Seeded stages by key, then a firm's own stages by what the client's
    # portal shows. Anything else is :own, and only the facts speak for it.
    KINDS_BY_KEY = {
      "intake_received" => :new, "documents_pending" => :papers, "in_preparation" => :prepare, "in_review" => :review,
      "ready_to_sign" => :sign, "filing" => :file, "ready_for_pickup" => :pickup
    }.freeze
    KINDS_BY_PORTAL_ACTION = { "documents_needed" => :papers, "ready_to_sign" => :sign, "ready_for_pickup" => :pickup }.freeze
    MAX_PAPERS = 3
    LONG_WAIT_DAYS = 10

    def self.kind(stage)
      return :new unless stage

      KINDS_BY_KEY[stage.platform_default_key] || KINDS_BY_PORTAL_ACTION[stage.portal_action_kind] || :own
    end

    # The review stage, when being in it means "waiting for review". With the
    # seeded one turned off, a return is approved from the stage before, which
    # may be the one it is prepared in: then being there says nothing.
    def self.review_queue_stage(stages)
      stage = Review.review_stage_in(stages)
      stage if stage && %i[review own].include?(kind(stage))
    end

    def initialize(organization:, actor:, admin:, stages: nil, today: TaxReturnListQuery.guam_today)
      @organization = organization
      @actor = actor
      @admin = admin
      @stages = stages
      @today = today
    end

    # { return id => step }. bills: { return id => TaxReturns::Bill } for
    # returns that weren't loaded with BillSql.with_bill.
    def for(returns, bills: {})
      returns = returns.to_a
      return {} if returns.empty?

      load_facts(returns)
      @bills = bills
      returns.to_h do |tax_return|
        bill = bills[tax_return.id]
        [ tax_return.id, step_for(tax_return, bill ? bill.balance_cents : tax_return.bill_balance_cents) ]
      end
    end

    private

    attr_reader :organization, :actor, :admin, :today

    def load_facts(returns)
      ids = returns.map(&:id)
      @requests = TaxDocumentRequest.for_organization(organization).where(tax_return_id: ids).ordered
        .select(:id, :tax_return_id, :organization_id, :label, :status, :asked_at, :received_at, :cancelled_at).group_by(&:tax_return_id)
      # Each return's last move (or send-back) and its last approval.
      events = TaxReturnWorkflowEvent.for_organization(organization)
        .where(tax_return_id: ids, event_type: %w[status_changed sent_back approved])
        .select("DISTINCT ON (tax_return_id, event_type = 'approved') *")
        .order(Arel.sql("tax_return_id, event_type = 'approved', id DESC")).to_a
      approvals, moves = events.partition { |event| event.event_type == "approved" }
      @last_moves = moves.index_by(&:tax_return_id)
      @approvals = approvals.index_by(&:id)
      @stages ||= TaxWorkflowStage.for_organization(organization).to_a
      @review_stage = Review.review_stage_in(@stages)
      @review_queue_stage = self.class.review_queue_stage(@stages)
      @policy ||= TaxPracticeSetting.current_for(organization).self_approval_policy
    end

    def step_for(tax_return, balance)
      kind = self.class.kind(tax_return.stage)
      return finished(tax_return, balance) if tax_return.stage&.is_terminal
      return rejected(tax_return) if tax_return.filing_status == "rejected"
      return letter(tax_return, kind, balance) if tax_return.notice?
      return already_done(tax_return, balance) if tax_return.filed? && tax_return.completed_at
      return ready_for_pickup(tax_return, balance) if tax_return.filed?

      approved = tax_return.review_approval_event_id.present? || tax_return.review_rule_exempt
      return sent_back(tax_return) if !approved && sent_back_event(tax_return)
      return ready_to_file(tax_return, kind, balance) if approved
      return review(tax_return) if tax_return.tax_workflow_stage_id == @review_queue_stage&.id

      not_approved(tax_return, kind)
    end

    def not_approved(tax_return, kind)
      case kind
      when :prepare then prepare(tax_return)
      when :new, :papers then papers(tax_return)
      when :sign, :file, :pickup then tax_return.signature_complete? ? needs_review(tax_return) : needs_signature(tax_return)
      when :review then needs_review(tax_return)
      else own_stage(tax_return)
      end
    end

    # A stage of the firm's own, before approval: past the review stage it
    # still needs one; before it, it is still being prepared.
    def own_stage(tax_return)
      stage = tax_return.stage
      if @review_stage && ([ stage.position, stage.id ] <=> [ @review_stage.position, @review_stage.id ]) == 1
        return needs_review(tax_return)
      end

      needed(tax_return).any? ? waiting_for_papers(tax_return) : prepare(tax_return)
    end

    def finished(tax_return, balance)
      detail = [ tax_return.still_to_file? ? "It’s closed." : filed_on(tax_return) ]
      detail << (balance.positive? ? "#{client_name(tax_return)} still owes #{money(balance)}." : "Nothing left to do.")
      step("finished", "done", "Finished", detail)
    end

    def rejected(tax_return)
      step("fix_filing", "us", "The filing was rejected. Fix it and file again",
        [ "Record the new filing here once it’s done.", holder(tax_return) ])
    end

    def sent_back(tax_return)
      event = sent_back_event(tax_return)
      note = event.description.to_s.delete_prefix("Sent back: ")
      who = event.actor_name.presence
      step("fix", "us", "Sent back: fix it", [ who ? "#{who} sent it back: #{sentence(note)}" : sentence(note), still_waiting(tax_return) ])
    end

    def papers(tax_return)
      case DocumentsIn.state(tax_return, requests: @requests.fetch(tax_return.id, []), last_upload_at: nil)
      when :waiting then waiting_for_papers(tax_return)
      when :all_received
        step("start", "us", "Papers are all in, start it", [ "Everything we asked for is in.", holder(tax_return) ])
      when :none_left
        step("start", "us", "Nothing left to wait for, start it", [ "We’re not waiting for any papers.", holder(tax_return) ])
      else
        step("check_papers", "us", "Check what papers we have", [ "Ask for what’s missing, or start if everything is here." ])
      end
    end

    def waiting_for_papers(tax_return)
      asked = needed(tax_return).filter_map(&:asked_at).min&.in_time_zone(TaxReturnListQuery::TIME_ZONE)&.to_date
      if asked
        days = (today - asked).to_i
        detail = "Asked #{date(asked)}#{", #{days} days ago" if days >= LONG_WAIT_DAYS}."
      end
      step("wait_papers", "client", "Waiting for #{paper_names(tax_return)}", [ detail ])
    end

    def prepare(tax_return)
      step("prepare", "us", "Prepare the return", [ holder(tax_return), still_waiting(tax_return), "It needs a review when it’s done." ])
    end

    def review(tax_return)
      permissions = Review.new(tax_return, actor: actor, admin: admin, review_stage: @review_stage, self_approval_policy: @policy)
        .approval_permissions
      reviewer = tax_return.reviewed_by
      if permissions[:can_approve]
        prepared = tax_return.assigned_to ? "Prepared by #{tax_return.assigned_to.name}." : nil
        approve = permissions[:requires_reason] ? "Approve it with a short reason, or send it back with a note." :
          "Approve it, or send it back with a note."
        step("review", "us", "Ready for your review", [ prepared, approve ])
      elsif reviewer && reviewer.id != actor.id
        step("with_reviewer", "us", "With #{first_name(reviewer)} for review",
          [ "#{reviewer.name} will approve it or send it back." ])
      elsif permissions[:is_own_work] && (tax_return.review_preparer_ids + [ tax_return.assigned_to_id ]).compact.empty?
        # The server counts a return with no preparer as anyone's own work.
        step("set_preparer", "us", "Choose who prepared it, so it can be reviewed", [ "Nobody is set as the preparer yet." ])
      elsif permissions[:is_own_work]
        step("with_reviewer", "us", "Someone else needs to review it", [ "You worked on this one, so another person has to approve it." ])
      else
        step("with_reviewer", "us", "Waiting for a Tax admin to review", [ "Nobody is set as the reviewer yet." ])
      end
    end

    def needs_review(tax_return)
      move = if @review_queue_stage && @review_queue_stage.id != tax_return.tax_workflow_stage_id
        "Move it to #{@review_queue_stage.name} to have it checked."
      end
      step("needs_review", "us", "It needs a review before it’s filed", [ "Nobody has approved it yet.", move ])
    end

    def ready_to_file(tax_return, kind, balance)
      return needs_signature(tax_return) unless tax_return.signature_complete?

      kind == :pickup ? pickup_without_filing(tax_return, balance) : file(tax_return)
    end

    def needs_signature(tax_return)
      approval = @approvals[tax_return.review_approval_event_id]
      reviewed = if approval&.actor_name.present? then "Approved by #{approval.actor_name}."
      elsif !tax_return.review_approval_event_id && !tax_return.review_rule_exempt then "Nobody has approved it yet."
      end
      step("sign", "client", "#{client_name(tax_return)} needs to sign",
        [ reviewed, "It can’t be filed until it’s signed, or the signature is waived." ])
    end

    def file(tax_return)
      signed = if tax_return.signature_status == "waived" then "Signature waived."
      elsif tax_return.signed_at then "Signed #{date(tax_return.signed_at)}."
      end
      step("file", "us", "File it, then record it here", [ signed, "File from your tax software first." ])
    end

    def ready_for_pickup(tax_return, balance)
      if balance.positive?
        return step("pickup_owing", "client", "Ready for pickup. #{client_name(tax_return)} owes #{money(balance)}",
          [ filed_on(tax_return), "Take the payment when they pick up." ])
      end

      step("pickup", "client", "Give #{client_name(tax_return)} the papers",
        [ filed_on(tax_return), paid(tax_return), "Close it when they’ve picked up." ])
    end

    # Our own returns carry a finished date only in a closing stage
    # (TaxReturn#apply_stage_entry). One that was finished in the old Tax app
    # can arrive in any stage: nobody is waiting to pick it up.
    def already_done(tax_return, balance)
      owes = "#{client_name(tax_return)} still owes #{money(balance)}." if balance.positive?
      step("close", "us", "Already finished. Close it",
        [ filed_on(tax_return), "It was marked finished on #{date(tax_return.completed_at)}.", owes ])
    end

    # The stage says pickup, but no filing was recorded, so don't say it was.
    def pickup_without_filing(tax_return, balance)
      owes = "#{client_name(tax_return)} owes #{money(balance)}." if balance.positive?
      step("record_filing", "us", "Ready for pickup, but no filing is recorded",
        [ "If it was filed, record it here. If not, file it first.", owes ])
    end

    def letter(tax_return, kind, balance)
      unless tax_return.filed?
        return sent_back(tax_return) if sent_back_event(tax_return)
        return waiting_for_papers(tax_return) if needed(tax_return).any?
      end

      owes = "#{client_name(tax_return)} owes #{money(balance)}" if balance.positive?
      if kind == :pickup
        return step("letter_pickup", "client", owes ? "Ready for pickup. #{owes}" : "Give #{client_name(tax_return)} the papers",
          [ "Close it when they’ve picked up." ])
      end
      if tax_return.filed?
        return step("letter_close", "us", "Answer recorded. Close it when you’re done", [ ("#{owes}." if owes) ])
      end

      due = tax_return.due_on ? "Answer by #{date(tax_return.due_on)}." : "No answer-by date is set."
      step("letter", "us", "Answer the letter", [ due, holder(tax_return) ])
    end

    def step(key, waiting_on, text, detail)
      { key: key, waiting_on: waiting_on, text: text, detail: detail.compact.join(" ").presence }
    end

    def sent_back_event(tax_return)
      event = @last_moves[tax_return.id]
      event if event&.event_type == "sent_back"
    end

    def needed(tax_return)
      @requests.fetch(tax_return.id, []).select(&:needed?)
    end

    def paper_names(tax_return)
      labels = needed(tax_return).map(&:label)
      more = labels.size - MAX_PAPERS
      more.positive? ? "#{labels.first(MAX_PAPERS).join(', ')} and #{more} more" : labels.join(", ")
    end

    def still_waiting(tax_return)
      "Still waiting for #{paper_names(tax_return)}." if needed(tax_return).any?
    end

    def holder(tax_return)
      return "You have it." if tax_return.assigned_to_id == actor.id

      tax_return.assigned_to ? "#{tax_return.assigned_to.name} has it." : "Nobody has it yet."
    end

    def filed_on(tax_return)
      tax_return.filed_at ? "Filed #{date(tax_return.filed_at)}." : "Filed."
    end

    # The bill's own status: no balance can also mean no fee was ever added.
    def paid(tax_return)
      bill = @bills[tax_return.id]
      case bill ? bill.payment_status(tax_return) : tax_return.bill_payment_status
      when "paid" then "Paid in full."
      when "waived" then "The fee was waived."
      else "Nothing is owed."
      end
    end

    def client_name(tax_return)
      client = tax_return.tax_client
      (client.individual? && client.first_name.presence) || client.display_name
    end

    def first_name(user)
      user.name.to_s.split.first || "someone"
    end

    def sentence(text)
      text.match?(/[.!?]\z/) ? text : "#{text}."
    end

    def money(cents)
      ActiveSupport::NumberHelper.number_to_currency(cents / 100r, precision: (cents % 100).zero? ? 0 : 2)
    end

    def date(value)
      day = value.is_a?(Date) ? value : value.in_time_zone(TaxReturnListQuery::TIME_ZONE).to_date
      day.strftime(day.year == today.year ? "%b %-d" : "%b %-d, %Y")
    end
  end
end
