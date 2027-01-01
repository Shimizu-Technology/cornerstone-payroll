// @vitest-environment jsdom

import { describe, expect, it } from 'vitest';
import { BOARD_SHAPE, startingLane } from './useReturnsBoard';
import type { TaxBoardCard, TaxBoardLane, TaxReturnsBoardData } from '@/services/tax-practice';

const card = (id: number, text = 'Prepare the return', extra: Partial<TaxBoardCard> = {}) => ({
  id, client_display_name: `Client ${id}`, next_step: { key: 'prepare', waiting_on: 'us', text, detail: text }, new_paper: false, days_in_stage: 3, ...extra,
}) as TaxBoardCard;
const lane = (stageId: number | null, returns: TaxBoardCard[], extra: Partial<TaxBoardLane> = {}): TaxBoardLane => ({
  stage_id: stageId, name: `Stage ${stageId}`, color: null, is_active: true, total: returns.length, waiting_on_me: 0, returns, ...extra,
});
const board = (...lanes: TaxBoardLane[]) => ({ lanes, total: 0, perLane: 20, maxPerLane: 500 }) as TaxReturnsBoardData;
const ids = (data: TaxReturnsBoardData) => data.lanes.map((entry) => entry.returns.map((item) => item.id));

describe('the lane a phone opens on', () => {
  it('is the one with most of this person’s own work, then the first with any return, then the first', () => {
    expect(startingLane([lane(1, [card(1)]), lane(2, [], { waiting_on_me: 2 }), lane(3, [], { waiting_on_me: 5 })])?.stage_id).toBe(3);
    expect(startingLane([lane(1, []), lane(2, [card(1)]), lane(3, [card(2)])])?.stage_id).toBe(2);
    expect(startingLane([lane(1, []), lane(2, [])])?.stage_id).toBe(1);
    expect(startingLane([])).toBeUndefined();
  });
});

describe('a newer Board while this one is in use', () => {
  it('changes cards where they stand when nothing has to move', () => {
    const { page, waiting } = BOARD_SHAPE.updateInPlace(board(lane(1, [card(1), card(2)])), board(lane(1, [card(1), card(2, 'File it')], { total: 40 })));
    expect(waiting).toBe(false);
    expect(page.lanes[0].returns[1].next_step?.text).toBe('File it');
    expect(page.lanes[0].total).toBe(40);
  });

  it('keeps every card, lane and count where it is when something has to move, and says so', () => {
    const current = board(lane(1, [card(1), card(2)]), lane(2, [card(3)]));
    const next = board(lane(1, [card(2)]), lane(2, [card(1, 'File it', { new_paper: true }), card(3)]), lane(9, []));
    const { page, waiting } = BOARD_SHAPE.updateInPlace(current, next);
    expect(waiting).toBe(true);
    expect(ids(page)).toEqual([[1, 2], [3]]);
    expect(page.lanes.map((entry) => entry.total)).toEqual([2, 1]);
    expect(page.lanes[0].returns[0]).toMatchObject({ new_paper: true, next_step: { text: 'File it' } });
  });

  it('leaves the card whose status is being picked exactly as it is', () => {
    const { page, waiting } = BOARD_SHAPE.updateInPlace(board(lane(1, [card(1), card(2)])), board(lane(1, [card(1, 'File it'), card(2, 'File it')])), 1);
    expect(waiting).toBe(true);
    expect(page.lanes[0].returns.map((item) => item.next_step?.text)).toEqual(['Prepare the return', 'File it']);
  });
});
