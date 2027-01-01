# frozen_string_literal: true

module TaxPortal
  # How far a return is, in the four steps its client sees (p2.86): Papers,
  # Preparing, Signing, Done.
  #
  # A firm can rename, add, reorder and turn off stages, so a step comes from
  # what the stage is (its flags, its portal action and where it sits among
  # the firm's other stages), never from its name or slug:
  #
  # - asks for documents: Papers.
  # - sits before the stage that asks for documents, or is the platform's own
  #   first stage whatever it is called now: Papers.
  # - asks for a signature: Signing.
  # - can't be entered unsigned, or is for picking up: past Signing, with Done
  #   still to come.
  # - closes the return: Done, unless it still asks the client to sign or to
  #   come and pick it up.
  # - anything else: Preparing, or past Signing when it comes after the stage
  #   that asks for a signature and there is one.
  #
  # What is recorded on the return holds the line back: while a paper is still
  # needed it is at Papers, while we wait for a signature it is no further than
  # Signing, and a filing that was rejected is never Done.
  #
  # A portal session can't read a stage the firm turned off. Then the line
  # goes only as far as the return's own signature, filing and closing do.
  class ReturnProgress
    STEPS = %w[papers preparing signing done].freeze
    # Past Signing: everything but Done is behind it.
    SIGNED = "signed"
    ORDER = { "papers" => 0, "preparing" => 1, "signing" => 2, SIGNED => 3, "done" => 4 }.freeze
    FIRST_STAGE_KEYS = %w[intake_received documents_pending].freeze
    FILED = (TaxReturn::FILED_STATUSES - %w[rejected]).freeze

    # stages: the firm's active stages in order. waiting: a paper is needed.
    def initialize(tax_return, stages:, waiting:)
      @tax_return = tax_return
      @stages = stages
      @stage = stages.find { |stage| stage.id == tax_return.tax_workflow_stage_id }
      @waiting = waiting
    end

    attr_reader :stage

    # papers, preparing, signing, signed (past Signing) or done.
    def at
      @at ||= if @waiting then "papers"
      elsif closed? then past_signing(rejected? ? SIGNED : "done")
      elsif FILED.include?(@tax_return.filing_status) then SIGNED
      elsif @stage then at_stage
      elsif @tax_return.tax_workflow_stage_id then at_hidden_stage
      else "papers"
      end
    end

    # Each step with where it stands: complete, current, upcoming, or
    # not_needed for a signature nobody had to give.
    def steps
      position = ORDER.fetch(at)
      STEPS.each_with_index.map do |key, index|
        state = if index > position || (key == "done" && at != "done") then "upcoming"
        elsif index == position && at != "done" then "current"
        elsif key == "signing" && !signed? then "not_needed"
        else "complete"
        end
        { key: key, state: state }
      end
    end

    # The stage is the one that asks for a signature.
    def asks_to_sign?(stage = @stage)
      stage.present? && (stage.portal_action_kind == "ready_to_sign" || stage.requests_signature_on_entry)
    end

    def finished?
      at == "done"
    end

    def signed?
      @tax_return.signature_status == "signed"
    end

    def rejected?
      @tax_return.filing_status == "rejected"
    end

    private

    def closed?
      @stage ? @stage.is_terminal && !asks_of_client? : @tax_return.tax_workflow_stage_id.present? && @tax_return.completed_at.present?
    end

    def asks_of_client?
      @stage.portal_action_kind == "ready_for_pickup" ||
        (@stage.portal_action_kind == "ready_to_sign" && !@tax_return.signature_complete?)
    end

    def at_stage
      case @stage.portal_action_kind
      when "documents_needed" then return "papers"
      when "ready_for_pickup" then return past_signing(SIGNED)
      end
      return @tax_return.signature_complete? ? SIGNED : "signing" if asks_to_sign?
      return past_signing(SIGNED) if @stage.requires_signature_before_entry || (signing_behind? && @tax_return.signature_status != "not_needed")

      before_papers? ? "papers" : "preparing"
    end

    def at_hidden_stage
      return SIGNED if signed?

      @tax_return.signature_status == "requested" ? "signing" : "papers"
    end

    # A later step, unless we still wait for the signature that comes before it.
    def past_signing(step)
      return step if @tax_return.signature_complete?
      return "signing" if @tax_return.signature_status == "requested"

      step == SIGNED && signing_ahead? ? "preparing" : step
    end

    def before_papers?
      return false if signing_behind?

      FIRST_STAGE_KEYS.include?(@stage.platform_default_key) ||
        (stages_after.any? { |stage| documents?(stage) } && stages_before.none? { |stage| documents?(stage) })
    end

    def documents?(stage)
      stage.portal_action_kind == "documents_needed"
    end

    def signing_behind?
      stages_before.any? { |stage| asks_to_sign?(stage) || stage.requires_signature_before_entry }
    end

    def signing_ahead?
      @stage.present? && stages_after.any? { |stage| asks_to_sign?(stage) }
    end

    def stages_before
      @stages.take_while { |stage| stage.id != @stage.id }
    end

    def stages_after
      @stages.drop(@stages.index(@stage) + 1)
    end
  end
end
