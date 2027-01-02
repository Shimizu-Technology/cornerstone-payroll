# frozen_string_literal: true

module TaxPortal
  # What a tax client sees about a published return (#984, p2.86): one headline
  # that says where things stand for them, one plain line under it, four steps
  # (TaxPortal::ReturnProgress), the papers staff asked for by name and the
  # bill staff chose to show (TaxPortal::BillPresenter).
  #
  # The headline is worked out here and nowhere else, from what is true: papers
  # still needed, then what the stage asks of the client (portal_action_kind),
  # a signature, what is recorded about filing, and whether it is closed. A
  # stage's name or slug never decides it and never leaves here. The firm's
  # own words for a stage (office_words) do, when the firm wrote them and the
  # headline comes from that stage too.
  #
  # It says only what is recorded: "signed" and "filed" come from the return's
  # own signature and filing status, and a balance on a bill the client can
  # see is never followed by "nothing for you to do". Someone who can't see
  # the bill isn't told about it. A view-only person gets the same facts, with
  # nothing asked of them.
  #
  # Nothing staff-only is in the payload: who works on the return, reviews,
  # notes, the office's due date, stage names, fees that aren't shared and the
  # raw signature and filing statuses all stay here.
  #
  # Call it inside the portal scope: stages, documents and requests are read
  # through the tax_portal_select policies.
  class ReturnPresenter
    TITLES = {
      "business" => "business tax return", "amended" => "corrected tax return",
      "extension" => "request for more time to file", "notice" => "tax letter"
    }.freeze
    # Kinds of return the title alone can't tell from an ordinary one.
    KINDS = { "prior_year" => "past-year return", "other" => "other return" }.freeze
    PLATFORM_DESCRIPTIONS = TaxWorkflowStage::PLATFORM_DEFAULTS.pluck(:description).freeze
    NOTHING_TO_DO = "Nothing for you to do right now."
    BILL_BELOW = "Your bill is below. Nothing else for you to do right now."

    # by_stage: the headline says what the stage itself is about, so the
    # firm's own words for that stage belong under it.
    Said = Data.define(:headline, :line, :by_stage) do
      def initialize(headline:, line:, by_stage: true) = super
    end

    # bills: a TaxPortal::BillPresenter for the same returns and link.
    # visible: every return the link can see, when that is more than returns.
    def initialize(organization_id:, returns:, can_upload:, bills:, visible: nil)
      @organization_id = organization_id
      @returns = returns
      @can_upload = can_upload
      @bills = bills
      @visible = visible
    end

    def summaries
      @returns.map { |tax_return| summary(tax_return) }
    end

    # One return on its own page: which letter it is, and how many others the
    # person can open.
    def detail(tax_return)
      summary(tax_return).merge(letter_about: letter_about(tax_return), other_returns_count: [ title_returns.size - 1, 0 ].max)
    end

    def summary(tax_return)
      asked = document_requests.fetch(tax_return.id, [])
      requests = asked.reject(&:cancelled?)
      waiting = requests.count(&:needed?)
      papers = papers_state(tax_return, asked)
      progress = ReturnProgress.new(tax_return, stages: stages, waiting: waiting.positive? || papers == :nothing)
      bill = @bills.bill(tax_return)
      owed = bill.present? && bill.fetch(:balance_cents, 0).positive?
      said = say(tax_return, progress, waiting: waiting, papers: papers, any_asked: requests.any?, owed: owed)
      asked_of_client = waiting.positive? || papers == :nothing || to_sign?(tax_return, progress) || to_pick_up?(progress) || owed
      {
        id: tax_return.id, title: title(tax_return), letter: tax_return.notice?,
        headline: said.headline, line: said.line, office_words: office_words(tax_return, progress, said),
        action_needed: asked_of_client, finished: progress.finished? && !asked_of_client,
        steps: (progress.steps unless tax_return.notice?),
        documents_enabled: tax_return.documents_enabled,
        papers_needed: (waiting.positive? ? "named" : ("any" if papers == :nothing)),
        document_requests: requests.map { |request| DocumentRequestPayload.summary(request) },
        bill: bill, fee_for: (Words.for(tax_return).fee_for if bill)
      }
    end

    private

    def say(tax_return, progress, waiting:, papers:, any_asked:, owed:)
      words = Words.for(tax_return)
      rest = owed ? BILL_BELOW : NOTHING_TO_DO
      if waiting.positive?
        Said.new(papers_headline(waiting), with_signature(papers_line(waiting, tax_return, words), tax_return, progress), papers.present?)
      elsif papers == :nothing
        with_papers_to_bring(tax_return, progress, any_asked, rest)
      elsif progress.stage&.portal_action_kind == "ready_to_sign" && !tax_return.signature_complete?
        Said.new(words.ready_to_sign, sign_line)
      elsif to_pick_up?(progress)
        Said.new(words.ready_for_pickup,
          with_signature(@can_upload ? "Come by our office to get your copy." : "It’s ready at our office.", tax_return, progress))
      elsif tax_return.signature_status == "requested"
        Said.new(@can_upload ? "We need your signature" : "We’re waiting for a signature", sign_line,
          progress.stage.present? && progress.stage.requests_signature_on_entry)
      elsif progress.rejected?
        Said.new("We’re working on a filing problem", "#{words.rejected} We’re working on it. #{rest}", false)
      elsif progress.finished?
        Said.new(words.finished, rest)
      elsif tax_return.filing_status == "accepted"
        Said.new(words.accepted, rest, false)
      elsif ReturnProgress::FILED.include?(tax_return.filing_status)
        Said.new(words.filed, rest, false)
      elsif papers
        papers_in(papers, rest)
      elsif progress.at == ReturnProgress::SIGNED && progress.signed?
        Said.new("We have your signature", "#{words.finishing}. #{rest}")
      else
        Said.new({ "papers" => words.on_our_list, "preparing" => words.preparing }.fetch(progress.at, words.finishing), rest)
      end
    end

    def papers_headline(count)
      papers = count == 1 ? "one paper" : "#{count} papers"
      @can_upload ? "We need #{papers} from you" : "We’re waiting for #{papers}"
    end

    # Why we need it, going by how far the return had got without it.
    def papers_line(count, tax_return, words)
      it = count == 1 ? "it" : "them"
      return "We need #{it} to answer your letter." if tax_return.notice?

      without = ReturnProgress.new(tax_return, stages: stages, waiting: false).at
      case without
      when "papers" then "We can start once #{count == 1 ? "it’s" : "they’re"} here."
      when "preparing" then "We need #{it} to finish your #{words.noun}."
      else "We still need #{it} for your #{words.noun}."
      end
    end

    # The stage itself asks for papers and nothing is named.
    def with_papers_to_bring(tax_return, progress, asked_before, rest)
      headline, line = if !@can_upload
        [ asked_before ? "We’re waiting for something more" : "We’re waiting for papers", rest ]
      elsif asked_before
        [ "We need something more from you", "Not sure what we need? Call our office." ]
      else
        [ "We need papers from you",
          tax_return.documents_enabled ? "Send what you have here, or bring it to our office. When we need a certain paper, its name shows here." : "Bring them to our office, or call us." ]
      end
      Said.new(headline, with_signature(line, tax_return, progress))
    end

    # A stage that asks for papers, once it isn't waiting for any. What came in
    # without being asked for by name may not be all we need.
    def papers_in(state, rest)
      case state
      when :all_received then Said.new("We have your papers", "We’re looking them over. #{rest}", false)
      when :upload_received
        Said.new("We got what you sent", "We’re looking it over. If we need anything else, it will show here. #{rest}", false)
      else Said.new("We don’t need any papers right now", "If that changes, it will show here. #{rest}", false)
      end
    end

    def sign_line
      @can_upload ? "Come by our office to sign, or call us to set a time." : "We’re waiting for the taxpayer to sign."
    end

    def with_signature(line, tax_return, progress)
      return line unless to_sign?(tax_return, progress)

      "#{line} #{@can_upload ? "We also need your signature." : "We’re also waiting for a signature."}"
    end

    def to_sign?(tax_return, progress)
      tax_return.signature_status == "requested" ||
        (progress.stage&.portal_action_kind == "ready_to_sign" && !tax_return.signature_complete?)
    end

    # A return whose filing was rejected isn't ready, whatever stage it is in.
    def to_pick_up?(progress)
      progress.stage&.portal_action_kind == "ready_for_pickup" && !progress.rejected?
    end

    # What a stage that asks for papers is waiting for (TaxReturns::DocumentsIn,
    # which the stage's email follows too); nil on any other stage.
    def papers_state(tax_return, asked)
      stage = stages.find { |item| item.id == tax_return.tax_workflow_stage_id }
      return unless stage&.portal_action_kind == "documents_needed"

      TaxReturns::DocumentsIn.state(tax_return, requests: asked, last_upload_at: last_uploads[tax_return.id])
    end

    # What the firm wrote about the stage. Never the platform's own
    # descriptions, which are written for staff, and never words the headline
    # contradicts: for a filing that was rejected, a paper still needed in a
    # later stage, or something that is already in or already signed.
    def office_words(tax_return, progress, said)
      words = progress.stage&.description
      return if words.blank? || PLATFORM_DESCRIPTIONS.include?(words) || !said.by_stage

      words unless progress.asks_to_sign? && tax_return.signature_complete?
    end

    # "2026 tax return", with its form (or what a letter is about) only when
    # another one has the same title, and what kind it is when that is the same too.
    def title(tax_return)
      plain = plain_title(tax_return)
      alike = title_returns.select { |other| plain_title(other) == plain }
      return plain if alike.size < 2

      name = form_name(tax_return)
      kind = KINDS[tax_return.return_type] if alike.count { |other| form_name(other) == name } > 1
      more = [ name, kind ].compact.join(", ")
      more.present? ? "#{plain} (#{more})" : plain
    end

    def plain_title(tax_return)
      "#{tax_return.tax_year} #{TITLES.fetch(tax_return.return_type, "tax return")}"
    end

    # Nil when staff haven't named it. A letter's name never carries the code an
    # imported one is stored with (TaxReturn#display_form_type).
    def form_name(tax_return)
      name = tax_return.display_form_type
      return if name.blank? || name.in?([ "general", "Letter to read" ])

      tax_return.notice? || name.match?(/\Aform\b/i) ? name : "Form #{name}"
    end

    # Which letter it is, as staff recorded it: what it's about, who sent it
    # and the date on it.
    def letter_about(tax_return)
      return unless tax_return.notice?

      dated = tax_return.letter_printed_on&.strftime("dated %b %-d, %Y")
      [ form_name(tax_return), tax_return.display_agency, dated ].compact.join(" · ").presence
    end

    def title_returns
      @title_returns ||= @visible ? @visible.select(:id, :tax_year, :return_type, :form_type, :letter_subject).to_a : @returns
    end

    def stages
      @stages ||= TaxWorkflowStage.for_organization(@organization_id).active.ordered.to_a
    end

    # { tax_return_id => what was asked for on it, cancelled or not }, still needed first.
    def document_requests
      @document_requests ||= TaxDocumentRequest
        .where(organization_id: @organization_id, tax_return_id: @returns.map(&:id)).ordered.to_a
        .sort_by { |request| [ request.needed? ? 0 : 1, request.id ] }.group_by(&:tax_return_id)
    end

    # { tax_return_id => when the client last sent a file no virus check has refused }
    def last_uploads
      @last_uploads ||= TaxReturnDocument.portal_listed
        .where(organization_id: @organization_id, tax_return_id: @returns.map(&:id), upload_source: "portal")
        .where.not(scan_status: TaxReturns::DocumentsIn::BLOCKED_STATUSES)
        .group(:tax_return_id).maximum(:created_at)
    end

    # The same facts for a return, a request for more time, and a letter from a
    # tax agency, which we answer rather than prepare and file.
    Words = Data.define(:noun, :ready_to_sign, :ready_for_pickup, :on_our_list, :preparing, :finishing, :filed, :accepted,
      :rejected, :finished, :fee_for) do
      def self.for(tax_return)
        return self::LETTER if tax_return.notice?

        noun = tax_return.return_type == "extension" ? "request for more time" : "return"
        new(noun: noun, ready_to_sign: "Your #{noun} is ready to sign", ready_for_pickup: "Your #{noun} is ready to pick up",
          on_our_list: "Your #{noun} is on our list", preparing: "We’re preparing your #{noun}",
          finishing: "We’re finishing your #{noun}", filed: "We filed your #{noun}", accepted: "Your #{noun} was accepted",
          rejected: "We filed your #{noun} and it wasn’t accepted.",
          finished: "Your #{tax_return.tax_year} #{noun} is finished",
          fee_for: tax_return.return_type == "extension" ? "your #{noun}" : "preparing your #{noun}")
      end
    end
    Words::LETTER = Words.new(noun: "letter", ready_to_sign: "The answer to your letter is ready to sign",
      ready_for_pickup: "The answer to your letter is ready to pick up", on_our_list: "Your letter is on our list to answer",
      preparing: "We’re answering your letter", finishing: "We’re finishing the answer to your letter",
      filed: "We sent the answer to your letter", accepted: "The answer to your letter was accepted",
      rejected: "We sent the answer to your letter and it wasn’t accepted.", finished: "We’re finished with your letter",
      fee_for: "answering your letter")
    private_constant :Said
  end
end
