import { useState, type ReactElement } from 'react';
import {
  ArrowRight,
  Building2,
  Check,
  CheckCircle2,
  ClipboardCheck,
  FileSpreadsheet,
  FileText,
  FolderOpen,
  History,
  Landmark,
  LockKeyhole,
  ShieldCheck,
  Smartphone,
  Users2,
} from 'lucide-react';
import { Link } from 'react-router';
import { useAuth } from '@/contexts/AuthContext';
import clientApprovePayrollImg from '@/assets/home/client-approve-payroll.webp';
import clientEmployeesPaySetupImg from '@/assets/home/client-employees-pay-setup.webp';
import clientPayPeriodFilesImg from '@/assets/home/client-pay-period-files.webp';
import employeeAppHomeImg from '@/assets/home/employee-app-home.webp';

interface PortalTab {
  id: 'files' | 'approve' | 'employees';
  label: string;
  shortLabel: string;
  eyebrow: string;
  heading: string;
  summary: string;
  points: readonly string[];
  image: string;
  imageWidth: number;
  imageHeight: number;
  imageCaption: string;
  imageAlt: string;
}

const portalTabs: readonly PortalTab[] = [
  {
    id: 'files',
    label: 'Send hours & files',
    shortLabel: 'Hours & files',
    eyebrow: 'Each pay period',
    heading: 'Send hours the way your business already tracks them.',
    summary:
      'Upload a Revel POS report, your own workbook, or Cornerstone’s ready-made Excel or CSV workbook if you do not use a POS.',
    points: [
      'Download a pre-filled Excel or CSV template for the pay period and upload it back when ready.',
      'Enter extra hours with the overtime split and note period-specific changes alongside your files.',
      'See status updates for every pay period instead of digging through email threads.',
    ],
    image: clientPayPeriodFilesImg,
    imageWidth: 1600,
    imageHeight: 1023,
    imageCaption: 'Harbor Finch Kitchen — Pay period files and workbook upload',
    imageAlt:
      'Cornerstone Payroll client portal showing Harbor Finch Kitchen pay period files with Excel and CSV workbook templates and upload controls (Demo data · all names fictional).',
  },
  {
    id: 'approve',
    label: 'Review & approve',
    shortLabel: 'Review & approve',
    eyebrow: 'Before payday',
    heading: 'Check the numbers and approve payroll in one place.',
    summary:
      'Cornerstone calculates Guam and federal taxes, then posts a payroll preview so owners and managers can verify totals before checks go out.',
    points: [
      'Review employee count, gross pay, net pay, and preview pay stubs for the exact revision.',
      'Approve the revision with one confirmation, or send a note to request changes before Cornerstone finalizes it.',
      'Keep every revision and approval decision tied to the pay period.',
    ],
    image: clientApprovePayrollImg,
    imageWidth: 1600,
    imageHeight: 1000,
    imageCaption: 'Harbor Finch Kitchen — Payroll preview review and approval',
    imageAlt:
      'Cornerstone Payroll client portal showing Harbor Finch Kitchen pay period Nov 8 to 21, 2026 ready for client review with gross pay, net pay, preview buttons, and Approve this revision control (Demo data · all names fictional).',
  },
  {
    id: 'employees',
    label: 'Employees & Pay setup',
    shortLabel: 'Employees',
    eyebrow: 'Client-managed option',
    heading: 'Let managers keep the roster current without risking an incomplete hire.',
    summary:
      'Businesses can let managers add, edit, terminate, and rehire employees directly. Cornerstone is notified and verifies changes afterwards.',
    points: [
      'The Pay setup checklist blocks someone from being paid until required items like tax ID, pay rate, and Form W-4 are complete.',
      'See who is ready to pay and what is missing at a glance.',
      'Cornerstone reviews updates after they are entered, with no waiting on pre-approval to add a new hire.',
    ],
    image: clientEmployeesPaySetupImg,
    imageWidth: 1600,
    imageHeight: 1000,
    imageCaption: 'Harbor Finch Market — Employee record with Pay setup checklist',
    imageAlt:
      'Cornerstone Payroll client portal showing fictional employee Jordan Sample at Harbor Finch Market with the Pay setup checklist indicating W-4 missing before they can be paid (Demo data · all names fictional).',
  },
];

