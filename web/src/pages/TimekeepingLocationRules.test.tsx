// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import TimekeepingLocationRules from '@/pages/TimekeepingLocationRules';
import { timekeepingLocationRulesApi, validatePinDraft, type LocationRules, type LocationRulesSite } from '@/services/timekeeping-location-rules';

vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 14 }) }));
vi.mock('@/services/timekeeping-location-rules', async () => {
  const actual = await vi.importActual<typeof import('@/services/timekeeping-location-rules')>('@/services/timekeeping-location-rules');
  return {
    ...actual,
    timekeepingLocationRulesApi: {
      get: vi.fn(),
      getForSupervisor: vi.fn(),
      updatePolicy: vi.fn(),
      updatePin: vi.fn(),
      clearPin: vi.fn(),
      searchPlaces: vi.fn(),
    },
  };
});

function rules(overrides: Partial<LocationRules> = {}): LocationRules {
  return {
    company_id: 14,
    can_manage: true,
    place_search_provider: 'nominatim',
    place_search_available: true,
    radius_bounds: { min_meters: 25, max_meters: 3000 },
    policy: { enforcement: 'off', unavailable_action: 'block', description: 'Off.', updated_at: null, updated_by_name: null },
    worker_notice: 'Your employer checks your location once, when you clock in on your phone.',
    sites: [{ id: 31, name: 'Harbor Yard', code: 'HY', status: 'active', pin: null }],
    ...overrides,
  };
}

const pinned = {
  latitude: 13.4757, longitude: 144.7489, radius_meters: 150, label: 'Hagåtña, Guam', set_at: '2026-12-06T07:00:00Z', set_by_name: 'Rosa Admin',
};

function renderPage() {
  return render(<MemoryRouter><TimekeepingLocationRules /></MemoryRouter>);
}

describe('validatePinDraft', () => {
  it('checks coordinates and converts feet to meters within the bounds', () => {
    const bounds = { min_meters: 25, max_meters: 3000 };
    expect(validatePinDraft({ latitude: '13.47', longitude: '144.75', radius: '500', unit: 'ft' }, bounds).radiusMeters).toBe(152);
    expect(validatePinDraft({ latitude: '91', longitude: '144.75', radius: '150', unit: 'm' }, bounds).latitude).toMatch(/-90 to 90/);
    expect(validatePinDraft({ latitude: '13.47', longitude: 'abc', radius: '150', unit: 'm' }, bounds).longitude).toMatch(/-180 to 180/);
    expect(validatePinDraft({ latitude: '13.47', longitude: '144.75', radius: '10', unit: 'm' }, bounds).radius).toBe('Use a distance from 25 m to 3,000 m.');
    expect(validatePinDraft({ latitude: '13.47', longitude: '144.75', radius: '50', unit: 'ft' }, bounds).radius).toBe('Use a distance from 83 ft to 9,842 ft.');
  });
});

