# frozen_string_literal: true

module TaxReturns
  # The Returns list as a board (p2.86b): the returns a filter finds, in one
  # lane for each of the firm's open stages, in the firm's own order.
  #
  # - A finished stage has no lane: those returns are on the list.
  # - Returns with no stage yet come first, in a lane of their own, and a stage
  #   that was turned off keeps its lane, each only while it has any.
  # - Inside a lane: new papers, then late ones, then this person's, then the
  #   earliest due date, with no date last.
  #
  # Each lane has its true total and only its first returns. One query ranks
  # and counts every lane, so the number of queries never depends on how many
  # lanes or returns there are.
  class Board
    PER_LANE = 20
    MAX_PER_LANE = 500
    # When Payroll didn't make the return, it can't say when it entered its stage.
    IMPORTED = %w[legacy_import spreadsheet_import].freeze

    # stage: nil for returns with no stage. own: how many wait on this person.
    Lane = Data.define(:stage, :total, :own, :cards)
    # days_in_stage: whole days in Guam, nil when nobody recorded it.
    Card = Data.define(:tax_return, :new_paper, :days_in_stage)

    # load_rows: turns a scope into returns with their bill, client, stage and
    # people (TaxReturnRows).
    def initialize(query:, load_rows:)
      @query = query
      @load_rows = load_rows
    end

    # scope: open returns, already filtered. show: { stage ID or nil => how
    # many }, for lanes somebody asked more of. lanes: only these stage IDs.
    # first: the return somebody just moved, kept at the top of its new lane so
    # they can see where it went.
    def call(scope, show: {}, lanes: nil, first: nil)
      scope = scope.where(tax_workflow_stage_id: lanes) if lanes
      @new_papers = NewPapers.return_ids(query.organization)
      ranked = ranked(scope, show, first)
      cards = cards(ranked.map(&:first))
      by_lane = ranked.group_by { |_id, stage_id| stage_id }
      stages.filter_map do |stage|
        rows = by_lane.fetch(stage&.id, [])
        _id, _stage_id, total, own = rows.first
        # Somebody can move a return between the two reads. It isn't in this lane any more.
        here = rows.filter_map { |id,| cards[id] }.select { |card| card.tax_return.tax_workflow_stage_id == stage&.id }
        total = total.to_i - (rows.size - here.size)
        next if lanes&.exclude?(stage&.id) || (total.zero? && !stage&.is_active)

        Lane.new(stage: stage, total: total, own: [ own.to_i, total ].min, cards: here)
      end
    end

    private

    attr_reader :query

    def stages
      [ nil, *query.stages.reject(&:is_terminal).sort_by { |stage| [ stage.position, stage.id ] } ]
    end

    # [ return ID, stage ID, lane total, own in the lane ] in the order shown.
    def ranked(scope, show, first)
      lane = "PARTITION BY tax_returns.tax_workflow_stage_id"
      inner = scope.unscope(:order).select(
        "tax_returns.id AS return_id, tax_returns.tax_workflow_stage_id AS stage_id",
        "ROW_NUMBER() OVER (#{lane} ORDER BY #{order(first)}) AS place",
        "COUNT(*) OVER (#{lane}) AS lane_total",
        "COUNT(*) FILTER (WHERE #{query.condition(:waiting_on_me)}) OVER (#{lane}) AS lane_own"
      )
      TaxReturn.from("(#{inner.to_sql}) ranked").where("ranked.place <= #{limit(show)}").order(Arel.sql("ranked.stage_id, ranked.place"))
        .pluck(Arel.sql("ranked.return_id"), Arel.sql("ranked.stage_id"), Arel.sql("ranked.lane_total"), Arel.sql("ranked.lane_own"))
    end

    def order(first)
      [
        ("(tax_returns.id = #{Integer(first)}) DESC" if first),
        ("(tax_returns.id IN (#{@new_papers.map { |id| Integer(id) }.join(', ')})) DESC" if @new_papers.any?),
        # NULL (no due date, nobody assigned) is a no, not a place of its own below one.
        "COALESCE((#{query.condition(:late)}), FALSE) DESC", "COALESCE((#{query.condition(:mine)}), FALSE) DESC",
        "tax_returns.due_on ASC NULLS LAST", "tax_returns.id ASC"
      ].compact.join(", ")
    end

    # IDs and sizes are integers, so they're safe to inline.
    def limit(show)
      cases = show.map do |stage_id, size|
        "WHEN ranked.stage_id #{stage_id ? "= #{Integer(stage_id)}" : 'IS NULL'} THEN #{Integer(size).clamp(1, MAX_PER_LANE)}"
      end
      cases.empty? ? PER_LANE.to_s : "CASE #{cases.join(' ')} ELSE #{PER_LANE} END"
    end

    def cards(ids)
      returns = @load_rows.call(query.base.where(id: ids))
      moved = TaxReturnWorkflowEvent.for_organization(query.organization)
        .where(event_type: "status_changed", tax_return_id: returns.reject(&:stage_changed_at).map(&:id))
        .group(:tax_return_id).maximum(:occurred_at)
      returns.to_h do |tax_return|
        since = tax_return.stage_changed_at || moved[tax_return.id] || (tax_return.created_at if IMPORTED.exclude?(tax_return.source))
        days = (query.today - since.in_time_zone(TaxReturnListQuery::TIME_ZONE).to_date).to_i if since
        [ tax_return.id, Card.new(tax_return: tax_return, new_paper: @new_papers.include?(tax_return.id), days_in_stage: days&.clamp(0..)) ]
      end
    end
  end
end