const portalExtras = [
  {
    icon: FileText,
    title: 'Reports and pay stubs',
    body: 'Open pay-period registers, tax summaries, and employee pay stubs whenever you need them.',
  },
  {
    icon: FolderOpen,
    title: 'Shared documents',
    body: 'Keep company files and pay-period paperwork together with Cornerstone.',
  },
  {
    icon: Users2,
    title: 'Roles and departments',
    body: 'Organize your team by department and job role so hours and reports stay clear.',
  },
] as const;

const guamPayrollHighlights = [
  { label: 'W-2GU & Form 500', detail: 'Guam wage and withholding reporting' },
  { label: 'Federal Form 941 & 1099s', detail: 'Quarterly and year-end filing preparation' },
  { label: 'Checks & pay stubs', detail: 'Calculated and tied to every pay period' },
] as const;

const employeeAppPoints = [
  'Invite-based sign-up — employees join from an invitation sent for their employer.',
  'Pay stubs and W-2s on their phone, with dollar amounts hidden until tapped.',
  'Optional paperless delivery — paper copies continue unless an employee chooses paperless.',
  '“My job” details and employer-set help contacts right inside the app.',
  'Can be added to a phone’s Home Screen with no app store download required.',
] as const;

const controlItems = [
  {
    icon: LockKeyhole,
    title: 'Role-based access',
    body: 'Separate permissions for Cornerstone staff, client managers, and view-only client logins so each person sees only what their role needs.',
  },
  {
    icon: History,
    title: 'Audit history',
    body: 'Changes to employee records, pay runs, approvals, and settings stay recorded so you can trace what changed and when.',
  },
  {
    icon: ShieldCheck,
    title: 'Two-step sign-in',
    body: 'Two-step sign-in is built in for staff and manager accounts to add a verification code step alongside your password.',
  },
] as const;