describe('TimekeepingLocationRules', () => {
  beforeEach(() => {
    vi.resetAllMocks();
    document.body.style.overflow = '';
  });
  afterEach(() => {
    cleanup();
    document.body.style.overflow = '';
  });

  it('keeps the rules off until a site is pinned, then pins it prominently from an address search', async () => {
    vi.mocked(timekeepingLocationRulesApi.get).mockResolvedValue(rules());
    vi.mocked(timekeepingLocationRulesApi.searchPlaces).mockResolvedValue({ results: [{ label: 'Hagåtña, Guam', latitude: 13.4757, longitude: 144.7489 }] });
    vi.mocked(timekeepingLocationRulesApi.updatePin).mockResolvedValue({ site: { id: 31, name: 'Harbor Yard', code: 'HY', status: 'active', pin: pinned } });
    renderPage();

    expect(await screen.findByText('No pin, not checked')).toBeTruthy();
    expect(screen.queryByRole('img', { name: 'Map preview for Harbor Yard' })).toBeNull();
    fireEvent.click(screen.getByRole('radio', { name: /Require on site/ }));
    expect(screen.getByText('Pin at least one active site below before turning location rules on.')).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Save policy' }) as HTMLButtonElement).disabled).toBe(true);

    fireEvent.click(screen.getByRole('button', { name: 'Add pin' }));
    // Address search is primary; raw coordinates start collapsed.
    expect(screen.getByLabelText('Search address or place')).toBeTruthy();
    expect(screen.queryByLabelText('Latitude')).toBeNull();
    expect(screen.queryByLabelText('Longitude')).toBeNull();

    fireEvent.change(screen.getByLabelText('Search address or place'), { target: { value: 'Hagatna' } });
    fireEvent.click(screen.getByRole('button', { name: 'Search' }));
    fireEvent.click(await screen.findByRole('button', { name: 'Hagåtña, Guam' }));

    // Selecting a search result shows a concise read-only coordinate summary without forcing raw inputs open.
    expect(screen.getByText(/13\.475700, 144\.748900 · radius 150 m/)).toBeTruthy();
    expect(screen.queryByLabelText('Latitude')).toBeNull();

    fireEvent.change(screen.getByLabelText('Allowed distance from the pin'), { target: { value: '5' } });
    expect(screen.getByText('Use a distance from 25 m to 3,000 m.')).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Save pin' }) as HTMLButtonElement).disabled).toBe(true);
    fireEvent.change(screen.getByLabelText('Allowed distance from the pin'), { target: { value: '150' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save pin' }));

    await waitFor(() => expect(timekeepingLocationRulesApi.updatePin).toHaveBeenCalledWith(31, {
      latitude: '13.475700', longitude: '144.748900', radius_meters: 150, label: 'Hagåtña, Guam',
    }));
    expect(await screen.findByText('Pinned')).toBeTruthy();
    expect(screen.getByRole('img', { name: 'Map preview for Harbor Yard' })).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Save policy' }) as HTMLButtonElement).disabled).toBe(false);
  });

  it('collapses coordinates under Enter coordinates (advanced) by default and auto-expands on validation error or when search is unavailable', async () => {
    vi.mocked(timekeepingLocationRulesApi.get).mockResolvedValue(rules());
    renderPage();

    fireEvent.click(await screen.findByRole('button', { name: 'Add pin' }));
    const toggle = screen.getByRole('button', { name: /Enter coordinates \(advanced\)/i });
    expect(toggle.getAttribute('aria-expanded')).toBe('false');
    expect(screen.queryByLabelText('Latitude')).toBeNull();

    // Submitting with empty coordinates auto-expands the coordinates section so validation errors are never hidden.
    fireEvent.submit(screen.getByLabelText('Place name (optional)').closest('form')!);
    expect(toggle.getAttribute('aria-expanded')).toBe('true');
    expect(screen.getByLabelText('Latitude')).toBeTruthy();
    expect(screen.getByText(/Enter a latitude from -90 to 90/)).toBeTruthy();

    // Entering an invalid latitude keeps the section open even if the user clicks the toggle.
    fireEvent.change(screen.getByLabelText('Latitude'), { target: { value: '95' } });
    fireEvent.click(toggle);
    expect(toggle.getAttribute('aria-expanded')).toBe('true');
    expect(screen.getByLabelText('Latitude')).toBeTruthy();

    // Entering valid coordinates allows collapsing again while keeping a read-only summary visible.
    fireEvent.change(screen.getByLabelText('Latitude'), { target: { value: '13.4757' } });
    fireEvent.change(screen.getByLabelText('Longitude'), { target: { value: '144.7489' } });
    fireEvent.click(toggle);
    expect(toggle.getAttribute('aria-expanded')).toBe('false');
    expect(screen.queryByLabelText('Latitude')).toBeNull();
    expect(screen.getByText(/13\.475700, 144\.748900/)).toBeTruthy();
  });

  it('auto-expands Enter coordinates when place search is unavailable and no pin is set yet', async () => {
    vi.mocked(timekeepingLocationRulesApi.get).mockResolvedValue(rules({ place_search_available: false, place_search_provider: null }));
    renderPage();

    fireEvent.click(await screen.findByRole('button', { name: 'Add pin' }));
    expect(screen.queryByLabelText('Search address or place')).toBeNull();
    expect(screen.getByRole('button', { name: /Enter coordinates \(advanced\)/i }).getAttribute('aria-expanded')).toBe('true');
    expect(screen.getByLabelText('Latitude')).toBeTruthy();
    expect(screen.getByLabelText('Longitude')).toBeTruthy();
  });

  it('opens an accessible Expand map modal, syncs address search and radius updates back to the draft, and closes on Done or Escape', async () => {
    vi.mocked(timekeepingLocationRulesApi.get).mockResolvedValue(rules());
    vi.mocked(timekeepingLocationRulesApi.searchPlaces).mockResolvedValue({
      results: [{ label: 'Tamuning Plaza, Guam', latitude: 13.4888, longitude: 144.7708 }],
    });
    renderPage();

    fireEvent.click(await screen.findByRole('button', { name: 'Add pin' }));
    fireEvent.click(screen.getByRole('button', { name: /Expand map/i }));

    const dialog = await screen.findByRole('dialog');
    expect(dialog.getAttribute('aria-modal')).toBe('true');
    expect(document.body.style.overflow).toBe('hidden');
    expect(within(dialog).getByLabelText('Expanded OpenStreetMap pin picker')).toBeTruthy();

    // Search and pick a place inside the expanded modal.
    fireEvent.change(within(dialog).getByLabelText('Search address or place'), { target: { value: 'Tamuning' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Search' }));
    fireEvent.click(await within(dialog).findByRole('button', { name: 'Tamuning Plaza, Guam' }));

    // Adjust the radius slider inside the expanded modal.
    fireEvent.change(within(dialog).getByLabelText('Allowed distance slider'), { target: { value: '300' } });
    expect(within(dialog).getByText(/13\.488800, 144\.770800 · 300 m/)).toBeTruthy();

    // Close via Done and verify edits persist in the editor draft and body scroll unlocks.
    fireEvent.click(within(dialog).getByRole('button', { name: 'Done' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(document.body.style.overflow).toBe('');
    expect((screen.getByLabelText('Allowed distance from the pin') as HTMLInputElement).value).toBe('300');
    expect((screen.getByLabelText('Place name (optional)') as HTMLInputElement).value).toBe('Tamuning Plaza, Guam');
    expect(screen.getByText(/13\.488800, 144\.770800 · radius 300 m/)).toBeTruthy();

    // Reopen and close with Escape.
    fireEvent.click(screen.getByRole('button', { name: /Expand map/i }));
    expect(await screen.findByRole('dialog')).toBeTruthy();
    expect(document.body.style.overflow).toBe('hidden');
    fireEvent.keyDown(document, { key: 'Escape' });
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(document.body.style.overflow).toBe('');

    // Reopen and close with the Close button.
    fireEvent.click(screen.getByRole('button', { name: /Expand map/i }));
    const reopenedDialog = await screen.findByRole('dialog');
    fireEvent.click(within(reopenedDialog).getByRole('button', { name: 'Close expanded map' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(document.body.style.overflow).toBe('');
  });

  it('shows inline map previews for pinned sites and omits them for unpinned sites', async () => {
    const harbor: LocationRulesSite = { id: 31, name: 'Harbor Yard', code: 'HY', status: 'active', pin: pinned };
    const annex: LocationRulesSite = { id: 32, name: 'Annex', code: 'AX', status: 'active', pin: null };
    vi.mocked(timekeepingLocationRulesApi.get).mockResolvedValue(rules({ sites: [harbor, annex] }));
    renderPage();

    const harborRow = (await screen.findByText('Harbor Yard')).closest('li')!;
    const annexRow = screen.getByText('Annex').closest('li')!;

    expect(within(harborRow).getByRole('img', { name: 'Map preview for Harbor Yard' })).toBeTruthy();
    expect(within(annexRow).queryByRole('img')).toBeNull();

    // Clicking Change pin opens the full editor cleanly and swaps out the small thumbnail.
    fireEvent.click(within(harborRow).getByRole('button', { name: 'Change pin' }));
    expect(within(harborRow).queryByRole('img', { name: 'Map preview for Harbor Yard' })).toBeNull();
    expect(within(harborRow).getByLabelText('OpenStreetMap pin picker')).toBeTruthy();
  });

  it('saves the policy and shows a server refusal', async () => {
    vi.mocked(timekeepingLocationRulesApi.get).mockResolvedValue(rules({ sites: [{ id: 31, name: 'Harbor Yard', code: null, status: 'active', pin: pinned }] }));
    vi.mocked(timekeepingLocationRulesApi.updatePolicy)
      .mockRejectedValueOnce(new ApiError('Refused', 422, undefined, { code: 'site_pin_required', error: 'The server refused: pin a site first.' }))
      .mockResolvedValueOnce({ policy: { enforcement: 'require', unavailable_action: 'flag', description: 'Require.', updated_at: '2026-12-06T07:00:00Z', updated_by_name: 'Rosa Admin' } });
    renderPage();

    fireEvent.click(await screen.findByRole('radio', { name: /Require on site/ }));
    fireEvent.click(screen.getByRole('radio', { name: /Save it and flag it for review/ }));
    expect(screen.getByText(/Workers see:/)).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Save policy' }));
    expect(await screen.findByText('The server refused: pin a site first.')).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: 'Save policy' }));
    expect(await screen.findByText('Policy saved.')).toBeTruthy();
    expect(timekeepingLocationRulesApi.updatePolicy).toHaveBeenLastCalledWith({ enforcement: 'require', unavailable_action: 'flag' });
  });

  it('is read only for a Sign in as session and never offers changes', async () => {
    vi.mocked(timekeepingLocationRulesApi.get).mockResolvedValue(rules({
      can_manage: false,
      policy: { enforcement: 'require', unavailable_action: 'block', description: 'Require.', updated_at: null, updated_by_name: null },
      sites: [{ id: 31, name: 'Harbor Yard', code: null, status: 'active', pin: pinned }],
    }));
    renderPage();

    expect(await screen.findByText('You can view these rules. Exit Sign in as to change them.')).toBeTruthy();
    const pins = screen.getByText('Site pins').closest('div')!.parentElement!;
    expect(within(pins).getByText(/radius 150 m \(492 ft\)/)).toBeTruthy();
    expect(within(pins).getByRole('img', { name: 'Map preview for Harbor Yard' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: /pin|Save/ })).toBeNull();
  });

  it('keeps a pin removed while the policy was saving', async () => {
    const harbor = { id: 31, name: 'Harbor Yard', code: null, status: 'active' as const, pin: pinned };
    vi.mocked(timekeepingLocationRulesApi.get).mockResolvedValue(rules({ sites: [harbor, { id: 32, name: 'Annex', code: null, status: 'active', pin: pinned }] }));
    let finishPolicy: (value: Awaited<ReturnType<typeof timekeepingLocationRulesApi.updatePolicy>>) => void = () => {};
    vi.mocked(timekeepingLocationRulesApi.updatePolicy).mockReturnValue(new Promise((resolve) => { finishPolicy = resolve; }));
    vi.mocked(timekeepingLocationRulesApi.clearPin).mockResolvedValue({ site: { ...harbor, pin: null } });
    renderPage();

    fireEvent.click(await screen.findByRole('radio', { name: /Flag for review/ }));
    fireEvent.click(screen.getByRole('button', { name: 'Save policy' }));
    fireEvent.click(screen.getAllByRole('button', { name: 'Remove pin' })[0]);
    expect(await screen.findByText('No pin, not checked')).toBeTruthy();

    finishPolicy({ policy: { enforcement: 'flag', unavailable_action: 'block', description: 'Flag.', updated_at: '2026-12-06T07:00:00Z', updated_by_name: 'Rosa Admin' } });
    expect(await screen.findByText('Policy saved.')).toBeTruthy();
    // The late policy answer does not bring the removed pin back.
    expect(screen.getByText('No pin, not checked')).toBeTruthy();
    expect(screen.getAllByText('Pinned')).toHaveLength(1);
  });

  it('shows only the newest place search when an older one answers late', async () => {
    vi.mocked(timekeepingLocationRulesApi.get).mockResolvedValue(rules());
    const answers: Array<(value: { results: Array<{ label: string; latitude: number; longitude: number }> }) => void> = [];
    vi.mocked(timekeepingLocationRulesApi.searchPlaces).mockImplementation(() => new Promise((resolve) => { answers.push(resolve); }));
    renderPage();

    fireEvent.click(await screen.findByRole('button', { name: 'Add pin' }));
    const form = screen.getByRole('search');
    fireEvent.change(screen.getByLabelText('Search address or place'), { target: { value: 'Hagatna' } });
    fireEvent.submit(form);
    fireEvent.change(screen.getByLabelText('Search address or place'), { target: { value: 'Tamuning' } });
    fireEvent.submit(form);

    answers[1]({ results: [{ label: 'Tamuning, Guam', latitude: 13.4888, longitude: 144.7708 }] });
    expect(await screen.findByRole('button', { name: 'Tamuning, Guam' })).toBeTruthy();
    answers[0]({ results: [{ label: 'Hagåtña, Guam', latitude: 13.4757, longitude: 144.7489 }] });
    await waitFor(() => expect(screen.queryByRole('button', { name: 'Hagåtña, Guam' })).toBeNull());
    expect(screen.getByRole('button', { name: 'Tamuning, Guam' })).toBeTruthy();
  });

  it('does not overwrite coordinates typed while the location was being read', async () => {
    vi.mocked(timekeepingLocationRulesApi.get).mockResolvedValue(rules());
    let succeed: PositionCallback | null = null;
    Object.defineProperty(navigator, 'geolocation', {
      value: { getCurrentPosition: vi.fn((success: PositionCallback) => { succeed = success; }) },
      configurable: true,
    });
    renderPage();

    fireEvent.click(await screen.findByRole('button', { name: 'Add pin' }));
    fireEvent.click(screen.getByRole('button', { name: /Enter coordinates \(advanced\)/i }));
    fireEvent.click(screen.getByRole('button', { name: /Use my current location/ }));
    fireEvent.change(screen.getByLabelText('Latitude'), { target: { value: '13.5' } });
    act(() => { succeed?.({ coords: { latitude: 13.1, longitude: 144.1, accuracy: 10 } } as GeolocationPosition); });

    expect((screen.getByLabelText('Latitude') as HTMLInputElement).value).toBe('13.5');
    expect((screen.getByLabelText('Longitude') as HTMLInputElement).value).toBe('');
    expect((screen.getByRole('button', { name: /Use my current location/ }) as HTMLButtonElement).disabled).toBe(false);
    Reflect.deleteProperty(navigator, 'geolocation');
  });

  it('shows OpenStreetMap attribution with place results and clears stale results when the query changes', async () => {
    vi.mocked(timekeepingLocationRulesApi.get).mockResolvedValue(rules());
    let finishFirst: (value: { results: Array<{ label: string; latitude: number; longitude: number }> }) => void = () => {};
    vi.mocked(timekeepingLocationRulesApi.searchPlaces).mockReturnValueOnce(new Promise((resolve) => { finishFirst = resolve; }));
    renderPage();

    fireEvent.click(await screen.findByRole('button', { name: 'Add pin' }));
    const queryInput = screen.getByLabelText('Search address or place');
    fireEvent.change(queryInput, { target: { value: 'Hagatna' } });
    fireEvent.submit(screen.getByRole('search'));

    // Changing the query invalidates the in-flight search before it answers.
    fireEvent.change(queryInput, { target: { value: 'Tamuning' } });
    await act(async () => {
      finishFirst({ results: [{ label: 'Hagåtña, Guam', latitude: 13.4757, longitude: 144.7489 }] });
    });
    expect(screen.queryByRole('button', { name: 'Hagåtña, Guam' })).toBeNull();

    vi.mocked(timekeepingLocationRulesApi.searchPlaces).mockResolvedValueOnce({
      results: [{ label: 'Tamuning, Guam', latitude: 13.4888, longitude: 144.7708 }],
    });
    fireEvent.submit(screen.getByRole('search'));
    expect(await screen.findByRole('button', { name: 'Tamuning, Guam' })).toBeTruthy();
    const attribution = screen.getAllByRole('link', { name: 'OpenStreetMap contributors' })
      .find((link) => link.getAttribute('href') === 'https://www.openstreetmap.org/copyright');
    expect(attribution).toBeTruthy();
    expect(attribution?.getAttribute('href')).toBe('https://www.openstreetmap.org/copyright');

    // Editing the query again clears the previous results list.
    fireEvent.change(queryInput, { target: { value: 'Dededo' } });
    expect(screen.queryByRole('button', { name: 'Tamuning, Guam' })).toBeNull();
  });

  it('directs an empty place search to the map pin or collapsed coordinates disclosure', async () => {
    vi.mocked(timekeepingLocationRulesApi.get).mockResolvedValue(rules());
    vi.mocked(timekeepingLocationRulesApi.searchPlaces).mockResolvedValue({ results: [] });
    renderPage();

    fireEvent.click(await screen.findByRole('button', { name: 'Add pin' }));
    fireEvent.change(screen.getByLabelText('Search address or place'), { target: { value: 'Unmatched place' } });
    fireEvent.submit(screen.getByRole('search'));

    expect(await screen.findByText(/No places matched.*drag the pin on the map.*Enter coordinates \(advanced\)/i)).toBeTruthy();
    expect(screen.getByLabelText('OpenStreetMap pin picker')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: /Enter coordinates \(advanced\)/i }));
    expect(screen.getByLabelText('Latitude')).toBeTruthy();
    expect(screen.getByLabelText('Longitude')).toBeTruthy();
  });

  it('disables policy inputs while saving and pin draft inputs while a pin save is pending', async () => {
    const harbor = { id: 31, name: 'Harbor Yard', code: null, status: 'active' as const, pin: pinned };
    vi.mocked(timekeepingLocationRulesApi.get).mockResolvedValue(rules({ sites: [harbor] }));
    let finishPolicy: (value: Awaited<ReturnType<typeof timekeepingLocationRulesApi.updatePolicy>>) => void = () => {};
    let finishPin: (value: Awaited<ReturnType<typeof timekeepingLocationRulesApi.updatePin>>) => void = () => {};
    vi.mocked(timekeepingLocationRulesApi.updatePolicy).mockReturnValue(new Promise((resolve) => { finishPolicy = resolve; }));
    vi.mocked(timekeepingLocationRulesApi.updatePin).mockReturnValue(new Promise((resolve) => { finishPin = resolve; }));
    renderPage();

    fireEvent.click(await screen.findByRole('radio', { name: /Flag for review/ }));
    fireEvent.click(screen.getByRole('button', { name: 'Save policy' }));
    expect((screen.getByRole('radio', { name: /Require on site/ }) as HTMLInputElement).disabled).toBe(true);
    await act(async () => {
      finishPolicy({ policy: { enforcement: 'flag', unavailable_action: 'block', description: 'Flag.', updated_at: '2026-12-06T07:00:00Z', updated_by_name: 'Rosa Admin' } });
    });
    expect(await screen.findByText('Policy saved.')).toBeTruthy();
    expect((screen.getByRole('radio', { name: /Require on site/ }) as HTMLInputElement).disabled).toBe(false);

    fireEvent.click(screen.getByRole('button', { name: 'Change pin' }));
    fireEvent.click(screen.getByRole('button', { name: /Enter coordinates \(advanced\)/i }));
    fireEvent.click(screen.getByRole('button', { name: 'Save pin' }));
    expect((screen.getByLabelText('Latitude') as HTMLInputElement).disabled).toBe(true);
    expect((screen.getByLabelText('Longitude') as HTMLInputElement).disabled).toBe(true);
    expect((screen.getByLabelText('Search address or place') as HTMLInputElement).disabled).toBe(true);
    expect((screen.getByRole('button', { name: /Use my current location/ }) as HTMLButtonElement).disabled).toBe(true);
    await act(async () => { finishPin({ site: harbor }); });
    expect(await screen.findByRole('button', { name: 'Change pin' })).toBeTruthy();
  });

  it('disables overlapping actions only on the site being removed and keeps another editor session open when an earlier save finishes', async () => {
    const harbor: LocationRulesSite = { id: 31, name: 'Harbor Yard', code: null, status: 'active', pin: pinned };
    const annex: LocationRulesSite = { id: 32, name: 'Annex', code: null, status: 'active', pin: pinned };
    vi.mocked(timekeepingLocationRulesApi.get).mockResolvedValue(rules({ sites: [harbor, annex] }));
    let finishRemove: (value: { site: LocationRulesSite }) => void = () => {};
    let finishSaveHarbor: (value: { site: LocationRulesSite }) => void = () => {};
    vi.mocked(timekeepingLocationRulesApi.clearPin).mockReturnValue(new Promise((resolve) => { finishRemove = resolve; }));
    vi.mocked(timekeepingLocationRulesApi.updatePin).mockReturnValue(new Promise((resolve) => { finishSaveHarbor = resolve; }));
    renderPage();

    const harborRow = (await screen.findByText('Harbor Yard')).closest('li')!;
    const annexRow = screen.getByText('Annex').closest('li')!;

    // Removing Harbor's pin disables Harbor's Change & Remove buttons without blocking Annex.
    fireEvent.click(within(harborRow).getByRole('button', { name: 'Remove pin' }));
    expect((within(harborRow).getByRole('button', { name: 'Change pin' }) as HTMLButtonElement).disabled).toBe(true);
    expect((within(harborRow).getByRole('button', { name: /Removing/ }) as HTMLButtonElement).disabled).toBe(true);
    expect((within(annexRow).getByRole('button', { name: 'Change pin' }) as HTMLButtonElement).disabled).toBe(false);
    expect((within(annexRow).getByRole('button', { name: 'Remove pin' }) as HTMLButtonElement).disabled).toBe(false);

    await act(async () => { finishRemove({ site: { ...harbor, pin: null } }); });
    expect(await within(harborRow).findByText('No pin, not checked')).toBeTruthy();

    // Start saving Harbor, then switch to editing Annex while Harbor's save is still in-flight.
    fireEvent.click(within(harborRow).getByRole('button', { name: 'Add pin' }));
    fireEvent.click(within(harborRow).getByRole('button', { name: /Enter coordinates \(advanced\)/i }));
    fireEvent.change(within(harborRow).getByLabelText('Latitude'), { target: { value: '13.4757' } });
    fireEvent.change(within(harborRow).getByLabelText('Longitude'), { target: { value: '144.7489' } });
    fireEvent.click(within(harborRow).getByRole('button', { name: 'Save pin' }));

    fireEvent.click(within(annexRow).getByRole('button', { name: 'Change pin' }));
    expect(within(annexRow).getByRole('button', { name: 'Save pin' })).toBeTruthy();
    // Harbor's button remains disabled while its save is still pending in the background.
    expect((within(harborRow).getByRole('button', { name: /Saving/ }) as HTMLButtonElement).disabled).toBe(true);

    // When Harbor's save finishes, Harbor updates to Pinned and Annex's open editor stays open!
    await act(async () => { finishSaveHarbor({ site: harbor }); });
    expect(await within(harborRow).findByText('Pinned')).toBeTruthy();
    expect(within(annexRow).getByRole('button', { name: 'Save pin' })).toBeTruthy();
  });
});
