// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { StrictMode } from "react";
import { MemoryRouter, Route, RouterProvider, Routes, createMemoryRouter, useLocation, useNavigate } from "react-router";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { PriorProviderHistory, UNSAVED_HISTORY_MESSAGE } from "./PriorProviderHistory";
import { ApiError } from "@/services/api";
import {
  amountLabels,
  priorProviderHistoryApi,
  type AmountKey,
  type HistoryCheck,
  type HistoryDraft,
  type HistoryOnboarding,
  type HistoryPage,
} from "@/services/priorProviderHistory";

const context = vi.hoisted(() => ({ companyId: 10, realGuard: false }));
// A stand-in that shows the guard's inputs; tests that exercise the real route blocker opt in.
vi.mock("@/components/routing/UnsavedPayrollChangesGuard", async (importOriginal) => {
  const actual = await importOriginal<typeof import("@/components/routing/UnsavedPayrollChangesGuard")>();
  return {
    UnsavedPayrollChangesGuard: (props: { dirty: boolean; message?: string; blockSearchChanges?: boolean }) => (context.realGuard
      ? <actual.UnsavedPayrollChangesGuard {...props} />
      : <span data-testid="leave-guard" data-dirty={String(props.dirty)} data-message={props.message} data-block-search={String(props.blockSearchChanges)} />),
  };
});
vi.mock("@/contexts/AuthContext", () => ({ useAuth: () => ({ user: { id: 1 } }) }));
vi.mock("@/contexts/CompanyContext", () => ({
  useCompany: () => ({ activeCompanyId: context.companyId, activeCompany: { id: context.companyId, name: "Kasperbauer-shaped fixture" } }),
}));

function check(employeeId: number, name: string, gross: string): HistoryCheck {
  const zero = Object.fromEntries(Object.keys(amountLabels).map((key) => [key, "0.0"])) as Record<AmountKey, string>;
  const ss = (Number(gross) * 0.062).toFixed(2);
  const medicare = (Number(gross) * 0.0145).toFixed(2);
  const tax = "100.0";
  const net = (Number(gross) - Number(ss) - Number(medicare) - 100).toFixed(2);
  return {
    ...zero,
    gross_pay: gross,
    federal_income_tax: tax,
    social_security_tax: ss,
    medicare_tax: medicare,
    employer_social_security_tax: ss,
    employer_medicare_tax: medicare,
    net_pay: net,
    fit_taxable_wages: gross,
    social_security_taxable_wages: gross,
    medicare_taxable_wages: gross,
    employee_id: employeeId,
    source_employee_name: name,
    earnings_breakdown: [{ label: "Earnings (verify source classification)", amount: gross }],
    pretax_deduction_breakdown: [],
    after_tax_deduction_breakdown: [],
    employer_contribution_breakdown: [],
  };
}

function page(canManage = true): HistoryPage {
  const candidate = (id: number, start: string, end: string) => ({
    key: `run-${id}`,
    run_id: id,
    source_digest: `digest-${id}`,
    start_date: start,
    end_date: end,
    pay_date: end,
    paychecks: [check(1, "Ana Cruz", "1500.0"), check(2, "Ben Diaz", "1400.0")],
    source_reference: "",
    register_totals: {},
    calculated_totals: { gross_pay: "2900.0" },
  });
  return {
    company_id: context.companyId,
    enabled: false,
    can_manage: canManage,
    eligible_run_count: 2,
    candidates_overflow: false,
    employees: [
      { id: 1, name: "Ana Cruz", ssn_last_four: "1111" },
      { id: 2, name: "Ben Diaz", ssn_last_four: "2222" },
    ],
    draft: null,
    onboardings: [],
    candidates: [candidate(1, "2026-09-24", "2026-10-07"), candidate(2, "2026-10-08", "2026-10-28")],
  };
}

function onboarding(status: "converted" | "active" = "converted"): HistoryOnboarding {
  return {
    id: 7,
    status,
    provider_name: "Prior Payroll Inc.",
    tax_year: 2026,
    takeover_on: "2026-11-01",
    converted_at: "",
    activated_at: null,
    reversed_at: null,
    reversal_reason: null,
    batch_id: 1,
    periods: [{ id: 1, pay_date: "2026-10-28", start_date: "2026-10-08", end_date: "2026-10-28", paycheck_count: 2, totals: { gross_pay: "2900", net_pay: "2478.15" } }],
    totals: { gross_pay: "2900", net_pay: "2478.15" },
    source_run_ids: [2],
    can_reverse: true,
    // The fixture's November 1 takeover is mid-quarter, as the API reports it.
    mid_quarter_takeover: true,
    takeover_quarter: 4,
    employee_balances: [],
    employee_totals: [
      { employee_id: 1, paycheck_count: 1, gross_pay: "1500", net_pay: "1285.25", federal_income_tax: "100", social_security_taxable_wages: "1500", social_security_taxable_tips: "0", medicare_taxable_wages: "1500" },
    ],
    source_files: [{ id: 3, original_filename: "register.pdf", sha256: "x", byte_size: 10, verification_status: "verified" }],
    filing_responsibilities: [],
  };
}

function recordablePage(): HistoryPage {
  const data = page();
  data.draft = {
    payload: {
      tax_year: 2026,
      takeover_on: "2026-11-01",
      provider_name: "Prior Payroll Inc.",
      complete_history_confirmed: true,
      same_employer_confirmed: true,
      identities: { 1: { source_name: "Ana Cruz", ssn_last4: "1111" }, 2: { source_name: "Ben Diaz", ssn_last4: "2222" } },
      periods: data.candidates.map((period) => ({ ...period, source_reference: "Register", register_totals: {
        gross_pay: "2900.00", federal_income_tax: "200.00", social_security_tax: "179.80", medicare_tax: "42.05", deductions: "0.00", net_pay: "2478.15", employer_taxes: "221.85", employer_contributions: "0.00",
      } })),
    },
    step: 3,
    tax_year: 2026,
    lock_version: 4,
    updated_at: "2026-11-02T01:00:00Z",
    updated_by_name: "Alex Example",
  };
  return data;
}

async function openRecordDialog() {
  fireEvent.change(screen.getByLabelText(/Attach the provider’s paid registers/), { target: { files: [new File(["x"], "register.pdf")] } });
  fireEvent.click(screen.getByRole("button", { name: "Check everything" }));
  await screen.findByText(/Everything checks out/);
  fireEvent.click(screen.getByRole("button", { name: "Record history…" }));
  return screen.findByRole("dialog");
}

/** A saved draft on Match registers with nothing matched or referenced yet. */
function registersPage(edit: (periods: HistoryPage["candidates"]) => void = () => undefined): HistoryPage {
  const data = page();
  const periods = data.candidates.map((period) => ({ ...period, paychecks: period.paychecks.map((row) => ({ ...row })) }));
  periods[0].paychecks[0].provider_payment_reference = "000123";
  edit(periods);
  data.draft = {
    payload: {
      tax_year: 2026,
      takeover_on: "2026-11-01",
      provider_name: "Prior Payroll Inc.",
      complete_history_confirmed: false,
      same_employer_confirmed: false,
      identities: { 1: { source_name: "Ana Cruz", ssn_last4: "1111" }, 2: { source_name: "Ben Diaz", ssn_last4: "2222" } },
      periods,
    },
    step: 2,
    tax_year: 2026,
    lock_version: 4,
    updated_at: "2026-11-02T01:00:00Z",
    updated_by_name: "Alex Example",
  };
  return data;
}

function open() {
  return render(
    <MemoryRouter>
      <PriorProviderHistory />
    </MemoryRouter>
  );
}

beforeEach(() => {
  sessionStorage.clear();
  context.companyId = 10;
  context.realGuard = false;
  vi.spyOn(priorProviderHistoryApi, "get").mockResolvedValue(page());
  vi.spyOn(priorProviderHistoryApi, "saveDraft").mockImplementation(async (payload, step, lockVersion) => ({
    draft: { payload, step, tax_year: payload.tax_year, lock_version: (lockVersion ?? -1) + 1, updated_at: "2026-11-02T02:00:00Z", updated_by_name: "Jordan Example" },
  }));
});
afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
  vi.useRealTimers();
});

