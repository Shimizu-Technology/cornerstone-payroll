import type { ReactElement } from 'react';
import {
  ArrowRight,
  ArrowUpRight,
  Building2,
  Check,
  CheckCircle2,
  FileSpreadsheet,
  FolderOpen,
  History,
  Landmark,
  Link2,
  LockKeyhole,
  Mail,
  Phone,
  ShieldCheck,
  Smartphone,
  Users2,
} from 'lucide-react';
import { Link } from 'react-router';
import employeeAppHomeImg from '@/assets/home/employee-app-home-masked.webp';
import { useAuth } from '@/contexts/AuthContext';

const guamPayrollScope = [
  {
    title: 'W-2GU & Form 500',
    detail: 'Guam wage and withholding reporting',
  },
  {
    title: 'Federal Form 941 & 1099s',
    detail: 'Quarterly and year-end filing preparation',
  },
  {
    title: 'Checks & pay stubs',
    detail: 'Calculated and tied to every pay period',
  },
] as const;

const clientPortalCapabilities = [
  {
    icon: FileSpreadsheet,
    title: 'Hours & payroll inputs',
    body: 'Submit pay-period hours from your POS exports, spreadsheets, or Cornerstone’s standard files in one place.',
  },
  {
    icon: CheckCircle2,
    title: 'Pre-payday review & confirmation',
    body: 'Cornerstone calculates Guam and federal taxes and shares totals for your confirmation before checks are issued.',
  },
  {
    icon: Users2,
    title: 'Roster updates with firm oversight',
    body: 'Businesses that choose manager access can keep employee records current while Cornerstone verifies changes.',
  },
  {
    icon: FolderOpen,
    title: 'Reports, pay stubs & shared documents',
    body: 'Pay-period registers, tax summaries, pay stubs, and company documents stay organized together by pay period.',
  },
] as const;

const employeeAppPoints = [
  'Invite-based access tied to each employer.',
  'Pay stubs and W-2s on a phone, with dollar amounts hidden until tapped.',
  'Optional paperless delivery — paper copies continue unless an employee chooses paperless.',
  'Job details and employer-set help contacts in one place.',
  'Addable to a phone’s Home Screen with no app store download required.',
] as const;

const employeeAppTraits = [
  { label: 'Web address', value: 'Your employer’s own link' },
  { label: 'Access', value: 'By employer invitation' },
  { label: 'Delivery', value: 'Mobile web · No app store' },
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
    body: 'Two-step sign-in is rolling out for staff and manager accounts, adding a verification code step alongside your password.',
  },
] as const;

function BrandMonolithPattern(): ReactElement {
  return (
    <svg
      aria-hidden="true"
      viewBox="0 0 480 420"
      fill="none"
      preserveAspectRatio="xMaxYMin slice"
      className="pointer-events-none absolute inset-0 h-full w-full"
    >
      <path d="M312 0V148H480" stroke="white" strokeOpacity="0.1" strokeWidth="1" />
      <path d="M356 0V104H480" stroke="#ffd889" strokeOpacity="0.28" strokeWidth="1.25" />
      <path d="M400 0V60H480" stroke="#f47f0b" strokeOpacity="0.45" strokeWidth="1.5" />
      <circle cx="480" cy="420" r="210" stroke="white" strokeOpacity="0.06" strokeWidth="1" />
      <circle cx="480" cy="420" r="145" stroke="#8fbfff" strokeOpacity="0.1" strokeWidth="1" />
      <rect x="348" y="96" width="16" height="16" fill="#f47f0b" fillOpacity="0.28" />
    </svg>
  );
}