export function PublicHome(): ReactElement {
  const { isAuthenticated, isLoading } = useAuth();
  const [activeTabId, setActiveTabId] = useState<PortalTab['id']>('files');
  const activeTab = portalTabs.find((tab) => tab.id === activeTabId) ?? portalTabs[0];

  return (
    <main className="min-h-screen bg-[#f8f6f1] text-neutral-950">
      <header className="sticky top-0 z-20 border-b border-neutral-900/10 bg-[#f8f6f1]/92 backdrop-blur-xl">
        <div className="mx-auto flex max-w-7xl items-center justify-between gap-4 px-5 py-3 sm:px-6 lg:px-8">
          <Link
            to="/"
            className="flex min-h-11 min-w-0 items-center gap-3 rounded-xl focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary-600"
          >
            <div className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl bg-primary-950 text-sm font-extrabold text-white shadow-sm shadow-primary-950/15">
              CP
            </div>
            <div className="min-w-0">
              <p className="font-display text-sm font-extrabold leading-tight tracking-tight text-primary-950">
                Cornerstone Payroll
              </p>
              <p className="truncate text-xs font-medium text-neutral-600">Guam payroll by Cornerstone Accounting</p>
            </div>
          </Link>

          <nav
            className="hidden items-center gap-6 text-sm font-semibold text-neutral-700 lg:flex"
            aria-label="Primary navigation"
          >
            <a href="#client-portal" className="py-2 transition-colors hover:text-primary-800">
              Client portal
            </a>
            <a href="#employee-app" className="py-2 transition-colors hover:text-primary-800">
              Employee app
            </a>
            <a href="#firm-and-controls" className="py-2 transition-colors hover:text-primary-800">
              Firm &amp; controls
            </a>
            <a href="#contact" className="py-2 transition-colors hover:text-primary-800">
              Contact
            </a>
          </nav>

          <div className="flex shrink-0 items-center gap-2">
            {isLoading ? (
              <span className="inline-flex min-h-11 items-center justify-center whitespace-nowrap rounded-full px-3 text-xs font-semibold text-neutral-600">
                Checking access
              </span>
            ) : isAuthenticated ? (
              <Link
                to="/app"
                className="inline-flex min-h-11 items-center justify-center whitespace-nowrap rounded-full bg-primary-950 px-5 text-sm font-bold text-white transition-colors hover:bg-primary-800"
              >
                Open App
              </Link>
            ) : (
              <Link
                to="/login"
                className="inline-flex min-h-11 items-center justify-center whitespace-nowrap rounded-full bg-primary-950 px-5 text-sm font-bold text-white transition-colors hover:bg-primary-800"
              >
                Sign In
              </Link>
            )}
          </div>
        </div>
      </header>

      <section id="workflow" className="relative overflow-hidden border-b border-neutral-900/10">
        <div
          aria-hidden="true"
          className="pointer-events-none absolute inset-0 bg-[radial-gradient(circle_at_10%_8%,rgba(29,95,210,0.11),transparent_34%),radial-gradient(circle_at_90%_12%,rgba(244,127,11,0.10),transparent_30%),linear-gradient(180deg,rgba(255,255,255,0.28),rgba(255,255,255,0.72))]"
        />
        <div className="relative mx-auto max-w-7xl px-5 py-8 sm:px-6 sm:py-14 lg:px-8 lg:py-16">
          <div className="grid items-center gap-8 lg:grid-cols-[minmax(0,1fr)_minmax(0,1.04fr)] lg:gap-12">
            <div className="max-w-2xl">
              <p className="inline-flex items-center gap-2 rounded-full border border-primary-200 bg-white/85 px-3.5 py-1.5 text-xs font-bold text-primary-900 shadow-xs">
                <Landmark className="h-3.5 w-3.5 text-primary-700" aria-hidden="true" />
                Guam payroll · Run by Cornerstone Accounting
              </p>

              <h1 className="mt-4 font-display text-3xl font-extrabold leading-[1.1] tracking-tight text-primary-950 text-balance sm:text-5xl">
                Send hours, review payroll, and keep every pay period in one place.
              </h1>

              <p className="mt-4 text-base leading-7 text-neutral-700 sm:mt-5 sm:text-lg sm:leading-8">
                Cornerstone Accounting runs payroll for Guam businesses—pay runs, checks, pay stubs, W-2GU, Federal
                Form 941, Form 500, 1099s, and year-end filing preparation—on this platform built by Shimizu Technology.
              </p>

              <div className="mt-6 flex flex-col gap-3 sm:flex-row sm:flex-wrap sm:items-center">
                {isAuthenticated ? (
                  <Link
                    to="/app"
                    className="inline-flex min-h-11 items-center justify-center gap-2 rounded-full bg-primary-950 px-6 py-3 text-sm font-bold text-white shadow-md shadow-primary-950/15 transition-colors hover:bg-primary-800"
                  >
                    Open App
                    <ArrowRight className="h-4 w-4" aria-hidden="true" />
                  </Link>
                ) : (
                  <Link
                    to="/login"
                    className="inline-flex min-h-11 items-center justify-center gap-2 rounded-full bg-primary-950 px-6 py-3 text-sm font-bold text-white shadow-md shadow-primary-950/15 transition-colors hover:bg-primary-800"
                  >
                    Sign in to the portal
                    <ArrowRight className="h-4 w-4" aria-hidden="true" />
                  </Link>
                )}

                <a
                  href="#client-portal"
                  className="inline-flex min-h-11 items-center justify-center gap-2 rounded-full border border-neutral-300 bg-white/85 px-6 py-3 text-sm font-bold text-neutral-900 transition-colors hover:border-primary-300 hover:text-primary-800"
                >
                  See how it works
                  <ArrowRight className="h-4 w-4" aria-hidden="true" />
                </a>
              </div>

              <p className="mt-4 text-sm leading-6 text-neutral-600">
                For business owners, managers, and Cornerstone staff. Employees sign in at their employer’s own Employee
                App link —{' '}
                <a href="#employee-app" className="font-semibold text-primary-800 underline underline-offset-4 hover:text-primary-950">
                  see Employee App details
                </a>
                .
              </p>
            </div>

            <figure className="hidden lg:block">
              <div className="overflow-hidden rounded-2xl border border-neutral-900/12 bg-white shadow-2xl shadow-primary-950/10">
                <div className="flex items-center justify-between gap-3 border-b border-neutral-200 bg-neutral-50 px-4 py-2.5">
                  <div className="flex items-center gap-1.5" aria-hidden="true">
                    <span className="h-2.5 w-2.5 rounded-full bg-neutral-300" />
                    <span className="h-2.5 w-2.5 rounded-full bg-neutral-300" />
                    <span className="h-2.5 w-2.5 rounded-full bg-neutral-300" />
                  </div>
                  <span className="text-xs font-semibold text-neutral-600">Client portal · Review &amp; approve payroll</span>
                  <span className="rounded-full border border-primary-200 bg-primary-50 px-2.5 py-0.5 text-[11px] font-bold text-primary-900">
                    Demo data
                  </span>
                </div>
                <img
                  src={clientApprovePayrollImg}
                  width={1600}
                  height={1000}
                  alt="Cornerstone Payroll client portal showing Harbor Finch Kitchen payroll review with employee count, gross pay, net pay, preview buttons, and Approve this revision control (Demo data · all names fictional)."
                  className="block h-auto w-full"
                />
              </div>
              <figcaption className="mt-2.5 flex flex-wrap items-center justify-between gap-2 text-xs text-neutral-600">
                <span>Harbor Finch Kitchen — Review preview before payroll is finalized</span>
                <span className="font-semibold text-neutral-700">Demo data · all names fictional</span>
              </figcaption>
            </figure>
          </div>

          <dl
            className="mt-8 grid gap-3 border-t border-neutral-900/10 pt-6 sm:grid-cols-3 lg:mt-10"
            aria-label="Guam payroll coverage"
          >
            {guamPayrollHighlights.map((item) => (
              <div
                key={item.label}
                className="rounded-xl border border-neutral-900/8 bg-white/75 px-4 py-3 shadow-2xs"
              >
                <dt className="font-display text-base font-extrabold text-primary-950">{item.label}</dt>
                <dd className="mt-0.5 text-sm text-neutral-600">{item.detail}</dd>
              </div>
            ))}
          </dl>
        </div>
      </section>

      <section id="client-portal" className="bg-white px-5 py-14 sm:px-6 sm:py-18 lg:px-8">
        <div className="mx-auto max-w-7xl">
          <div className="max-w-3xl">
            <p className="text-xs font-extrabold uppercase tracking-[0.12em] text-primary-700">Client portal</p>
            <h2 className="mt-2 font-display text-2xl font-extrabold tracking-tight text-primary-950 text-balance sm:text-4xl">
              Built for business owners and managers on payroll week.
            </h2>
            <p className="mt-3 text-base leading-7 text-neutral-700">
              Send hours, review previews, and keep employee records up to date in the same workspace Cornerstone uses to
              run your payroll.
            </p>
          </div>

          <div
            role="tablist"
            aria-label="Client portal workflows"
            className="mt-8 flex flex-wrap gap-2 border-b border-neutral-200 pb-4"
          >
            {portalTabs.map((tab, index) => {
              const selected = tab.id === activeTab.id;
              return (
                <button
                  key={tab.id}
                  type="button"
                  role="tab"
                  id={`portal-tab-${tab.id}`}
                  aria-selected={selected}
                  aria-controls={`portal-panel-${tab.id}`}
                  tabIndex={selected ? 0 : -1}
                  onClick={() => setActiveTabId(tab.id)}
                  onKeyDown={(event) => {
                    let nextIndex: number | null = null;
                    if (event.key === 'ArrowRight') nextIndex = (index + 1) % portalTabs.length;
                    else if (event.key === 'ArrowLeft') nextIndex = (index - 1 + portalTabs.length) % portalTabs.length;
                    else if (event.key === 'Home') nextIndex = 0;
                    else if (event.key === 'End') nextIndex = portalTabs.length - 1;
                    if (nextIndex === null) return;
                    event.preventDefault();
                    const nextTab = portalTabs[nextIndex];
                    setActiveTabId(nextTab.id);
                    document.getElementById(`portal-tab-${nextTab.id}`)?.focus();
                  }}
                  className={`inline-flex min-h-11 items-center gap-2 rounded-full px-4 py-2 text-sm font-bold transition-colors ${
                    selected
                      ? 'bg-primary-950 text-white shadow-xs'
                      : 'border border-neutral-300 bg-neutral-50 text-neutral-800 hover:border-primary-300 hover:bg-primary-50/60 hover:text-primary-900'
                  }`}
                >
                  {tab.id === 'files' && <FileSpreadsheet className="h-4 w-4" aria-hidden="true" />}
                  {tab.id === 'approve' && <CheckCircle2 className="h-4 w-4" aria-hidden="true" />}
                  {tab.id === 'employees' && <ClipboardCheck className="h-4 w-4" aria-hidden="true" />}
                  <span className="sm:hidden">{tab.shortLabel}</span>
                  <span className="hidden sm:inline">{tab.label}</span>
                </button>
              );
            })}
          </div>

          <div
            role="tabpanel"
            id={`portal-panel-${activeTab.id}`}
            aria-labelledby={`portal-tab-${activeTab.id}`}
            className="mt-8 grid items-start gap-8 lg:grid-cols-[minmax(0,0.82fr)_minmax(0,1.18fr)] lg:gap-10"
          >
            <div>
              <p className="text-xs font-extrabold uppercase tracking-[0.1em] text-accent-700">{activeTab.eyebrow}</p>
              <h3 className="mt-2 font-display text-2xl font-extrabold tracking-tight text-neutral-950">
                {activeTab.heading}
              </h3>
              <p className="mt-3 text-base leading-7 text-neutral-700">{activeTab.summary}</p>
              <ul className="mt-5 space-y-3">
                {activeTab.points.map((point) => (
                  <li key={point} className="flex items-start gap-3 text-sm leading-6 text-neutral-700">
                    <span
                      className="mt-1 flex h-5 w-5 shrink-0 items-center justify-center rounded-full bg-primary-50 text-primary-700 ring-1 ring-primary-200"
                      aria-hidden="true"
                    >
                      <Check className="h-3.5 w-3.5" />
                    </span>
                    <span>{point}</span>
                  </li>
                ))}
              </ul>
            </div>

            <figure>
              <div className="overflow-hidden rounded-2xl border border-neutral-200 bg-neutral-50 shadow-lg shadow-neutral-900/5">
                <img
                  src={activeTab.image}
                  width={activeTab.imageWidth}
                  height={activeTab.imageHeight}
                  alt={activeTab.imageAlt}
                  className="block h-auto w-full"
                />
              </div>
              <figcaption className="mt-2.5 flex flex-wrap items-center justify-between gap-2 text-xs text-neutral-600">
                <span>{activeTab.imageCaption}</span>
                <span className="font-semibold text-neutral-700">Demo data · all names fictional</span>
              </figcaption>
            </figure>
          </div>

          <div className="mt-12 grid gap-4 border-t border-neutral-200 pt-10 md:grid-cols-3">
            {portalExtras.map((item) => {
              const Icon = item.icon;
              return (
                <article key={item.title} className="rounded-2xl border border-neutral-200 bg-neutral-50/70 p-5">
                  <div className="flex h-10 w-10 items-center justify-center rounded-xl bg-white text-primary-800 ring-1 ring-neutral-200">
                    <Icon className="h-5 w-5" aria-hidden="true" />
                  </div>
                  <h3 className="mt-4 font-display text-base font-extrabold text-neutral-950">{item.title}</h3>
                  <p className="mt-1.5 text-sm leading-6 text-neutral-700">{item.body}</p>
                </article>
              );
            })}
          </div>
        </div>
      </section>

      <section id="employee-app" className="border-y border-neutral-900/10 bg-[#f8f6f1] px-5 py-14 sm:px-6 sm:py-18 lg:px-8">
        <div className="mx-auto grid max-w-7xl items-center gap-10 lg:grid-cols-[minmax(0,1.15fr)_minmax(280px,0.72fr)] lg:gap-14">
          <div>
            <p className="inline-flex items-center gap-2 text-xs font-extrabold uppercase tracking-[0.12em] text-primary-700">
              <Smartphone className="h-4 w-4" aria-hidden="true" />
              Employee app
            </p>
            <h2 className="mt-2 font-display text-2xl font-extrabold tracking-tight text-primary-950 text-balance sm:text-4xl">
              Pay stubs and W-2s on your company’s own web address.
            </h2>
            <p className="mt-3 max-w-2xl text-base leading-7 text-neutral-700">
              When an employer turns on the Employee App, their team gets a mobile web app branded with the company’s
              own logo and web address.
            </p>

            <ul className="mt-6 space-y-3">
              {employeeAppPoints.map((point) => (
                <li key={point} className="flex items-start gap-3 text-sm leading-6 text-neutral-800 sm:text-base">
                  <span
                    className="mt-1 flex h-5 w-5 shrink-0 items-center justify-center rounded-full bg-white text-primary-800 ring-1 ring-primary-200"
                    aria-hidden="true"
                  >
                    <Check className="h-3.5 w-3.5" />
                  </span>
                  <span>{point}</span>
                </li>
              ))}
            </ul>

            <div className="mt-7 rounded-2xl border border-primary-200 bg-white p-4 sm:p-5">
              <p className="font-display text-sm font-extrabold text-primary-950">Looking for your pay stub?</p>
              <p className="mt-1 text-sm leading-6 text-neutral-700">
                Employees do not sign in on this page. Open the link from your employer or your invitation email to sign
                in to your company’s Employee App. If you need a new invite, ask your manager or employer contact.
              </p>
            </div>
          </div>

          <figure className="mx-auto w-full max-w-[300px] sm:max-w-[320px]">
            <div className="rounded-[2.25rem] border border-neutral-900/15 bg-neutral-900 p-2.5 shadow-2xl shadow-primary-950/15">
              <div className="overflow-hidden rounded-[1.7rem] bg-white">
                <img
                  src={employeeAppHomeImg}
                  width={760}
                  height={1587}
                  loading="lazy"
                  alt="Harbor Finch Employee App home screen on a phone showing Demo marker, Next payday, Latest pay with amounts hidden until tapped, View pay stub button, and bottom navigation for Home, Pay, Tax forms, My info, and Help (Demo data · all names fictional)."
                  className="block h-auto w-full"
                />
              </div>
            </div>
            <figcaption className="mt-3 text-center text-xs leading-5 text-neutral-600">
              Harbor Finch Employee App (amounts hidden by default)
              <span className="block font-semibold text-neutral-700">Demo data · all names fictional</span>
            </figcaption>
          </figure>
        </div>
      </section>

      <section id="firm-and-controls" className="bg-white px-5 py-14 sm:px-6 sm:py-18 lg:px-8">
        <div className="mx-auto max-w-7xl space-y-12">
          <div className="grid gap-6 rounded-2xl border border-neutral-200 bg-neutral-50/80 p-6 sm:p-8 lg:grid-cols-[minmax(0,1fr)_minmax(0,1fr)] lg:items-center">
            <div>
              <p className="inline-flex items-center gap-2 text-xs font-extrabold uppercase tracking-[0.12em] text-primary-700">
                <Building2 className="h-4 w-4" aria-hidden="true" />
                For Cornerstone Accounting staff
              </p>
              <h2 className="mt-2 font-display text-2xl font-extrabold tracking-tight text-primary-950 sm:text-3xl">
                Guam payroll operations from intake to year-end preparation.
              </h2>
            </div>
            <div className="space-y-3 text-sm leading-6 text-neutral-700 sm:text-base sm:leading-7">
              <p>
                Cornerstone staff manage multiple Guam clients in one workspace: import submitted hours, calculate pay
                runs with Guam and federal taxes, verify client-entered employee updates, issue checks and pay stubs, and
                keep reports attached to each period.
              </p>
              <p>
                Filing workflows cover W-2GU, Federal Form 941, Form 500, 1099s, and year-end filing preparation without
                splitting records across disconnected spreadsheets.
              </p>
            </div>
          </div>

          <div>
            <div className="max-w-2xl">
              <p className="text-xs font-extrabold uppercase tracking-[0.12em] text-primary-700">Access &amp; controls</p>
              <h2 className="mt-2 font-display text-2xl font-extrabold tracking-tight text-primary-950 sm:text-3xl">
                Account controls built for payroll records.
              </h2>
            </div>

            <div className="mt-6 grid gap-4 md:grid-cols-3">
              {controlItems.map((item) => {
                const Icon = item.icon;
                return (
                  <article key={item.title} className="rounded-2xl border border-neutral-200 bg-white p-5">
                    <div className="flex h-10 w-10 items-center justify-center rounded-xl bg-primary-50 text-primary-800 ring-1 ring-primary-100">
                      <Icon className="h-5 w-5" aria-hidden="true" />
                    </div>
                    <h3 className="mt-4 font-display text-base font-extrabold text-neutral-950">{item.title}</h3>
                    <p className="mt-2 text-sm leading-6 text-neutral-700">{item.body}</p>
                  </article>
                );
              })}
            </div>
          </div>
        </div>
      </section>

      <footer id="contact" className="bg-primary-950 px-5 py-14 text-white sm:px-6 lg:px-8">
        <div className="mx-auto max-w-7xl">
          <div className="grid gap-5 md:grid-cols-2">
            <div className="rounded-2xl border border-white/12 bg-white/[0.06] p-6">
              <p className="text-xs font-extrabold uppercase tracking-[0.1em] text-accent-200">Payroll services</p>
              <h2 className="mt-2.5 font-display text-2xl font-extrabold text-white">
                Cornerstone Accounting and Business Management
              </h2>
              <p className="mt-2.5 text-sm leading-6 text-primary-100/85">
                Questions about payroll service, onboarding a Guam business, or pay-run processing.
              </p>
              <div className="mt-5 space-y-2 text-sm font-semibold text-white">
                <a
                  href="https://cornerstone-accounting.tax"
                  target="_blank"
                  rel="noreferrer"
                  className="inline-flex min-h-11 items-center underline decoration-white/30 underline-offset-4 transition-colors hover:text-accent-200 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-accent-200"
                >
                  cornerstone-accounting.tax
                </a>
                <p>
                  <a
                    href="tel:6714828671"
                    className="inline-flex min-h-11 items-center transition-colors hover:text-accent-200 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-accent-200"
                  >
                    671-482-8671
                  </a>
                </p>
              </div>
            </div>

            <div className="rounded-2xl border border-white/12 bg-white/[0.06] p-6">
              <p className="text-xs font-extrabold uppercase tracking-[0.1em] text-accent-200">Platform &amp; support</p>
              <h2 className="mt-2.5 font-display text-2xl font-extrabold text-white">Shimizu Technology</h2>
              <p className="mt-2.5 text-sm leading-6 text-primary-100/85">
                Platform inquiries and technical support for the Cornerstone Payroll software.
              </p>
              <dl className="mt-5 space-y-2 text-sm">
                <div className="flex flex-wrap items-baseline gap-x-2">
                  <dt className="text-primary-100/75">Platform questions:</dt>
                  <dd>
                    <a
                      href="mailto:hello@shimizu-technology.com"
                      className="inline-flex min-h-11 items-center font-semibold text-white underline decoration-white/30 underline-offset-4 transition-colors hover:text-accent-200 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-accent-200"
                    >
                      hello@shimizu-technology.com
                    </a>
                  </dd>
                </div>
                <div className="flex flex-wrap items-baseline gap-x-2">
                  <dt className="text-primary-100/75">App support:</dt>
                  <dd>
                    <a
                      href="mailto:support@shimizu-technology.com"
                      className="inline-flex min-h-11 items-center font-semibold text-white underline decoration-white/30 underline-offset-4 transition-colors hover:text-accent-200 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-accent-200"
                    >
                      support@shimizu-technology.com
                    </a>
                  </dd>
                </div>
                <div className="flex flex-wrap items-baseline gap-x-4 pt-1 font-semibold text-white">
                  <a
                    href="https://shimizu-technology.com"
                    target="_blank"
                    rel="noreferrer"
                    className="inline-flex min-h-11 items-center underline decoration-white/30 underline-offset-4 transition-colors hover:text-accent-200 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-accent-200"
                  >
                    shimizu-technology.com
                  </a>
                  <a
                    href="tel:6714830219"
                    className="inline-flex min-h-11 items-center transition-colors hover:text-accent-200 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-accent-200"
                  >
                    671-483-0219
                  </a>
                </div>
              </dl>
            </div>
          </div>

          <nav
            aria-label="Legal"
            className="mt-8 flex flex-wrap items-center gap-x-6 gap-y-2 border-t border-white/10 pt-6 text-sm font-semibold text-primary-100/85"
          >
            <Link
              to="/privacy"
              className="inline-flex min-h-11 items-center transition-colors hover:text-accent-200 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-accent-200"
            >
              Privacy Policy
            </Link>
            <Link
              to="/terms"
              className="inline-flex min-h-11 items-center transition-colors hover:text-accent-200 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-accent-200"
            >
              Terms of Service
            </Link>
          </nav>
        </div>
      </footer>
    </main>
  );
}