describe("Prior-provider history", () => {
  it("ignores a late initial load after the current load has opened an editable draft", async () => {
    let finishFirst!: (value: HistoryPage) => void;
    vi.mocked(priorProviderHistoryApi.get).mockImplementationOnce(() => new Promise(resolve => { finishFirst = resolve; })).mockResolvedValue(page());
    render(<StrictMode><MemoryRouter><PriorProviderHistory /></MemoryRouter></StrictMode>);
    await screen.findByText(/2 pay dates · 4 paychecks/);
    fireEvent.change(screen.getByLabelText("Previous payroll provider"), { target: { value: "Already entered provider" } });
    await act(async () => finishFirst(page()));
    expect((screen.getByLabelText("Previous payroll provider") as HTMLInputElement).value).toBe("Already entered provider");
  });

  it("keeps old check references visible, optional, and in the shared draft", async () => {
    open();
    await screen.findByText(/2 pay dates · 4 paychecks/);
    fireEvent.click(screen.getByRole("button", { name: /Match registers/ }));
    const input = screen.getByLabelText("Check # / payment reference — Ana Cruz");
    expect(screen.queryByLabelText("Provider check or deposit number (optional)")).toBeNull();
    fireEvent.change(input, { target: { value: "00707" } });
    fireEvent.click(screen.getByRole("button", { name: "Save progress" }));
    await waitFor(() => expect(priorProviderHistoryApi.saveDraft).toHaveBeenCalledWith(expect.objectContaining({ periods: expect.arrayContaining([expect.objectContaining({ paychecks: expect.arrayContaining([expect.objectContaining({ provider_payment_reference: "00707" })]) })]) }), 2, undefined, undefined));
  });

  it("shows saved references, check settings and document fixes after turning on YTD", async () => {
    const record = { ...onboarding("active"), periods: onboarding("active").periods.map(period => ({ ...period, pay_date: "2026-11-04" })), payment_references: [{ employee_id: 1, pay_date: "2026-10-28", reference: "00707" }, { employee_id: 2, pay_date: "2026-10-28", reference: "DD-99999" }] };
    vi.mocked(priorProviderHistoryApi.get).mockResolvedValue({ ...page(), candidates: [], onboardings: [record], readiness_gaps: [{ employee_id: 1, employee_name: "Ana Cruz", label: "Signed withholding election", status: "missing" }] });
    open();
    await screen.findByText("00707");
    expect(screen.getByRole("link", { name: /Set the next live check number/ }).getAttribute("href")).toBe("/check-settings?company_id=10&suggested_next=708#next-check-number");
    expect(screen.getByRole("link", { name: "Create the first live pay period" }).getAttribute("href")).toBe("/companies/10/pay-runs?new_after=2026-10-28");
    expect(screen.getByRole("link", { name: /Ana Cruz: Signed withholding election/ }).getAttribute("href"))
      .toBe("/companies/10/employees/1/documents?return_to=%2Fcompanies%2F10%2Fprior-provider-history");
  });

  it("prefills every saved run and the takeover date, and lists what’s left", async () => {
    open();
    await screen.findByText(/2 pay dates · 4 paychecks/);
    const takeover = screen.getByLabelText("Cornerstone takes over on") as HTMLInputElement;
    expect(takeover.value).toBe("2026-10-29");
    expect(screen.getByText(/Suggested: the day after the last pay date/)).toBeTruthy();
    fireEvent.change(takeover, { target: { value: "2026-11-01" } });
    expect(screen.queryByText(/Suggested: the day after the last pay date/)).toBeNull();
    const left = screen.getByRole("complementary", { name: "What’s left" });
    expect(within(left).getByText("Enter the previous provider’s name")).toBeTruthy();
    expect(within(left).getByText("Confirm 2 employees against the register")).toBeTruthy();
    expect(within(left).getByText("Check 2 of 2 pay dates against the register")).toBeTruthy();
    fireEvent.click(within(left).getByText("Confirm 2 employees against the register"));
    fireEvent.click(screen.getAllByLabelText("Matches the register")[0]);
    expect(within(left).getByText("Confirm 1 employee against the register")).toBeTruthy();
  });

  it("shows paycheck and register differences next to the field, then marks a pay date as matching", async () => {
    open();
    await screen.findByText(/2 pay dates · 4 paychecks/);
    fireEvent.click(screen.getByRole("button", { name: /Match registers/ }));
    fireEvent.change(screen.getAllByLabelText("Gross")[0], { target: { value: "1510.00" } });
    expect(screen.getByText("Gross − taxes − deductions is $1,295.25; net differs by −$10.00")).toBeTruthy();
    fireEvent.change(screen.getAllByLabelText("Gross")[0], { target: { value: "1500.00" } });
    fireEvent.click(screen.getByRole("button", { name: "Totals are different" }));
    fireEvent.change(screen.getByLabelText("Gross pay"), { target: { value: "2950.00" } });
    expect(screen.getByText("Paychecks total $2,900.00 (−$50.00)")).toBeTruthy();
    fireEvent.change(screen.getByLabelText("Gross pay"), { target: { value: "2900.00" } });
    fireEvent.change(screen.getByLabelText("Where this is on the register"), { target: { value: "Register page 1" } });
    fireEvent.click(screen.getByRole("button", { name: "Matches the register" }));
    expect(screen.getByText("1 of 2 pay dates match")).toBeTruthy();
    expect(screen.getAllByText("Matches").length).toBe(1);
  });

  it("records through a summary dialog with a checkbox instead of a typed phrase", async () => {
    const data = recordablePage();
    vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(data);
    vi.spyOn(priorProviderHistoryApi, "preview").mockResolvedValue({ ready: true, errors: [], digest: "d", totals: { gross_pay: "5800" } });
    const convert = vi.spyOn(priorProviderHistoryApi, "convert").mockResolvedValue({ onboarding: onboarding() });
    open();
    await screen.findByText(/Saved .* by Alex Example/);
    expect(screen.getByRole("heading", { name: "4. Record" })).toBeTruthy();
    const dialog = await openRecordDialog();
    expect(within(dialog).getByText(/2 pay dates .* 4 paychecks · \$5,800.00 gross/)).toBeTruthy();
    expect(within(dialog).getByRole("rowheader", { name: "Ana Cruz" })).toBeTruthy();
    expect(within(dialog).getAllByText("$3,000.00").length).toBe(3);
    const record = within(dialog).getByRole("button", { name: "Record history" }) as HTMLButtonElement;
    expect(record.disabled).toBe(true);
    fireEvent.click(within(dialog).getByLabelText(/I checked these amounts/));
    vi.mocked(priorProviderHistoryApi.get).mockResolvedValue({ ...page(), candidates: [], onboardings: [onboarding()] });
    fireEvent.click(record);
    await screen.findByText(/History recorded/);
    expect(convert).toHaveBeenCalledWith(expect.objectContaining({ provider_name: "Prior Payroll Inc." }), "d", expect.any(String), expect.any(Array), "RECORD ALREADY PAID HISTORY", 2026);
  });

  it("waits for an in-flight year-changing draft save and records using the returned draft year", async () => {
    const data = recordablePage();
    data.draft!.tax_year = 2025;
    vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(data);
    vi.spyOn(priorProviderHistoryApi, "preview").mockResolvedValue({ ready: true, errors: [], digest: "d", totals: { gross_pay: "5800" } });
    const convert = vi.spyOn(priorProviderHistoryApi, "convert").mockResolvedValue({ onboarding: onboarding() });

    let finishSave!: (value: { draft: NonNullable<HistoryPage["draft"]> }) => void;
    vi.mocked(priorProviderHistoryApi.saveDraft).mockImplementationOnce(
      () => new Promise((resolve) => { finishSave = resolve; }),
    );

    open();
    await screen.findByText(/Saved .* by Alex Example/);

    // Mark dirty via a confirmation checkbox, then start a year-changing save
    // (2025 -> 2026) that stays in flight while confirming Record.
    const boxes = screen.getAllByRole("checkbox");
    fireEvent.click(boxes[0]);
    fireEvent.click(boxes[0]);
    fireEvent.click(screen.getByRole("button", { name: "Save progress" }));
    expect(priorProviderHistoryApi.saveDraft).toHaveBeenCalledWith(expect.objectContaining({ tax_year: 2026 }), 3, 4, 2025);

    const dialog = await openRecordDialog();
    fireEvent.click(within(dialog).getByLabelText(/I checked these amounts/));

    vi.mocked(priorProviderHistoryApi.get).mockResolvedValue({ ...page(), candidates: [], onboardings: [onboarding()] });
    fireEvent.click(within(dialog).getByRole("button", { name: "Record history" }));
    await act(async () => {});
    expect(convert).not.toHaveBeenCalled();

    await act(async () => {
      finishSave({
        draft: {
          ...data.draft!,
          tax_year: 2026,
          lock_version: 5,
          updated_at: "2026-11-02T03:00:00Z",
          updated_by_name: "Jordan Example",
        },
      });
    });

    await screen.findByText(/History recorded/);
    expect(convert).toHaveBeenCalledWith(expect.objectContaining({ provider_name: "Prior Payroll Inc." }), "d", expect.any(String), expect.any(Array), "RECORD ALREADY PAID HISTORY", 2026);
  });

  it("keeps the request key across a lost response but never reports an undone recording as recorded", async () => {
    vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(recordablePage());
    vi.spyOn(priorProviderHistoryApi, "preview").mockResolvedValue({ ready: true, errors: [], digest: "d", totals: { gross_pay: "5800" } });
    const undone = "This history was recorded and then undone. Preview it again to record it as a new request";
    const convert = vi.spyOn(priorProviderHistoryApi, "convert")
      .mockRejectedValueOnce(new TypeError("Failed to fetch"))
      .mockRejectedValueOnce(new ApiError(undone, 422))
      .mockResolvedValueOnce({ onboarding: { ...onboarding(), status: "reversed" } });
    open();
    await screen.findByText(/Saved .* by Alex Example/);
    const dialog = await openRecordDialog();
    fireEvent.click(within(dialog).getByLabelText(/I checked these amounts/));
    const record = within(dialog).getByRole("button", { name: "Record history" });
    fireEvent.click(record);
    await screen.findByText("Failed to fetch");
    fireEvent.click(record);
    await screen.findByText(undone);
    fireEvent.click(record);
    await screen.findByText(/recorded and then undone\. Preview it again/);
    expect(screen.queryByText(/History recorded/)).toBeNull();
    const keys = convert.mock.calls.map((call) => call[2]);
    // The retry after a lost response reuses its key; after the rejection a new key is used.
    expect(keys[1]).toBe(keys[0]);
    expect(keys[2]).not.toBe(keys[1]);
  });

  it("forgets stored request keys after an undo so recording again starts a new request", async () => {
    sessionStorage.setItem("prior-provider-history:1:10:request:d", "stale-key-from-before-undo");
    sessionStorage.setItem("unrelated", "kept");
    vi.mocked(priorProviderHistoryApi.get).mockResolvedValue({ ...page(), candidates: [], onboardings: [onboarding("active")] });
    vi.spyOn(priorProviderHistoryApi, "reverse").mockResolvedValue({ onboarding: { ...onboarding(), status: "reversed" } });
    open();
    fireEvent.click(await screen.findByRole("button", { name: /Undo this history/ }));
    const dialog = await screen.findByRole("dialog");
    const reason = within(dialog).getByRole("textbox");
    fireEvent.change(reason, { target: { value: "Correct register evidence" } });
    within(dialog).queryAllByRole("checkbox").forEach((box) => fireEvent.click(box));
    fireEvent.click(within(dialog).getByRole("button", { name: /Undo/ }));
    await screen.findByText(/History undone/);
    expect(sessionStorage.getItem("prior-provider-history:1:10:request:d")).toBeNull();
    expect(sessionStorage.getItem("unrelated")).toBe("kept");
  });

  it("turns on year-to-date through a confirm dialog that shows each employee’s totals", async () => {
    const data = { ...page(), candidates: [], onboardings: [onboarding()] };
    vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(data);
    const activate = vi.spyOn(priorProviderHistoryApi, "activate").mockImplementation(async () => {
      data.onboardings = [onboarding("active")];
      return { onboarding: data.onboardings[0] };
    });
    open();
    fireEvent.click(await screen.findByRole("button", { name: "Turn on year-to-date…" }));
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByRole("rowheader", { name: "Ana Cruz" })).toBeTruthy();
    expect(within(dialog).getByText(/Confirm who files Q4 below/)).toBeTruthy();
    fireEvent.click(within(dialog).getByLabelText(/I reviewed the recorded pay dates/));
    fireEvent.click(within(dialog).getByLabelText("Cornerstone files the full quarter"));
    fireEvent.click(within(dialog).getByLabelText("The previous provider"));
    fireEvent.change(within(dialog).getByLabelText("Deposit receipt notes"), { target: { value: "Provider deposit receipts on file" } });
    fireEvent.click(within(dialog).getByRole("button", { name: "Turn on year-to-date" }));
    await screen.findByText("Included in year-to-date and filings");
    expect(activate).toHaveBeenCalledWith(7, "ACTIVATE VERIFIED HISTORICAL YTD", {
      filing_party: "cornerstone", deposit_custody: "prior_provider", receipt_notes: "Provider deposit receipts on file",
    });
  });

  describe("register import across tax years", () => {
    function LocationProbe() {
      const location = useLocation();
      const navigate = useNavigate();
      return <><span data-testid="location">{location.search}</span><button type="button" onClick={() => navigate(-1)}>Browser back</button></>;
    }

    function openAt(entry: string) {
      return render(
        <MemoryRouter initialEntries={[entry]}>
          <Routes><Route path="/history" element={<><PriorProviderHistory /><LocationProbe /></>} /></Routes>
        </MemoryRouter>
      );
    }

    it("opens a January client on December's runs with the switch off, editable and autosaving", async () => {
      const december = { ...page(), business_date: "2027-01-12", tax_year: 2026, register_import_enabled: false, cross_year_blocked: false };
      december.candidates = december.candidates.map((period, index) => ({ ...period, start_date: `2026-12-0${index + 1}`, end_date: `2026-12-1${index + 4}`, pay_date: `2026-12-1${index + 4}` }));
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(december);
      open();
      await screen.findByText(/2 pay dates · 4 paychecks/);
      expect(screen.queryByText(/already has payroll or history in another tax year/)).toBeNull();
      expect(screen.queryByLabelText("Tax year")).toBeNull();
      const provider = screen.getByLabelText("Previous payroll provider") as HTMLInputElement;
      expect((provider.closest("fieldset") as HTMLFieldSetElement).disabled).toBe(false);
      fireEvent.change(provider, { target: { value: "ADP" } });
      fireEvent.click(screen.getByRole("button", { name: "Save progress" }));
      await waitFor(() => expect(priorProviderHistoryApi.saveDraft).toHaveBeenCalledWith(expect.objectContaining({ tax_year: 2026, provider_name: "ADP" }), 0, undefined, undefined));
    });

    it("keeps a 2026 draft and its discard reachable beside active 2025 history after the switch is turned off", async () => {
      const active2025 = { ...onboarding("active"), id: 6, tax_year: 2025, takeover_on: "2025-07-01", mid_quarter_takeover: false, takeover_quarter: 3, requires_admin_activation: true };
      const draft2026 = { ...registersPage(), register_import_enabled: false, cross_year_blocked: true, tax_year: 2026, can_administer: true,
        onboardings: [active2025], drafts: [{ tax_year: 2026, step: 2, updated_at: "2026-11-02T01:00:00Z", updated_by_name: "Alex Example" }] };
      let discarded = false;
      // The server drops the discarded draft; without a year it defaults to the remaining 2025 history.
      vi.mocked(priorProviderHistoryApi.get).mockImplementation(async (year?: number) => {
        if (year === 2026) return discarded ? { ...draft2026, draft: null, drafts: [] } : draft2026;
        return { ...draft2026, draft: null, candidates: [], cross_year_blocked: false, tax_year: 2025, drafts: discarded ? [] : draft2026.drafts };
      });
      const discard = vi.spyOn(priorProviderHistoryApi, "discardDraft").mockImplementation(async () => { discarded = true; });
      const view = openAt("/history?tax_year=2026");
      await screen.findByText(/already has payroll or history in another tax year/);
      expect(screen.queryByRole("heading", { name: /· 2025/ })).toBeNull();
      expect(screen.queryByRole("button", { name: "Save progress" })).toBeNull();
      expect((screen.getByTestId("leave-guard") as HTMLElement).dataset.dirty).toBe("false");
      fireEvent.click(screen.getByRole("button", { name: /Continue to record/ }));
      expect((screen.getByTestId("leave-guard") as HTMLElement).dataset.dirty).toBe("false");
      expect((screen.getByLabelText("Tax year") as HTMLSelectElement).value).toBe("2026");
      expect(screen.getByText(/Register import is off: pick a year/)).toBeTruthy();

      fireEvent.click(screen.getByRole("button", { name: /Discard saved progress/ }));
      fireEvent.click(within(await screen.findByRole("dialog")).getByRole("button", { name: "Discard" }));
      await waitFor(() => expect(discard).toHaveBeenCalledWith(2026));
      // Back on the server's default year, not stranded on the empty 2026.
      await screen.findByRole("heading", { name: /Prior Payroll Inc\. · 2025/ });
      expect(screen.getByTestId("location").textContent).toBe("");
      expect(priorProviderHistoryApi.get).toHaveBeenLastCalledWith(undefined);
      expect(screen.getByRole("button", { name: /Undo this history/ })).toBeTruthy();
      view.unmount();

      // A direct reload of the old address keeps the picker, so 2025 stays one choice away.
      openAt("/history?tax_year=2026");
      const picker = (await screen.findByLabelText("Tax year")) as HTMLSelectElement;
      expect(picker.value).toBe("2026");
      fireEvent.change(picker, { target: { value: "2025" } });
      await screen.findByRole("heading", { name: /Prior Payroll Inc\. · 2025/ });
      expect(screen.getByTestId("location").textContent).toBe("?tax_year=2025");
    });

    it("asks before Back or Forward between tax years would drop unsaved edits", async () => {
      context.realGuard = true;
      vi.mocked(priorProviderHistoryApi.get).mockImplementation(async (year?: number) => (year === 2025
        ? { ...page(), candidates: [], register_import_enabled: true, tax_year: 2025, business_date: "2026-12-07" }
        : { ...page(), register_import_enabled: true, tax_year: 2026, business_date: "2026-12-07" }));
      const confirm = vi.spyOn(window, "confirm").mockReturnValue(false);
      const router = createMemoryRouter(
        [{ path: "/history", element: <><PriorProviderHistory /><LocationProbe /></> }],
        { initialEntries: ["/history?tax_year=2025", "/history?tax_year=2026"], initialIndex: 1 },
      );
      render(<RouterProvider router={router} />);
      await screen.findByText(/2 pay dates · 4 paychecks/);
      fireEvent.change(screen.getByLabelText("Previous payroll provider"), { target: { value: "Edits not saved yet" } });

      fireEvent.click(screen.getByRole("button", { name: "Browser back" }));
      await waitFor(() => expect(confirm).toHaveBeenCalledWith(UNSAVED_HISTORY_MESSAGE));
      expect(screen.getByTestId("location").textContent).toBe("?tax_year=2026");
      expect((screen.getByLabelText("Previous payroll provider") as HTMLInputElement).value).toBe("Edits not saved yet");
      expect(priorProviderHistoryApi.get).not.toHaveBeenCalledWith(2025);

      confirm.mockReturnValue(true);
      fireEvent.click(screen.getByRole("button", { name: "Browser back" }));
      await waitFor(() => expect(screen.getByTestId("location").textContent).toBe("?tax_year=2025"));
      await waitFor(() => expect(priorProviderHistoryApi.get).toHaveBeenLastCalledWith(2025));
      await waitFor(() => expect((screen.getByLabelText("Previous payroll provider") as HTMLInputElement).value).toBe(""));
    });

    function openWithRealGuard(entries: string[]) {
      context.realGuard = true;
      const router = createMemoryRouter(
        [{ path: "/history", element: <><PriorProviderHistory /><LocationProbe /></> }],
        { initialEntries: entries, initialIndex: entries.length - 1 },
      );
      return render(<RouterProvider router={router} />);
    }

    it("moves to the recorded year without a leave prompt while unsaved edits are still pending", async () => {
      const confirm = vi.spyOn(window, "confirm").mockReturnValue(false);
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue({ ...recordablePage(), register_import_enabled: true, tax_year: 2026, business_date: "2026-12-07" });
      vi.spyOn(priorProviderHistoryApi, "preview").mockResolvedValue({ ready: true, errors: [], digest: "d", totals: { gross_pay: "5800" } });
      const recorded = { ...onboarding(), tax_year: 2025, takeover_on: "2025-11-01" };
      vi.spyOn(priorProviderHistoryApi, "convert").mockResolvedValue({ onboarding: recorded });
      openWithRealGuard(["/history"]);
      await screen.findByText(/Saved .* by Alex Example/);
      // Ticking a Step 3 box leaves unsaved edits before autosave runs: the leave guard is armed.
      fireEvent.change(screen.getByLabelText(/Attach the provider’s paid registers/), { target: { files: [new File(["x"], "register.pdf")] } });
      const attest = screen.getByLabelText(/I checked every pay date and paycheck/);
      fireEvent.click(attest);
      fireEvent.click(attest);
      expect(screen.getByRole("button", { name: "Save progress" })).toBeTruthy();
      fireEvent.click(screen.getByRole("button", { name: "Check everything" }));
      await screen.findByText(/Everything checks out/);
      fireEvent.click(screen.getByRole("button", { name: "Record history…" }));
      const dialog = await screen.findByRole("dialog");
      fireEvent.click(within(dialog).getByLabelText(/I checked these amounts/));
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue({ ...page(), candidates: [], register_import_enabled: true, tax_year: 2025, onboardings: [recorded] });
      fireEvent.click(within(dialog).getByRole("button", { name: "Record history" }));
      await waitFor(() => expect(screen.getByTestId("location").textContent).toBe("?tax_year=2025"));
      await screen.findByRole("heading", { name: /Prior Payroll Inc\. · 2025/ });
      expect(priorProviderHistoryApi.get).toHaveBeenLastCalledWith(2025);
      expect(confirm).not.toHaveBeenCalled();
    });

    it("returns to the default year after a discard without a leave prompt, even with a save conflict showing", async () => {
      const confirm = vi.spyOn(window, "confirm").mockReturnValue(false);
      const active2025 = { ...onboarding("active"), id: 6, tax_year: 2025, takeover_on: "2025-07-01", mid_quarter_takeover: false, takeover_quarter: 3 };
      const draft2026 = { ...registersPage(), register_import_enabled: false, cross_year_blocked: false, tax_year: 2026,
        onboardings: [active2025], drafts: [{ tax_year: 2026, step: 2, updated_at: "2026-11-02T01:00:00Z", updated_by_name: "Alex Example" }] };
      let discarded = false;
      vi.mocked(priorProviderHistoryApi.get).mockImplementation(async (year?: number) => (year === 2026 && !discarded
        ? draft2026
        : { ...draft2026, draft: null, candidates: [], tax_year: 2025, drafts: [] }));
      vi.mocked(priorProviderHistoryApi.saveDraft).mockRejectedValue(new ApiError("Alex Example saved newer changes. Reload to continue from their version.", 409));
      vi.spyOn(priorProviderHistoryApi, "discardDraft").mockImplementation(async () => { discarded = true; });
      openWithRealGuard(["/history?tax_year=2026"]);
      await screen.findByText(/Saved .* by Alex Example/);
      fireEvent.change(screen.getByLabelText(`Check # / payment reference — ${draft2026.employees[0].name}`), { target: { value: "00709" } });
      fireEvent.click(screen.getByRole("button", { name: "Save progress" }));
      await screen.findByRole("button", { name: "Load the latest version" });
      fireEvent.click(screen.getByRole("button", { name: /Discard saved progress/ }));
      fireEvent.click(within(await screen.findByRole("dialog")).getByRole("button", { name: "Discard" }));
      await screen.findByRole("heading", { name: /Prior Payroll Inc\. · 2025/ });
      expect(screen.getByTestId("location").textContent).toBe("");
      expect(confirm).not.toHaveBeenCalled();
    });

    it("ignores a save from the year left behind after a confirmed Back", async () => {
      let finishSave!: (value: Awaited<ReturnType<typeof priorProviderHistoryApi.saveDraft>>) => void;
      vi.mocked(priorProviderHistoryApi.saveDraft).mockImplementation(() => new Promise((resolve) => { finishSave = resolve; }));
      vi.mocked(priorProviderHistoryApi.get).mockImplementation(async (year?: number) => (year === 2025
        ? { ...page(), candidates: [], register_import_enabled: true, tax_year: 2025, business_date: "2026-12-07" }
        : { ...page(), register_import_enabled: true, tax_year: 2026, business_date: "2026-12-07" }));
      vi.spyOn(window, "confirm").mockReturnValue(true);
      openWithRealGuard(["/history?tax_year=2025", "/history?tax_year=2026"]);
      await screen.findByText(/2 pay dates · 4 paychecks/);
      fireEvent.change(screen.getByLabelText("Previous payroll provider"), { target: { value: "Left behind" } });
      fireEvent.click(screen.getByRole("button", { name: "Save progress" }));
      await screen.findByText(/Saving/);
      fireEvent.click(screen.getByRole("button", { name: "Browser back" }));
      await waitFor(() => expect(screen.getByTestId("location").textContent).toBe("?tax_year=2025"));
      await waitFor(() => expect((screen.getByLabelText("Cornerstone takes over on") as HTMLInputElement).value).toBe("2025-11-01"));
      // The abandoned 2026 save answers late; it must not adopt its draft year or version here.
      await act(async () => finishSave({ draft: { payload: { tax_year: 2026 } as never, step: 0, tax_year: 2026, lock_version: 9, updated_at: "2026-11-02T02:00:00Z", updated_by_name: "Jordan Example" } }));
      expect(screen.queryByText(/^Saved/)).toBeNull();
      vi.mocked(priorProviderHistoryApi.saveDraft).mockImplementation(async (payload, step, lockVersion) => ({
        draft: { payload, step, tax_year: payload.tax_year, lock_version: (lockVersion ?? -1) + 1, updated_at: "2026-11-02T02:00:00Z", updated_by_name: "Jordan Example" },
      }));
      fireEvent.change(screen.getByLabelText("Previous payroll provider"), { target: { value: "2025 provider" } });
      fireEvent.click(screen.getByRole("button", { name: "Save progress" }));
      await waitFor(() => expect(priorProviderHistoryApi.saveDraft).toHaveBeenLastCalledWith(
        expect.objectContaining({ tax_year: 2025, provider_name: "2025 provider" }), 0, undefined, undefined));
    });

    it("moves the address to the recorded year after recording", async () => {
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue({ ...recordablePage(), register_import_enabled: true, tax_year: 2026, business_date: "2026-12-07" });
      vi.spyOn(priorProviderHistoryApi, "preview").mockResolvedValue({ ready: true, errors: [], digest: "d", totals: { gross_pay: "5800" } });
      const recorded = { ...onboarding(), tax_year: 2025, takeover_on: "2025-11-01" };
      vi.spyOn(priorProviderHistoryApi, "convert").mockResolvedValue({ onboarding: recorded });
      openAt("/history");
      await screen.findByText(/Saved .* by Alex Example/);
      expect((screen.getByTestId("leave-guard") as HTMLElement).dataset.blockSearch).toBe("true");
      const dialog = await openRecordDialog();
      fireEvent.click(within(dialog).getByLabelText(/I checked these amounts/));
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue({ ...page(), candidates: [], register_import_enabled: true, tax_year: 2025, onboardings: [recorded] });
      fireEvent.click(within(dialog).getByRole("button", { name: "Record history" }));
      await waitFor(() => expect(screen.getByTestId("location").textContent).toBe("?tax_year=2025"));
      await waitFor(() => expect(priorProviderHistoryApi.get).toHaveBeenLastCalledWith(2025));
      await screen.findByText(/History recorded/);
      await screen.findByRole("heading", { name: /Prior Payroll Inc\. · 2025/ });
    });

    it("starts an empty tax year under that year, and keeps the year across reload and Back", async () => {
      vi.mocked(priorProviderHistoryApi.get).mockImplementation(async (year?: number) => (year === 2025
        ? { ...page(), candidates: [], register_import_enabled: true, tax_year: 2025, business_date: "2026-12-07" }
        : { ...page(), register_import_enabled: true, tax_year: 2026, business_date: "2026-12-07" }));
      const view = openAt("/history");
      await screen.findByText(/2 pay dates · 4 paychecks/);
      fireEvent.change(screen.getByLabelText("Tax year"), { target: { value: "2025" } });
      await waitFor(() => expect(screen.getByTestId("location").textContent).toBe("?tax_year=2025"));
      await waitFor(() => expect(priorProviderHistoryApi.get).toHaveBeenLastCalledWith(2025));
      await waitFor(() => expect((screen.getByLabelText("Cornerstone takes over on") as HTMLInputElement).value).toBe("2025-11-01"));
      fireEvent.change(screen.getByLabelText("Previous payroll provider"), { target: { value: "Earlier provider" } });
      fireEvent.click(screen.getByRole("button", { name: "Save progress" }));
      await waitFor(() => expect(priorProviderHistoryApi.saveDraft).toHaveBeenCalledWith(expect.objectContaining({ tax_year: 2025, takeover_on: "2025-11-01" }), 0, undefined, undefined));

      // Back returns to the server's default year.
      fireEvent.click(screen.getByRole("button", { name: "Browser back" }));
      await waitFor(() => expect(priorProviderHistoryApi.get).toHaveBeenLastCalledWith(undefined));
      await waitFor(() => expect((screen.getByLabelText("Tax year") as HTMLSelectElement).value).toBe("2026"));
      view.unmount();

      // A reload of a chosen year's address loads that year.
      vi.mocked(priorProviderHistoryApi.get).mockClear();
      openAt("/history?tax_year=2025");
      await waitFor(() => expect((screen.getByLabelText("Cornerstone takes over on") as HTMLInputElement).value).toBe("2025-11-01"));
      expect(priorProviderHistoryApi.get).toHaveBeenCalledWith(2025);
      expect(priorProviderHistoryApi.get).not.toHaveBeenCalledWith(undefined);
    });

    it("words Step 3 for a mid-quarter takeover instead of promising Cornerstone files the quarter", async () => {
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(recordablePage());
      open();
      await screen.findByText(/takeover falls mid-quarter, so who files Q4/);
      expect(screen.queryByText(/Cornerstone files Q4 and the year-end/)).toBeNull();
    });

    function boundRecord(overrides: Partial<HistoryOnboarding> = {}): HistoryOnboarding {
      return { ...onboarding(), tax_year: 2027, takeover_on: "2027-02-01", requires_admin_activation: true, mid_quarter_takeover: true, takeover_quarter: 1, ...overrides };
    }

    it("asks for the takeover quarter's filing and deposit custody before turning on a mid-quarter history", async () => {
      const data = { ...page(), candidates: [], can_administer: true, onboardings: [boundRecord()] };
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(data);
      const activate = vi.spyOn(priorProviderHistoryApi, "activate").mockImplementation(async () => {
        data.onboardings = [boundRecord({ status: "active" })];
        return { onboarding: data.onboardings[0] };
      });
      open();
      fireEvent.click(await screen.findByRole("button", { name: "Turn on year-to-date…" }));
      const dialog = await screen.findByRole("dialog");
      expect(within(dialog).getByText(/Takeover falls mid-quarter \(Q1 2027\)/)).toBeTruthy();
      fireEvent.click(within(dialog).getByLabelText(/I reviewed the recorded pay dates/));
      const confirm = within(dialog).getByRole("button", { name: "Turn on year-to-date" }) as HTMLButtonElement;
      expect(confirm.disabled).toBe(true);
      fireEvent.click(within(dialog).getByLabelText("The previous provider files the quarter"));
      fireEvent.click(within(dialog).getByLabelText("The client, directly"));
      expect(confirm.disabled).toBe(true);
      fireEvent.change(within(dialog).getByLabelText("Deposit receipt notes"), { target: { value: "  Deposit confirmations in the client binder  " } });
      expect(confirm.disabled).toBe(false);
      fireEvent.click(confirm);
      await screen.findByText("Included in year-to-date and filings");
      expect(activate).toHaveBeenCalledWith(7, "ACTIVATE VERIFIED HISTORICAL YTD", {
        filing_party: "external_provider", deposit_custody: "client", receipt_notes: "Deposit confirmations in the client binder",
      });
    });

    it("explains that a client administrator finishes bound history after the switch is turned off", async () => {
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue({ ...page(), candidates: [], register_import_enabled: false, can_administer: false, onboardings: [boundRecord()] });
      open();
      await screen.findByText(/Register import is off\. This 2027 history was recorded with Register import across tax years on/);
      expect(screen.getByText(/ask a manager or admin to finish it/)).toBeTruthy();
      expect((screen.getByRole("button", { name: "Turn on year-to-date…" }) as HTMLButtonElement).disabled).toBe(true);
      expect(screen.queryByRole("button", { name: /Undo this history/ })).toBeNull();
    });

    it("lets a client administrator finish or undo it after the switch is turned off", async () => {
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue({ ...page(), candidates: [], register_import_enabled: false, can_administer: true,
        onboardings: [boundRecord(), { ...onboarding("active"), id: 6, tax_year: 2026 }] });
      open();
      await screen.findByText(/This 2027 history was recorded with Register import across tax years on/);
      expect(screen.getByRole("heading", { name: /Prior Payroll Inc\. · 2027/ })).toBeTruthy();
      expect((screen.getByRole("button", { name: "Turn on year-to-date…" }) as HTMLButtonElement).disabled).toBe(false);
      expect(screen.getByRole("button", { name: /Undo this history/ })).toBeTruthy();
    });

    it("blocks a new year while the switch is off and the client has another year's payroll, but still allows discarding", async () => {
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue({ ...registersPage(), register_import_enabled: false, cross_year_blocked: true, tax_year: 2026 });
      vi.spyOn(priorProviderHistoryApi, "discardDraft").mockResolvedValue(undefined);
      const { container } = open();
      await screen.findByText(/already has payroll or history in another tax year/);
      expect((container.querySelector('section[aria-labelledby="history-step-title"] fieldset') as HTMLFieldSetElement).disabled).toBe(true);
      expect(screen.getByRole("button", { name: /Discard saved progress/ })).toBeTruthy();
    });

    it("picks a tax year under the switch and loads that year's history", async () => {
      const prior = { ...onboarding("active"), id: 6, tax_year: 2025, takeover_on: "2025-07-01" };
      vi.mocked(priorProviderHistoryApi.get).mockImplementation(async (year?: number) => (year === 2025
        ? { ...page(), candidates: [], register_import_enabled: true, tax_year: 2025, business_date: "2026-12-07", onboardings: [prior] }
        : { ...page(), register_import_enabled: true, tax_year: 2026, business_date: "2026-12-07", onboardings: [prior] }));
      open();
      const picker = (await screen.findByLabelText("Tax year")) as HTMLSelectElement;
      expect(picker.value).toBe("2026");
      expect(screen.getByText(/Other years: 2025 year-to-date on/)).toBeTruthy();
      expect(screen.getByLabelText("Previous payroll provider")).toBeTruthy();
      fireEvent.change(picker, { target: { value: "2025" } });
      await screen.findByRole("heading", { name: /Prior Payroll Inc\. · 2025/ });
      expect(priorProviderHistoryApi.get).toHaveBeenLastCalledWith(2025);
    });

    it("unmounts the previous year's workspace while the next year loads and keeps it uneditable if loading fails", async () => {
      let rejectLoad!: (reason?: unknown) => void;
      vi.mocked(priorProviderHistoryApi.get).mockImplementation((year?: number) => {
        if (year === 2025) {
          return new Promise((_, reject) => { rejectLoad = reject; });
        }
        return Promise.resolve({ ...page(), register_import_enabled: true, tax_year: 2026, business_date: "2026-12-07" });
      });
      openAt("/history?tax_year=2026");
      const picker = (await screen.findByLabelText("Tax year")) as HTMLSelectElement;
      expect(screen.getByLabelText("Previous payroll provider")).toBeTruthy();

      fireEvent.change(picker, { target: { value: "2025" } });
      await screen.findByText("Loading history…");
      expect(screen.queryByLabelText("Previous payroll provider")).toBeNull();

      await act(async () => rejectLoad(new Error("2025 load failed")));
      await screen.findByText("2025 load failed");
      expect(screen.queryByLabelText("Previous payroll provider")).toBeNull();
      expect(screen.getByRole("button", { name: "Reload" })).toBeTruthy();
    });

    it("closes and resets activation and reversal dialogs when switching tax years", async () => {
      const record2026 = boundRecord({ id: 11, tax_year: 2026, takeover_on: "2026-02-01" });
      const record2027 = boundRecord({ id: 12, tax_year: 2027, takeover_on: "2027-02-01" });
      vi.mocked(priorProviderHistoryApi.get).mockImplementation(async (year?: number) => ({
        ...page(),
        candidates: [],
        register_import_enabled: true,
        can_administer: true,
        tax_year: year ?? 2027,
        business_date: "2027-02-10",
        onboardings: [record2027, record2026],
      }));
      openAt("/history?tax_year=2027");
      await screen.findByRole("heading", { name: /Prior Payroll Inc\. · 2027/ });

      // Open ActivateDialog on 2027 and fill in all confirmation fields.
      fireEvent.click(screen.getByRole("button", { name: "Turn on year-to-date…" }));
      const activateDialog = await screen.findByRole("dialog");
      fireEvent.click(within(activateDialog).getByLabelText("The previous provider files the quarter"));
      fireEvent.click(within(activateDialog).getByLabelText("The client, directly"));
      fireEvent.change(within(activateDialog).getByLabelText("Deposit receipt notes"), { target: { value: "2027 receipts" } });
      fireEvent.click(within(activateDialog).getByLabelText(/I reviewed the recorded pay dates/));

      // Switch to 2026 via Browser back / picker navigation: dialog closes and 2026 starts clean.
      fireEvent.click(within(activateDialog).getByRole("button", { name: "Cancel" }));
      fireEvent.change(screen.getByLabelText("Tax year"), { target: { value: "2026" } });
      await screen.findByRole("heading", { name: /Prior Payroll Inc\. · 2026/ });
      expect(screen.queryByRole("dialog")).toBeNull();

      fireEvent.click(screen.getByRole("button", { name: "Turn on year-to-date…" }));
      const nextActivate = await screen.findByRole("dialog");
      expect((within(nextActivate).getByLabelText("Deposit receipt notes") as HTMLTextAreaElement).value).toBe("");
      expect((within(nextActivate).getByLabelText(/I reviewed the recorded pay dates/) as HTMLInputElement).checked).toBe(false);
      expect((within(nextActivate).getByRole("button", { name: "Turn on year-to-date" }) as HTMLButtonElement).disabled).toBe(true);
      fireEvent.click(within(nextActivate).getByRole("button", { name: "Cancel" }));

      // Open ReverseDialog on 2026, enter a reason, then navigate via Browser back while it is open.
      fireEvent.click(screen.getByRole("button", { name: /Undo this history/ }));
      const reverseDialog = await screen.findByRole("dialog");
      fireEvent.change(within(reverseDialog).getByLabelText("Reason"), { target: { value: "Wrong 2026 totals" } });
      fireEvent.click(within(reverseDialog).getByLabelText(/I understand the original pay dates/));

      fireEvent.click(screen.getByRole("button", { name: "Browser back" }));
      await screen.findByRole("heading", { name: /Prior Payroll Inc\. · 2027/ });
      expect(screen.queryByRole("dialog")).toBeNull();

      fireEvent.click(screen.getByRole("button", { name: /Undo this history/ }));
      const nextReverse = await screen.findByRole("dialog");
      expect((within(nextReverse).getByLabelText("Reason") as HTMLInputElement).value).toBe("");
      expect((within(nextReverse).getByLabelText(/I understand the original pay dates/) as HTMLInputElement).checked).toBe(false);
      expect((within(nextReverse).getByRole("button", { name: "Undo history" }) as HTMLButtonElement).disabled).toBe(true);
    });
  });

  it("saves progress and explains when someone else saved newer changes", async () => {
    vi.mocked(priorProviderHistoryApi.saveDraft).mockRejectedValueOnce(new ApiError("Alex Example saved newer changes. Reload to continue from their version.", 409));
    open();
    await screen.findByText(/2 pay dates · 4 paychecks/);
    fireEvent.change(screen.getByLabelText("Previous payroll provider"), { target: { value: "ADP" } });
    fireEvent.click(screen.getByRole("button", { name: "Save progress" }));
    await screen.findByText(/Alex Example saved newer changes/);
    expect(screen.getByRole("button", { name: "Load the latest version" })).toBeTruthy();
  });

  it("autosaves edits so work can be resumed", async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    open();
    await screen.findByText(/2 pay dates · 4 paychecks/);
    fireEvent.change(screen.getByLabelText("Previous payroll provider"), { target: { value: "ADP" } });
    await act(async () => {
      vi.advanceTimersByTime(1500);
    });
    await waitFor(() => expect(priorProviderHistoryApi.saveDraft).toHaveBeenCalledWith(expect.objectContaining({ provider_name: "ADP" }), 0, undefined, undefined));
    await screen.findByText(/^Saved/);
  });

  it("saves and discards the loaded draft under its own tax year", async () => {
    vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(registersPage());
    const discard = vi.spyOn(priorProviderHistoryApi, "discardDraft").mockResolvedValue(undefined);
    open();
    await screen.findByText(/Saved .* by Alex Example/);
    fireEvent.change(screen.getByLabelText("Check # / payment reference — Ana Cruz"), { target: { value: "00708" } });
    fireEvent.click(screen.getByRole("button", { name: "Save progress" }));
    await waitFor(() => expect(priorProviderHistoryApi.saveDraft).toHaveBeenCalledWith(expect.objectContaining({ tax_year: 2026 }), 2, 4, 2026));
    fireEvent.click(screen.getByRole("button", { name: /Discard saved progress/ }));
    const dialog = await screen.findByRole("dialog");
    fireEvent.click(within(dialog).getByRole("button", { name: "Discard" }));
    await waitFor(() => expect(discard).toHaveBeenCalledWith(2026));
  });

  it("pauses failed autosaves, shows the reason, and recovers with an explicit retry", async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    vi.mocked(priorProviderHistoryApi.saveDraft).mockRejectedValueOnce(new ApiError("Register notes are too long. Shorten them and retry.", 422));
    open();
    await screen.findByText(/2 pay dates · 4 paychecks/);
    fireEvent.change(screen.getByLabelText("Previous payroll provider"), { target: { value: "ADP" } });
    await act(async () => { vi.advanceTimersByTime(1500); });
    await screen.findByText(/Register notes are too long/);
    expect(screen.queryByRole("button", { name: "Reload" })).toBeNull();
    expect((screen.getByLabelText("Previous payroll provider") as HTMLInputElement).value).toBe("ADP");
    await act(async () => { vi.advanceTimersByTime(6000); });
    expect(priorProviderHistoryApi.saveDraft).toHaveBeenCalledTimes(1);
    fireEvent.click(screen.getByRole("button", { name: /Retry/ }));
    await screen.findByText(/^Saved/);
    expect(priorProviderHistoryApi.saveDraft).toHaveBeenCalledTimes(2);
    expect(screen.queryByText(/Register notes are too long/)).toBeNull();
  });

  it("is view-only for staff who can’t record this client’s history", async () => {
    vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(page(false));
    open();
    await screen.findByText(/View only/);
    expect((screen.getByLabelText("Previous payroll provider").closest("fieldset") as HTMLFieldSetElement).disabled).toBe(true);
    expect(screen.queryByRole("button", { name: "Save progress" })).toBeNull();
  });

  it("drops another client’s work after switching clients", async () => {
    const view = open();
    await screen.findByText(/2 pay dates · 4 paychecks/);
    fireEvent.change(screen.getByLabelText("Previous payroll provider"), { target: { value: "Client ten provider" } });
    context.companyId = 11;
    vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(page());
    view.rerender(
      <MemoryRouter>
        <PriorProviderHistory />
      </MemoryRouter>
    );
    await waitFor(() => expect((screen.getByLabelText("Previous payroll provider") as HTMLInputElement).value).toBe(""));
  });

  it("keeps “Matches the register” disabled while an entered register total is blank or invalid", async () => {
    open();
    await screen.findByText(/2 pay dates · 4 paychecks/);
    fireEvent.click(screen.getByRole("button", { name: /Match registers/ }));
    fireEvent.change(screen.getByLabelText("Where this is on the register"), { target: { value: "Register page 1" } });
    fireEvent.click(screen.getByRole("button", { name: "Totals are different" }));
    const matches = screen.getByRole("button", { name: "Matches the register" }) as HTMLButtonElement;
    expect(matches.disabled).toBe(false);
    fireEvent.change(screen.getByLabelText("Gross pay"), { target: { value: "" } });
    expect(matches.disabled).toBe(true);
    expect(screen.getByText("Enter the register amount like 1234.56 (0 if none)")).toBeTruthy();
    fireEvent.change(screen.getByLabelText("Gross pay"), { target: { value: "12.3.4" } });
    expect(matches.disabled).toBe(true);
  });

  it("keeps saved pay dates that are no longer listed when selecting or clearing all", async () => {
    const data = page();
    const stale = { ...data.candidates[0], key: "run-99", run_id: 99, start_date: "2026-08-28", end_date: "2026-09-10", pay_date: "2026-09-10" };
    data.draft = {
      payload: { tax_year: 2026, takeover_on: "2026-11-01", provider_name: "", periods: [stale], identities: {}, complete_history_confirmed: false, same_employer_confirmed: false },
      step: 0, tax_year: 2026, lock_version: 1, updated_at: "2026-11-02T01:00:00Z", updated_by_name: "Alex Example",
    };
    vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(data);
    open();
    await screen.findByText(/1 saved pay date is no longer available/);
    fireEvent.click(screen.getByRole("button", { name: "Select all (2)" }));
    expect(screen.getByText(/3 pay dates · 6 paychecks/)).toBeTruthy();
    fireEvent.click(screen.getByRole("button", { name: "Clear all" }));
    expect(screen.getByText(/1 pay date · 2 paychecks/)).toBeTruthy();
    expect(screen.getByText(/1 saved pay date is no longer available/)).toBeTruthy();
  });

  it("asks before leaving while edits are unsaved or failed to save, and stops once they are saved", async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    vi.mocked(priorProviderHistoryApi.saveDraft).mockRejectedValueOnce(new ApiError("Couldn’t save progress.", 500));
    open();
    await screen.findByText(/2 pay dates · 4 paychecks/);
    const guard = () => screen.getByTestId("leave-guard");
    expect(guard().dataset.dirty).toBe("false");
    expect(guard().dataset.message).toBe(UNSAVED_HISTORY_MESSAGE);
    fireEvent.change(screen.getByLabelText("Previous payroll provider"), { target: { value: "ADP" } });
    expect(guard().dataset.dirty).toBe("true");
    await act(async () => {
      vi.advanceTimersByTime(1500);
    });
    await screen.findByText("Couldn’t save progress.");
    // A failed save still holds unsaved edits.
    expect(guard().dataset.dirty).toBe("true");
    fireEvent.click(screen.getByRole("button", { name: /Retry/ }));
    await screen.findByText(/^Saved/);
    expect(guard().dataset.dirty).toBe("false");
  });

  describe("confirm all pay dates", () => {
    const confirmAllButton = () => screen.getByRole("button", { name: /Confirm all pay dates match the previous provider’s registers/ }) as HTMLButtonElement;

    it("lists each pay date that needs individual review and why, and stays disabled until all pass", async () => {
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(registersPage((periods) => {
        periods[1].paychecks[0].net_pay = "1200.00";
      }));
      open();
      await screen.findByText(/Saved .* by Alex Example/);
      const panel = screen.getByRole("region", { name: /Already checked every pay date/ });
      expect(within(panel).getByText("2 pay dates need individual review first:")).toBeTruthy();
      expect(within(panel).getByRole("button", { name: "Paid Oct 7, 2026" })).toBeTruthy();
      expect(within(panel).getAllByText("Needs a register reference (enter the register name above to fill it)").length).toBe(2);
      expect(within(panel).getByText(/^Ana Cruz: Net pay — Gross − taxes − deductions is \$1,285\.25; net differs by −\$85\.25$/)).toBeTruthy();
      expect(confirmAllButton().disabled).toBe(true);
      fireEvent.change(screen.getByLabelText("Register name (fills every pay date)"), { target: { value: "ADP register 2026" } });
      expect(within(panel).getByText("1 pay date needs individual review first:")).toBeTruthy();
      expect(within(panel).queryByText(/Needs a register reference/)).toBeNull();
      expect(confirmAllButton().disabled).toBe(true);
      // Reviewing the failing date opens it for an individual fix.
      fireEvent.click(within(panel).getByRole("button", { name: "Paid Oct 28, 2026" }));
      expect(screen.getAllByLabelText("Net pay")[0]).toBeTruthy();
      expect(screen.getByText("0 of 2 pay dates match")).toBeTruthy();
    });

    it("confirms every date through one attested dialog and keeps check numbers", async () => {
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(registersPage());
      const confirm = vi.spyOn(priorProviderHistoryApi, "confirmRegisters").mockImplementation(async (payload) => ({
        draft: {
          payload: {
            ...payload,
            periods: payload.periods.map((period) => ({
              ...period,
              source_reference: period.source_reference || `ADP register 2026 — paid ${period.pay_date}`,
              register_totals: { gross_pay: "2900.00", federal_income_tax: "200.00", social_security_tax: "179.80", medicare_tax: "42.05", deductions: "0.00", net_pay: "2478.15", employer_taxes: "221.85", employer_contributions: "0.00" },
            })),
          },
          step: 2, tax_year: 2026, lock_version: 5, updated_at: "2026-11-02T03:00:00Z", updated_by_name: "Jordan Example",
        },
      }));
      open();
      await screen.findByText(/Saved .* by Alex Example/);
      fireEvent.change(screen.getByLabelText("Register name (fills every pay date)"), { target: { value: "ADP register 2026" } });
      expect(screen.queryByText(/need individual review/)).toBeNull();
      fireEvent.click(confirmAllButton());
      const dialog = await screen.findByRole("dialog");
      expect(within(dialog).getByRole("heading", { name: "Confirm all 2 pay dates?" })).toBeTruthy();
      expect(within(dialog).getByText("2 pay dates · 4 paychecks · $5,800.00 gross · $4,956.30 net")).toBeTruthy();
      const statement = "I confirm these 2 pay dates / 4 paychecks totaling $5,800.00 gross / $4,956.30 net match the previous provider’s paid registers.";
      const submit = within(dialog).getByRole("button", { name: "Confirm all 2 pay dates" }) as HTMLButtonElement;
      expect(submit.disabled).toBe(true);
      fireEvent.click(within(dialog).getByLabelText(statement));
      fireEvent.click(submit);
      await screen.findByText(/All 2 pay dates are confirmed against the registers/);
      expect(confirm).toHaveBeenCalledWith(
        expect.objectContaining({ periods: expect.arrayContaining([expect.objectContaining({ paychecks: expect.arrayContaining([expect.objectContaining({ provider_payment_reference: "000123" })]) })]) }),
        2,
        4,
        "ADP register 2026",
        { period_count: 2, paycheck_count: 4, gross_pay: "5800.00", net_pay: "4956.30" },
        2026,
      );
      expect(screen.getByText("2 of 2 pay dates match")).toBeTruthy();
      expect(screen.queryByRole("region", { name: /Already checked every pay date/ })).toBeNull();
    });

    it("shows the server’s list when it refuses, and marks nothing as matched", async () => {
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(registersPage());
      vi.spyOn(priorProviderHistoryApi, "confirmRegisters").mockRejectedValue(new ApiError("1 pay date needs individual review before confirming all", 422, undefined, {
        error: "1 pay date needs individual review before confirming all",
        failures: [{ key: "run-2", pay_date: "2026-10-28", reasons: ["Pay date is not in the past"] }],
      }));
      open();
      await screen.findByText(/Saved .* by Alex Example/);
      fireEvent.change(screen.getByLabelText("Register name (fills every pay date)"), { target: { value: "ADP register 2026" } });
      fireEvent.click(confirmAllButton());
      const dialog = await screen.findByRole("dialog");
      fireEvent.click(within(dialog).getByRole("checkbox"));
      fireEvent.click(within(dialog).getByRole("button", { name: "Confirm all 2 pay dates" }));
      await screen.findByText("Pay date is not in the past");
      expect(screen.getByText("1 pay date needs individual review first:")).toBeTruthy();
      expect(screen.getByText("0 of 2 pay dates match")).toBeTruthy();
      // A server refusal is shown but doesn't block: the server re-checks on the next try.
      expect(confirmAllButton().disabled).toBe(false);
      fireEvent.change(screen.getByLabelText("Register name (fills every pay date)"), { target: { value: "ADP register 2026, v2" } });
      expect(screen.queryByText("Pay date is not in the past")).toBeNull();
    });

    it("checks pay dates against the Guam business date and waits for a pending autosave", async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      vi.setSystemTime(new Date("2026-10-28T02:00:00Z")); // noon on Oct 28 in Guam
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue({ ...registersPage(), business_date: "2026-10-28" });
      open();
      await screen.findByText(/Saved .* by Alex Example/);
      fireEvent.change(screen.getByLabelText("Register name (fills every pay date)"), { target: { value: "ADP register 2026" } });
      const panel = screen.getByRole("region", { name: /Already checked every pay date/ });
      expect(within(panel).getByRole("button", { name: "Paid Oct 28, 2026" })).toBeTruthy();
      expect(within(panel).getByText("Pay date is not in the past")).toBeTruthy();
      expect(confirmAllButton().disabled).toBe(true);
    });

    it("re-enables a pay date as in the past once Guam passes midnight, without a reload", async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      vi.setSystemTime(new Date("2026-10-28T13:59:30Z")); // 23:59:30 on Oct 28 in Guam
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue({ ...registersPage(), business_date: "2026-10-28" });
      open();
      await screen.findByText(/Saved .* by Alex Example/);
      fireEvent.change(screen.getByLabelText("Register name (fills every pay date)"), { target: { value: "ADP register 2026" } });
      expect(screen.getByText("Pay date is not in the past")).toBeTruthy();
      expect(confirmAllButton().disabled).toBe(true);
      await act(async () => {
        vi.advanceTimersByTime(60_000);
      });
      expect(screen.queryByText("Pay date is not in the past")).toBeNull();
      expect(confirmAllButton().disabled).toBe(false);
      expect(priorProviderHistoryApi.get).toHaveBeenCalledTimes(1);
    });

    it("disables Confirm all with a reason while a save conflict is unresolved", async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(registersPage());
      vi.mocked(priorProviderHistoryApi.saveDraft).mockRejectedValueOnce(new ApiError("Jordan Example saved newer changes. Reload to continue from their version.", 409));
      open();
      await screen.findByText(/Saved .* by Alex Example/);
      fireEvent.change(screen.getByLabelText("Register name (fills every pay date)"), { target: { value: "ADP register 2026" } });
      fireEvent.click(screen.getByRole("button", { name: "Fill blank references" }));
      await act(async () => {
        vi.advanceTimersByTime(1500);
      });
      await screen.findByText("Jordan Example saved newer changes. Reload to continue from their version.");
      expect(confirmAllButton().disabled).toBe(true);
      expect(screen.getByText("Someone saved newer changes. Load the latest version before confirming all.")).toBeTruthy();
    });

    it("blocks Confirm all and names the limit when the history has too many pay dates", async () => {
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(registersPage((periods) => {
        const extras = Array.from({ length: 59 }, (_, index) => ({ ...periods[0], key: `extra-${index}`, run_id: 100 + index }));
        periods.push(...extras);
      }));
      open();
      await screen.findByText(/Saved .* by Alex Example/);
      fireEvent.change(screen.getByLabelText("Register name (fills every pay date)"), { target: { value: "ADP register 2026" } });
      expect(screen.getByText("This history has 61 pay dates; the limit is 60. Remove the extra pay dates before confirming.")).toBeTruthy();
      expect(screen.queryByText(/need individual review/)).toBeNull();
      expect(confirmAllButton().disabled).toBe(true);
    });

    it("opens the failed pay date itself when two pay dates share a date and ID", async () => {
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(registersPage((periods) => {
        periods[0].pay_date = "2026-10-28";
        periods[1].key = periods[0].key;
        periods[1].paychecks[0].net_pay = "1200.00";
      }));
      open();
      await screen.findByText(/Saved .* by Alex Example/);
      const panel = screen.getByRole("region", { name: /Already checked every pay date/ });
      const links = within(panel).getAllByRole("button", { name: "Paid Oct 28, 2026" });
      expect(links.length).toBe(2);
      const rows = () => screen.getAllByRole("button", { expanded: true }).concat(screen.getAllByRole("button", { expanded: false }))
        .filter((button) => button.textContent?.includes("Paid Oct 28, 2026"));
      const expandedPeriods = () => rows().filter((button) => button.getAttribute("aria-expanded") === "true");
      fireEvent.click(links[1]);
      expect(expandedPeriods().length).toBe(1);
      // The second row (Oct 8 – Oct 28) is the one that opened, not the first (Sep 24 – Oct 7).
      expect(expandedPeriods()[0].textContent).toContain("Oct 8 – 28, 2026");
      fireEvent.click(links[0]);
      expect(expandedPeriods()[0].textContent).toContain("Sep 24 – Oct 7, 2026");
    });

    it("keeps Confirm all disabled while an edit is waiting to autosave", async () => {
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(registersPage());
      open();
      await screen.findByText(/Saved .* by Alex Example/);
      fireEvent.change(screen.getByLabelText("Register name (fills every pay date)"), { target: { value: "ADP register 2026" } });
      expect(confirmAllButton().disabled).toBe(false);
      fireEvent.click(screen.getByRole("button", { name: "Fill blank references" }));
      expect(confirmAllButton().disabled).toBe(true);
      await waitFor(() => expect(confirmAllButton().disabled).toBe(false), { timeout: 5000 });
      expect(priorProviderHistoryApi.saveDraft).toHaveBeenCalled();
    });
  });

  it("selects the remaining runs, not clears, when a manual pay date is also added", async () => {
    open();
    await screen.findByText(/2 pay dates · 4 paychecks/);
    fireEvent.click(screen.getAllByRole("checkbox")[1]);
    fireEvent.click(screen.getByRole("button", { name: /Add a pay date that isn’t listed/ }));
    fireEvent.click(screen.getByRole("button", { name: "Select all (2)" }));
    expect(screen.getByText(/3 pay dates · 5 paychecks/)).toBeTruthy();
    expect(screen.getByRole("button", { name: "Clear all" })).toBeTruthy();
  });

  it("shows incomplete run coverage explicitly", async () => {
    vi.mocked(priorProviderHistoryApi.get).mockResolvedValue({ ...page(), eligible_run_count: 61, candidates_overflow: true });
    open();
    await screen.findByText(/Showing 2 of 61 runs/);
  });

  describe("register file import", () => {
    const IMPORT = "Import Register CSV / QuickBooks export";
    function importPage(withRuns = false): HistoryPage {
      return { ...page(), candidates: withRuns ? page().candidates : [], register_import_enabled: true, tax_year: 2026, business_date: "2026-12-07" };
    }
    function importedDraft(): HistoryDraft {
      const staged = { ...check(1, "Imported Name", "1500.0"), medicare_taxable_wages: "", reported_tips: "", insurance: "" };
      const unmatchedPaycheck: Omit<HistoryCheck, "employee_id"> & { employee_id?: number } = { ...check(2, "Stranger, Pat", "1400.0"), provider_source_name: "Stranger, Pat" };
      delete unmatchedPaycheck.employee_id;
      return {
        payload: {
          tax_year: 2026, takeover_on: "2026-11-01", provider_name: "QuickBooks Payroll", complete_history_confirmed: false, same_employer_confirmed: false, identities: {},
          periods: [{ key: "register-1", start_date: "2026-10-01", end_date: "2026-10-14", pay_date: "2026-10-15", source_reference: "register.csv — paid 2026-10-15", register_totals: {}, paychecks: [staged] }],
          register_import: {
            format: "quickbooks_payroll_register", format_label: "QuickBooks Payroll Register", filename: "register.csv", tax_year: 2026,
            imported_at: "2026-12-07T02:00:00Z", imported_by_name: "Jordan Example", row_count: 2, period_count: 1, paycheck_count: 1, employee_count: 1,
            missing_columns: ["ssn_last4", "medicare_taxable_wages", "reported_tips", "insurance"], missing_fields: [], missing_field_count: 0,
            review_warnings: ["Register references were filled from the file name; edit them if the register has page numbers"],
            register_tieout: { source: "total_row", status: "matched", applied_to_pay_date: false },
            unmatched_employees: [{
              source_key: "pat stranger|", source_name: "Stranger, Pat", ssn_last4: null, reason: "No employee here has this name", candidate_employee_ids: [],
              rows: [{ period_key: "register-1", pay_date: "2026-10-15", paycheck: unmatchedPaycheck }],
            }],
          },
        },
        step: 0, tax_year: 2026, lock_version: 0, updated_at: "2026-12-07T02:00:00Z", updated_by_name: "Jordan Example",
      };
    }

    it("stays hidden while register import is off", async () => {
      open();
      await screen.findByText(/2 pay dates · 4 paychecks/);
      expect(screen.queryByRole("heading", { name: "Import a register file" })).toBeNull();
      expect(screen.queryByLabelText(IMPORT)).toBeNull();
    });

    it("downloads the Register CSV template", async () => {
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(importPage());
      const template = vi.spyOn(priorProviderHistoryApi, "registerTemplate").mockResolvedValue(new Blob(["start_date"], { type: "text/csv" }));
      const original = { createObjectURL: URL.createObjectURL, revokeObjectURL: URL.revokeObjectURL };
      const revokeObjectURL = vi.fn();
      Object.assign(URL, { createObjectURL: vi.fn(() => "blob:template"), revokeObjectURL });
      const click = vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(() => undefined);
      try {
        open();
        fireEvent.click(await screen.findByRole("button", { name: "Download Register CSV template" }));
        await waitFor(() => expect(click).toHaveBeenCalled());
        expect(template).toHaveBeenCalledTimes(1);
        expect(revokeObjectURL).toHaveBeenCalledWith("blob:template");
      } finally {
        Object.assign(URL, original);
      }
    });

    it("stages the file, lists what it left, adds unmatched paychecks through the server, then confirms zeros", async () => {
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(importPage());
      const importRegister = vi.spyOn(priorProviderHistoryApi, "importRegister").mockResolvedValue({ draft: importedDraft() });
      const resolved = importedDraft();
      const held = resolved.payload.register_import!.unmatched_employees[0].rows[0].paycheck;
      resolved.payload.periods[0].paychecks.push({ ...held, employee_id: 2, source_employee_name: "Ben Diaz" } as HistoryCheck);
      resolved.payload.register_import!.unmatched_employees = [];
      resolved.lock_version = 1;
      const resolve = vi.spyOn(priorProviderHistoryApi, "resolveUnmatched").mockResolvedValue({ draft: resolved });
      open();
      const file = new File(["employee_name,pay_date"], "register.csv", { type: "text/csv" });
      fireEvent.change(await screen.findByLabelText(IMPORT), { target: { files: [file] } });
      await screen.findByText("Imported 1 paycheck from register.csv. Review what the file left for you below before moving on.");
      expect(screen.getByText("1 pay date imported from register.csv. Check each one in Match registers.")).toBeTruthy();
      expect(screen.queryByText(/added by hand/)).toBeNull();
      expect(importRegister).toHaveBeenCalledWith(file, 2026, undefined, 0);
      const review = screen.getByRole("list", { name: "Import review" });
      expect(within(review).getByText(/1 employee doesn’t match anyone here/)).toBeTruthy();
      expect(within(review).getByText(/3 amounts are missing from the file\. Nothing was filled in as zero/)).toBeTruthy();
      expect(within(review).getByText(/The file has no SSN last four/)).toBeTruthy();
      expect(within(review).getByText(/matches all of its paychecks to the cent\. Check each pay date’s register totals/)).toBeTruthy();
      expect(screen.getByText(/1 paycheck staged/)).toBeTruthy();
      expect(within(screen.getByRole("complementary", { name: "What’s left" })).getByText("Add or leave out 1 unmatched employee from the imported register")).toBeTruthy();
      // Medicare wages come from the register, one paycheck at a time.
      expect(screen.getByText("Enter each paycheck’s amount from the register in Match registers.")).toBeTruthy();
      expect(screen.getAllByRole("button", { name: /Confirm 0\.00 on it/ })).toHaveLength(2);

      fireEvent.change(screen.getByLabelText("Employee for Stranger, Pat"), { target: { value: "1" } });
      fireEvent.click(screen.getByRole("button", { name: "Add paycheck" }));
      expect(await screen.findByText(/already has a paycheck on Oct 15, 2026/)).toBeTruthy();
      expect(resolve).not.toHaveBeenCalled();
      fireEvent.change(screen.getByLabelText("Employee for Stranger, Pat"), { target: { value: "2" } });
      fireEvent.click(screen.getByRole("button", { name: "Add paycheck" }));
      await waitFor(() => expect(within(review).getByText(/All 2 employees on the register matched/)).toBeTruthy());
      expect(resolve).toHaveBeenCalledWith(2026, 0, "pat stranger|", "add", 2);
      expect(screen.getByText(/2 paychecks staged/)).toBeTruthy();

      fireEvent.click(screen.getAllByRole("button", { name: /Confirm 0\.00 on/ })[0]);
      const dialog = await screen.findByRole("dialog");
      const confirmZero = within(dialog).getByRole("button", { name: "Confirm 0.00" }) as HTMLButtonElement;
      expect(confirmZero.disabled).toBe(true);
      fireEvent.click(within(dialog).getByRole("checkbox"));
      fireEvent.click(confirmZero);
      await waitFor(() => expect(within(review).getByText(/2 amounts are missing from the file/)).toBeTruthy());
      // Resolving an employee waits for the confirmed zero to be saved.
      expect(screen.getByText("Save your changes before importing a register or resolving its employees.")).toBeTruthy();
      fireEvent.click(screen.getByRole("button", { name: "Save progress" }));
      await waitFor(() => expect(priorProviderHistoryApi.saveDraft).toHaveBeenCalled());
      const saved = vi.mocked(priorProviderHistoryApi.saveDraft).mock.calls.at(-1)![0];
      // Only the confirmed field changed, and only where it was blank.
      expect(saved.periods[0].paychecks.map((row) => [row.employee_id, row.reported_tips, row.insurance])).toEqual([[1, "0.00", ""], [2, "0.0", "0.0"]]);
      expect(saved.periods[0].paychecks[0].medicare_taxable_wages).toBe("");
    });

    it("shows blank SSN cells, partly checked totals and an import where no one matched honestly", async () => {
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(importPage());
      const draft = importedDraft();
      const summary = draft.payload.register_import!;
      draft.payload.periods[0].paychecks = [];
      summary.paycheck_count = 0;
      summary.employee_count = 0;
      summary.missing_columns = [];
      summary.ssn_missing_count = 2;
      summary.register_tieout = {
        source: "total_row", status: "partial", applied_to_pay_date: false,
        checked: [{ pay_date: null, field: "gross_pay" }],
        unchecked: [{ pay_date: null, field: "net_pay", reason: "formula" }],
      };
      vi.spyOn(priorProviderHistoryApi, "importRegister").mockResolvedValue({ draft });
      open();
      fireEvent.change(await screen.findByLabelText(IMPORT), { target: { files: [new File(["x"], "register.xlsx")] } });
      await screen.findByText("Imported register.xlsx. None of its 2 paychecks matched this client’s employees yet; add them to employees below.");
      const review = screen.getByRole("list", { name: "Import review" });
      expect(within(review).getByText("No paychecks are staged yet. Amounts are checked once paychecks are added to employees.")).toBeTruthy();
      expect(within(review).getByText(/2 rows have no SSN last four in the file/)).toBeTruthy();
      expect(within(review).queryByText(/came from the file and matched the roster/)).toBeNull();
      expect(within(review).getByText(/1 Total row columns match all of their paychecks to the cent\. Not checked: Net pay/)).toBeTruthy();
      expect(within(review).queryByText(/Every staged paycheck amount has a value/)).toBeNull();
    });

    it("does not claim SSNs matched the roster when every row supplied SSN digits but an employee is unmatched", async () => {
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(importPage());
      const draft = importedDraft();
      const summary = draft.payload.register_import!;
      summary.missing_columns = [];
      summary.ssn_missing_count = 0;
      summary.unmatched_employees[0].ssn_last4 = "9999";
      vi.spyOn(priorProviderHistoryApi, "importRegister").mockResolvedValue({ draft });
      open();
      fireEvent.change(await screen.findByLabelText(IMPORT), { target: { files: [new File(["x"], "register.csv")] } });
      await screen.findByText(/Imported 1 paycheck from register\.csv/);
      const review = screen.getByRole("list", { name: "Import review" });
      expect(within(review).getByText("Every row supplied an SSN last four, but at least one didn’t match the roster. Resolve unmatched employees below.")).toBeTruthy();
      expect(within(review).queryByText("Every row’s SSN last four came from the file and matched the roster.")).toBeNull();
    });

    it("leaves an unmatched employee out through the server after confirming", async () => {
      const page = importPage();
      page.draft = importedDraft();
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(page);
      const after = importedDraft();
      after.payload.register_import!.unmatched_employees = [];
      after.lock_version = 1;
      const resolve = vi.spyOn(priorProviderHistoryApi, "resolveUnmatched").mockResolvedValue({ draft: after });
      open();
      fireEvent.click(await screen.findByRole("button", { name: "Leave out…" }));
      const dialog = await screen.findByRole("dialog");
      expect(within(dialog).getByText(/Leaving them\s+out is recorded with your name/)).toBeTruthy();
      fireEvent.click(within(dialog).getByRole("button", { name: "Leave out" }));
      await waitFor(() => expect(resolve).toHaveBeenCalledWith(2026, 0, "pat stranger|", "leave_out", undefined));
      await waitFor(() => expect(screen.queryByRole("list", { name: "Unmatched employees" })).toBeNull());
    });

    it("lists every problem in a refused file without saving anything", async () => {
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(importPage());
      vi.spyOn(priorProviderHistoryApi, "importRegister").mockRejectedValue(
        new ApiError("1 problem in the register file. Fix it and upload the file again", 422, undefined, { problems: ["Row 3 net_pay looks like a formula. Enter a plain amount like 1234.56"] })
      );
      open();
      fireEvent.change(await screen.findByLabelText(IMPORT), { target: { files: [new File(["x"], "register.csv")] } });
      const alert = await screen.findByText("1 problem in the register file. Fix it and upload the file again");
      expect(within(alert.closest("[role=alert]") as HTMLElement).getByText("Row 3 net_pay looks like a formula. Enter a plain amount like 1234.56")).toBeTruthy();
      expect(priorProviderHistoryApi.saveDraft).not.toHaveBeenCalled();
    });

    it("refuses other file types before uploading and asks before replacing pay dates already in the draft", async () => {
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(importPage(true));
      const importRegister = vi.spyOn(priorProviderHistoryApi, "importRegister").mockResolvedValue({ draft: importedDraft() });
      open();
      const input = await screen.findByLabelText(IMPORT);
      fireEvent.change(input, { target: { files: [new File(["x"], "register.pdf")] } });
      expect(screen.getByText("Choose a .csv or .xlsx file.")).toBeTruthy();
      fireEvent.change(input, { target: { files: [new File(["x"], "register.xlsx")] } });
      const dialog = await screen.findByRole("dialog");
      expect(within(dialog).getByText("Replace this draft’s pay dates?")).toBeTruthy();
      expect(importRegister).not.toHaveBeenCalled();
      fireEvent.click(within(dialog).getByRole("button", { name: "Replace and import" }));
      await waitFor(() => expect(importRegister).toHaveBeenCalledTimes(1));
    });

    it("waits for unsaved edits before importing", async () => {
      vi.mocked(priorProviderHistoryApi.get).mockResolvedValue(importPage());
      open();
      const input = (await screen.findByLabelText(IMPORT)) as HTMLInputElement;
      expect(input.disabled).toBe(false);
      fireEvent.change(screen.getByLabelText("Previous payroll provider"), { target: { value: "Provider" } });
      expect(screen.getByText("Save your changes before importing a register or resolving its employees.")).toBeTruthy();
      expect(input.disabled).toBe(true);
    });
  });
});