export function PublicHome(): ReactElement {
  const { isAuthenticated, isLoading } = useAuth();

  return (
    <div className="min-h-screen bg-[#f8f6f1] text-neutral-950">
      <a
        href="#main-content"
        className="sr-only focus:not-sr-only focus:fixed focus:top-3 focus:left-3 focus:z-50 focus:rounded-lg focus:bg-primary-950 focus:px-4 focus:py-2 focus:text-sm font-bold focus:text-white"
      >
        Skip to main content
      </a>

      <header className="sticky top-0 z-20 border-b border-neutral-900/10 bg-[#f8f6f1]/92 backdrop-blur-xl">
        <div className="mx-auto flex max-w-7xl items-center justify-between gap-3 px-4 py-3 sm:gap-4 sm:px-6 lg:px-8">
          <Link
            to="/"
            className="flex min-h-11 min-w-0 items-center gap-2.5 rounded-xl focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary-600 sm:gap-3"
          >
            <div className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl bg-primary-950 text-sm font-extrabold text-white shadow-sm shadow-primary-950/15">
              CP
            </div>
            <div className="min-w-0">
              <p className="font-display text-sm font-extrabold leading-tight tracking-tight text-primary-950">
                Cornerstone Payroll
              </p>
              <p className="truncate text-[11px] font-medium text-neutral-600 sm:text-xs">
                Guam payroll by Cornerstone Accounting
              </p>
            </div>
          </Link>

          <nav
            className="hidden items-center gap-6 text-sm font-semibold text-neutral-700 lg:flex"
            aria-label="Primary navigation"
          >
            <a href="#client-portal" className="inline-flex min-h-11 items-center transition-colors hover:text-primary-800">
              Client portal
            </a>
            <a href="#employee-app" className="inline-flex min-h-11 items-center transition-colors hover:text-primary-800">
              Employee app
            </a>
            <a href="#controls" className="inline-flex min-h-11 items-center transition-colors hover:text-primary-800">
              Firm &amp; controls
            </a>
            <a href="#contact" className="inline-flex min-h-11 items-center transition-colors hover:text-primary-800">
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
                className="inline-flex min-h-11 items-center justify-center whitespace-nowrap rounded-full bg-primary-950 px-4 text-sm font-bold text-white transition-colors hover:bg-primary-800 sm:px-5"
              >
                Open App
              </Link>
            ) : (
              <Link
                to="/login"
                className="inline-flex min-h-11 items-center justify-center whitespace-nowrap rounded-full bg-primary-950 px-4 text-sm font-bold text-white transition-colors hover:bg-primary-800 sm:px-5"
              >
                Sign In
              </Link>
            )}
          </div>
        </div>
      </header>

      <main id="main-content">
        <section id="overview" className="relative overflow-hidden border-b border-neutral-900/10">
          <div
            aria-hidden="true"
            className="pointer-events-none absolute inset-0 bg-[radial-gradient(circle_at_10%_8%,rgba(29,95,210,0.10),transparent_34%),radial-gradient(circle_at_90%_12%,rgba(244,127,11,0.09),transparent_30%),linear-gradient(180deg,rgba(255,255,255,0.28),rgba(255,255,255,0.72))]"
          />
          <div className="relative mx-auto max-w-7xl px-5 py-6 sm:px-6 sm:py-14 lg:px-8 lg:py-18">
            <div className="grid items-center gap-5 lg:grid-cols-[minmax(0,1.08fr)_minmax(0,0.92fr)] lg:gap-14">
              <div className="max-w-2xl">
                <p className="inline-flex items-center gap-2 rounded-full border border-primary-200 bg-white/85 px-3.5 py-1.5 text-xs font-bold text-primary-900 shadow-2xs">
                  <Landmark className="h-3.5 w-3.5 text-primary-700" aria-hidden="true" />
                  Guam payroll · Run by Cornerstone Accounting
                </p>

                <h1 className="mt-3 font-display text-[1.75rem] font-extrabold leading-[1.1] tracking-tight text-primary-950 text-balance sm:mt-4 sm:text-5xl">
                  Payroll for Guam businesses, run by Cornerstone Accounting.
                </h1>

                <p className="mt-3 text-base leading-6 text-neutral-700 sm:mt-5 sm:text-lg sm:leading-8">
                  Cornerstone Accounting runs full-service Guam payroll—pay runs, checks, pay stubs, W-2GU, Federal
                  Form 941, Form 500, 1099s, and year-end filing preparation—on a dedicated platform built by Shimizu
                  Technology.
                </p>

                <div className="mt-5 flex flex-col gap-2.5 sm:mt-6 sm:flex-row sm:flex-wrap sm:items-center sm:gap-3">
                  {isAuthenticated ? (
                    <Link
                      to="/app"
                      className="inline-flex min-h-11 items-center justify-center gap-2 rounded-full bg-primary-950 px-6 py-2.5 text-sm font-bold text-white shadow-md shadow-primary-950/15 transition-colors hover:bg-primary-800 sm:py-3"
                    >
                      Open App
                      <ArrowRight className="h-4 w-4" aria-hidden="true" />
                    </Link>
                  ) : (
                    <Link
                      to="/login"
                      className="inline-flex min-h-11 items-center justify-center gap-2 rounded-full bg-primary-950 px-6 py-2.5 text-sm font-bold text-white shadow-md shadow-primary-950/15 transition-colors hover:bg-primary-800 sm:py-3"
                    >
                      Sign in to the portal
                      <ArrowRight className="h-4 w-4" aria-hidden="true" />
                    </Link>
                  )}

                  <a
                    href="#contact"
                    className="inline-flex min-h-11 items-center justify-center gap-2 rounded-full border border-neutral-300 bg-white/90 px-6 py-2.5 text-sm font-bold text-neutral-900 transition-colors hover:border-primary-300 hover:text-primary-800 sm:py-3"
                  >
                    Ask about payroll for your business
                    <ArrowRight className="h-4 w-4" aria-hidden="true" />
                  </a>
                </div>

                <p className="mt-3 text-sm leading-6 text-neutral-600 sm:mt-4">
                  For business owners, managers, and Cornerstone staff. Employees sign in at their employer’s own
                  Employee App link —{' '}
                  <a
                    href="#employee-app"
                    className="font-semibold text-primary-800 underline underline-offset-4 hover:text-primary-950"
                  >
                    see Employee App details
                  </a>
                  .
                </p>
              </div>

              <aside
                aria-label="Guam payroll coverage"
                className="relative overflow-hidden rounded-3xl bg-primary-950 p-5 text-white shadow-xl shadow-primary-950/15 sm:p-8"
              >
                <BrandMonolithPattern />
                <div className="relative">
                  <div className="flex items-center gap-3">
                    <span className="h-2.5 w-2.5 shrink-0 rounded-xs bg-accent-400" aria-hidden="true" />
                    <p className="text-xs font-extrabold uppercase tracking-[0.14em] text-accent-200">
                      Guam &amp; federal scope
                    </p>
                  </div>

                  <dl className="mt-3.5 divide-y divide-white/12 sm:mt-6">
                    {guamPayrollScope.map((item) => (
                      <div key={item.title} className="py-2.5 first:pt-0 last:pb-0 sm:py-4">
                        <dt className="font-display text-base font-extrabold tracking-tight text-white sm:text-xl">
                          {item.title}
                        </dt>
                        <dd className="mt-0.5 text-sm leading-5 text-primary-100/85 sm:mt-1 sm:leading-6">
                          {item.detail}
                        </dd>
                      </div>
                    ))}
                  </dl>

                  <div className="mt-3.5 flex flex-wrap items-center justify-between gap-x-4 gap-y-1 border-t border-white/12 pt-3.5 text-xs font-semibold text-primary-100/80 sm:mt-6 sm:pt-5">
                    <span>Cornerstone Accounting · Guam</span>
                    <span className="text-accent-200">Live walkthroughs by request</span>
                  </div>
                </div>
              </aside>
            </div>
          </div>
        </section>

        <section id="client-portal" className="bg-white px-5 py-14 sm:px-6 sm:py-20 lg:px-8">
          <div className="mx-auto grid max-w-7xl gap-10 lg:grid-cols-[minmax(0,0.78fr)_minmax(0,1.22fr)] lg:gap-16">
            <div className="max-w-xl">
              <p className="text-xs font-extrabold uppercase tracking-[0.14em] text-primary-700">Client portal</p>
              <h2 className="mt-2.5 font-display text-2xl font-extrabold tracking-tight text-primary-950 text-balance sm:text-4xl">
                A shared workspace for business owners and managers.
              </h2>
              <p className="mt-4 text-base leading-7 text-neutral-700">
                Stay in sync with Cornerstone Accounting each pay period—from sending hours to confirming payroll and
                keeping records together—without chasing files across email threads.
              </p>

              <div className="mt-7 border-l-2 border-accent-500 bg-[#f8f6f1] px-4 py-3.5">
                <p className="text-sm leading-6 text-neutral-800">
                  Want to see the portal for your business? Cornerstone Accounting walks prospective clients through
                  the service directly during a live demonstration.
                </p>
                <a
                  href="#contact"
                  className="mt-2 inline-flex min-h-11 items-center gap-1.5 text-sm font-bold text-primary-800 underline decoration-primary-300 underline-offset-4 transition-colors hover:text-primary-950"
                >
                  Contact Cornerstone Accounting
                  <ArrowRight className="h-4 w-4" aria-hidden="true" />
                </a>
              </div>
            </div>

            <div className="divide-y divide-neutral-200 border-t border-neutral-200 lg:border-t-0">
              {clientPortalCapabilities.map((item) => {
                const Icon = item.icon;
                return (
                  <article
                    key={item.title}
                    className="grid gap-3 py-6 first:pt-6 last:pb-0 sm:grid-cols-[auto_minmax(0,1fr)] sm:gap-5 lg:first:pt-0"
                  >
                    <div className="flex h-11 w-11 shrink-0 items-center justify-center rounded-xl bg-primary-50 text-primary-800 ring-1 ring-primary-100">
                      <Icon className="h-5 w-5" aria-hidden="true" />
                    </div>
                    <div>
                      <h3 className="font-display text-lg font-extrabold tracking-tight text-neutral-950">
                        {item.title}
                      </h3>
                      <p className="mt-1.5 text-sm leading-6 text-neutral-700 sm:text-base sm:leading-7">{item.body}</p>
                    </div>
                  </article>
                );
              })}
            </div>
          </div>
        </section>

        <section
          id="employee-app"
          className="border-y border-neutral-900/10 bg-[#f8f6f1] px-5 py-14 sm:px-6 sm:py-20 lg:px-8"
        >
          <div className="mx-auto grid max-w-7xl gap-8 lg:grid-cols-[minmax(0,1.2fr)_minmax(290px,340px)] lg:grid-rows-[auto_1fr] lg:items-start lg:gap-x-14 lg:gap-y-8">
            <div className="lg:col-start-1 lg:row-start-1">
              <p className="inline-flex items-center gap-2 text-xs font-extrabold uppercase tracking-[0.14em] text-primary-700">
                <Smartphone className="h-4 w-4" aria-hidden="true" />
                Employee app
              </p>
              <h2 className="mt-2.5 font-display text-2xl font-extrabold tracking-tight text-primary-950 text-balance sm:text-4xl">
                Pay stubs and W-2s at your company’s own web address.
              </h2>
              <p className="mt-3 max-w-2xl text-base leading-7 text-neutral-700">
                When an employer turns on the Employee App, their team gets a mobile-ready web app branded with the
                company’s own logo and web address.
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
            </div>

            <figure className="mx-auto w-full max-w-[236px] sm:max-w-[272px] lg:col-start-2 lg:row-start-1 lg:row-span-2 lg:max-w-[310px] lg:self-center">
              <div className="rounded-[2.4rem] border border-primary-950/15 bg-[#121c2d] p-2.5 shadow-[0_24px_48px_-16px_rgba(15,37,72,0.24)] ring-1 ring-white/10">
                <div className="mx-auto mb-2 h-1 w-11 rounded-full bg-white/18" aria-hidden="true" />
                <div className="overflow-hidden rounded-[1.75rem] bg-white ring-1 ring-black/5">
                  <img
                    src={employeeAppHomeImg}
                    width={640}
                    height={1336}
                    loading="lazy"
                    decoding="async"
                    alt="Harbor Finch Employee App phone home screen showing next payday and latest pay with dollar amounts hidden until tapped, View pay stub button, and bottom navigation for Home, Pay, Tax forms, My info, and Help (Demo data · all names fictional)."
                    className="block h-auto w-full"
                  />
                </div>
                <div className="mx-auto mt-2 h-1 w-16 rounded-full bg-white/15" aria-hidden="true" />
              </div>
              <figcaption className="mt-3.5 text-center">
                <p className="text-xs font-medium leading-5 text-neutral-700">
                  Employees see their pay on their phone, amounts hidden until tapped.
                </p>
                <p className="mt-1.5 inline-flex items-center rounded-full border border-neutral-900/10 bg-white/90 px-2.5 py-0.5 text-[11px] font-semibold text-neutral-700">
                  Demo data · all names fictional
                </p>
              </figcaption>
            </figure>

            <div className="overflow-hidden rounded-3xl border border-neutral-900/10 bg-white shadow-sm lg:col-start-1 lg:row-start-2 lg:self-start">
              <div className="bg-primary-900 px-6 py-5 text-white">
                <div className="flex items-center gap-3">
                  <div className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl bg-white/12 text-accent-200">
                    <Link2 className="h-5 w-5" aria-hidden="true" />
                  </div>
                  <div>
                    <p className="text-xs font-extrabold uppercase tracking-[0.12em] text-accent-200">
                      Employee sign-in
                    </p>
                    <h3 className="font-display text-lg font-extrabold text-white">Looking for your pay stub?</h3>
                  </div>
                </div>
              </div>

              <div className="p-6">
                <p className="text-sm leading-6 text-neutral-700 sm:text-base sm:leading-7">
                  Employees do not sign in on this page. Open the link from your employer or your invitation email to
                  sign in to your company’s Employee App. If you need a new invite, ask your manager or employer
                  contact.
                </p>

                <dl className="mt-6 grid gap-4 border-t border-neutral-200 pt-5 sm:grid-cols-3 sm:gap-5">
                  {employeeAppTraits.map((trait) => (
                    <div key={trait.label}>
                      <dt className="text-xs font-bold uppercase tracking-[0.08em] text-neutral-500">{trait.label}</dt>
                      <dd className="mt-1 text-sm font-semibold text-primary-950">{trait.value}</dd>
                    </div>
                  ))}
                </dl>
              </div>
            </div>
          </div>
        </section>

        <section id="controls" className="bg-white px-5 py-14 sm:px-6 sm:py-20 lg:px-8">
          <div className="mx-auto max-w-7xl space-y-14">
            <div className="relative overflow-hidden rounded-3xl border border-neutral-900/10 bg-[#f8f6f1] p-6 sm:p-9">
              <svg
                aria-hidden="true"
                viewBox="0 0 220 220"
                fill="none"
                className="pointer-events-none absolute top-0 right-0 h-44 w-44"
              >
                <path d="M96 0V96H220" stroke="#0f2548" strokeOpacity="0.08" strokeWidth="1.25" />
                <path d="M136 0V56H220" stroke="#d95f06" strokeOpacity="0.22" strokeWidth="1.25" />
                <rect x="128" y="48" width="16" height="16" fill="#f47f0b" fillOpacity="0.16" />
              </svg>
              <div className="relative grid gap-6 lg:grid-cols-[minmax(0,0.92fr)_minmax(0,1.08fr)] lg:items-center lg:gap-12">
                <div>
                  <p className="inline-flex items-center gap-2 text-xs font-extrabold uppercase tracking-[0.14em] text-primary-700">
                    <Building2 className="h-4 w-4" aria-hidden="true" />
                    For Cornerstone Accounting
                  </p>
                  <h2 className="mt-2.5 font-display text-2xl font-extrabold tracking-tight text-primary-950 text-balance sm:text-3xl">
                    Multi-client Guam payroll from intake to year-end filing.
                  </h2>
                </div>
                <div className="space-y-3 text-sm leading-6 text-neutral-700 sm:text-base sm:leading-7">
                  <p>
                    Cornerstone Accounting runs payroll across its Guam client base in one system—calculating Guam and
                    federal taxes, verifying employee updates, issuing checks and pay stubs, and keeping pay-period
                    records together.
                  </p>
                  <p>
                    Quarterly and annual workflows cover W-2GU, Federal Form 941, Form 500, 1099s, and year-end filing
                    preparation.
                  </p>
                </div>
              </div>
            </div>

            <div>
              <div className="max-w-2xl">
                <p className="text-xs font-extrabold uppercase tracking-[0.14em] text-primary-700">
                  Access &amp; controls
                </p>
                <h2 className="mt-2.5 font-display text-2xl font-extrabold tracking-tight text-primary-950 sm:text-3xl">
                  Account controls built for payroll records.
                </h2>
              </div>

              <div className="mt-8 grid gap-8 border-t border-neutral-200 pt-8 md:grid-cols-3">
                {controlItems.map((item) => {
                  const Icon = item.icon;
                  return (
                    <article key={item.title} className="space-y-3">
                      <div className="flex h-10 w-10 items-center justify-center rounded-xl bg-primary-50 text-primary-800 ring-1 ring-primary-100">
                        <Icon className="h-5 w-5" aria-hidden="true" />
                      </div>
                      <h3 className="font-display text-lg font-extrabold tracking-tight text-neutral-950">
                        {item.title}
                      </h3>
                      <p className="text-sm leading-6 text-neutral-700">{item.body}</p>
                    </article>
                  );
                })}
              </div>
            </div>
          </div>
        </section>
      </main>

      <footer id="contact" className="bg-primary-950 px-5 py-14 text-white sm:px-6 sm:py-16 lg:px-8">
        <div className="mx-auto max-w-7xl">
          <div className="flex flex-col gap-5 border-b border-white/12 pb-10 lg:flex-row lg:items-end lg:justify-between">
            <div className="max-w-2xl">
              <p className="text-xs font-extrabold uppercase tracking-[0.14em] text-accent-200">Get in touch</p>
              <h2 className="mt-2 font-display text-2xl font-extrabold tracking-tight text-white text-balance sm:text-3xl">
                Ask about Guam payroll services or the platform.
              </h2>
              <p className="mt-2.5 text-sm leading-6 text-primary-100/85 sm:text-base">
                Cornerstone Accounting handles payroll service inquiries and live demonstrations for Guam businesses.
                Shimizu Technology handles software and technical questions.
              </p>
            </div>

            <div className="flex flex-col gap-3 sm:flex-row sm:flex-wrap">
              <a
                href="https://cornerstone-accounting.tax"
                target="_blank"
                rel="noreferrer"
                className="inline-flex min-h-11 items-center justify-center gap-2 rounded-full bg-white px-5 py-2.5 text-sm font-bold text-primary-950 transition-colors hover:bg-accent-100 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-accent-200"
              >
                Payroll service inquiries
                <ArrowUpRight className="h-4 w-4" aria-hidden="true" />
              </a>
              <a
                href="mailto:hello@shimizu-technology.com"
                className="inline-flex min-h-11 items-center justify-center gap-2 rounded-full border border-white/25 bg-white/[0.06] px-5 py-2.5 text-sm font-bold text-white transition-colors hover:border-accent-200 hover:text-accent-200 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-accent-200"
              >
                <Mail className="h-4 w-4" aria-hidden="true" />
                Platform questions
              </a>
            </div>
          </div>

          <div className="mt-10 grid gap-5 md:grid-cols-2">
            <div className="rounded-2xl border border-white/12 bg-white/[0.05] p-6">
              <p className="text-xs font-extrabold uppercase tracking-[0.12em] text-accent-200">Payroll services</p>
              <h3 className="mt-2.5 font-display text-xl font-extrabold text-white sm:text-2xl">
                Cornerstone Accounting and Business Management
              </h3>
              <p className="mt-2.5 text-sm leading-6 text-primary-100/85">
                Payroll service for Guam businesses, onboarding, live walkthroughs, and pay-run processing.
              </p>
              <div className="mt-5 flex flex-col items-start gap-1 text-sm font-semibold text-white">
                <a
                  href="https://cornerstone-accounting.tax"
                  target="_blank"
                  rel="noreferrer"
                  className="inline-flex min-h-11 items-center gap-1.5 underline decoration-white/30 underline-offset-4 transition-colors hover:text-accent-200 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-accent-200"
                >
                  cornerstone-accounting.tax
                  <ArrowUpRight className="h-4 w-4 opacity-75" aria-hidden="true" />
                </a>
                <a
                  href="tel:6714828671"
                  className="inline-flex min-h-11 items-center gap-2 transition-colors hover:text-accent-200 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-accent-200"
                >
                  <Phone className="h-4 w-4 opacity-75" aria-hidden="true" />
                  671-482-8671
                </a>
              </div>
            </div>

            <div className="rounded-2xl border border-white/12 bg-white/[0.05] p-6">
              <p className="text-xs font-extrabold uppercase tracking-[0.12em] text-accent-200">
                Platform &amp; support
              </p>
              <h3 className="mt-2.5 font-display text-xl font-extrabold text-white sm:text-2xl">Shimizu Technology</h3>
              <p className="mt-2.5 text-sm leading-6 text-primary-100/85">
                Platform inquiries and technical support for the Cornerstone Payroll software.
              </p>
              <dl className="mt-5 space-y-1 text-sm">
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
                <div className="flex flex-wrap items-center gap-x-5 pt-1 font-semibold text-white">
                  <a
                    href="https://shimizu-technology.com"
                    target="_blank"
                    rel="noreferrer"
                    className="inline-flex min-h-11 items-center gap-1.5 underline decoration-white/30 underline-offset-4 transition-colors hover:text-accent-200 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-accent-200"
                  >
                    shimizu-technology.com
                    <ArrowUpRight className="h-4 w-4 opacity-75" aria-hidden="true" />
                  </a>
                  <a
                    href="tel:6714830219"
                    className="inline-flex min-h-11 items-center gap-2 transition-colors hover:text-accent-200 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-accent-200"
                  >
                    <Phone className="h-4 w-4 opacity-75" aria-hidden="true" />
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
    </div>
  );
}
