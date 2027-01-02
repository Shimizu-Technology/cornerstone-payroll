import { HoursSourceConflictDialog } from '@/components/payroll/HoursSourceConflictDialog';
import { WorksheetDraftPromptDialog } from '@/components/payroll/WorksheetDraftPromptDialog';
// Staff surface entry. Vite resolves the employee surface to EmployeeApp.tsx.
import { Suspense, useEffect, useRef, type JSXElementConstructor, type ReactElement, type ReactNode } from 'react';
import { AppErrorFallback } from '@/components/AppErrorFallback';
import { ErrorBoundary } from '@/components/ErrorBoundary';
import { createBrowserRouter, RouterProvider, Routes, Route, Navigate, useLocation } from 'react-router';
import { ClerkProvider } from '@clerk/react';
// Pinned so a Clerk CDN update can't change the sign-in markup our styles target.
import { ui as clerkUi } from '@clerk/ui';
import { CapabilityRoute } from '@/components/routing/CapabilityRoute';
import { ProtectedRoute } from '@/components/routing/ProtectedRoute';
import { AppShellLoader, lazyPage, PageLoader } from '@/components/routing/PageLoader';
import { AuthProvider, useAuth } from '@/contexts/AuthContext';
import { CompanyProvider, useCompany } from '@/contexts/CompanyContext';
import { FinanceBookGate } from '@/contexts/FinanceBookContext';
import { PostHogPageView, PostHogProvider, usePostHog, isPostHogEnabled } from '@/providers/PostHogProvider';
import { isAssistedW4Path, registerAnalyticsContext, resetAnalytics, stopAnalyticsForAssistedW4 } from '@/lib/analytics';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { Layout } from '@/components/layout/Layout';
import { CompanyScopedRoute } from '@/components/routing/CompanyScopedRoute';
import { isPublicIntakePath, isPublicPath, isPublicW4Path, isPublicW9Path, isPublicWebsitePath } from '@/lib/public-routes';
import { readStoredAuthReturnPath } from '@/lib/auth-return-url';
import { LegacyCompanyRedirect } from '@/components/routing/LegacyCompanyRedirect';
import { EmployeeAppAccessNotice } from '@/components/auth/EmployeeAppAccessNotice';
import { SignOutScreen } from '@/components/auth/SignOutScreen';
import { TaxOnlyEntry } from '@/components/tax/TaxOnlyEntry';
import { taxPortalHost } from '@/lib/tax-portal-host';

const ClientOperatingProfile = lazyPage(() => import('@/pages/ClientOperatingProfile').then(module => ({ default: module.ClientOperatingProfile })));
const CompanyCloseoutChecklist = lazyPage(() => import('@/pages/CompanyCloseoutChecklist').then(module => ({ default: module.CompanyCloseoutChecklist })));
const CompanyPackage = lazyPage(() => import('@/pages/CompanyPackage').then(module => ({ default: module.CompanyPackage })));
const CompanyPolicies = lazyPage(() => import('@/pages/CompanyPolicies').then(module => ({ default: module.CompanyPolicies })));
const CompanyCredentials = lazyPage(() => import('@/pages/CompanyCredentials').then(module => ({ default: module.CompanyCredentials })));
const EmployeeAppRollout = lazyPage(() => import('@/pages/EmployeeAppRollout').then(module => ({ default: module.EmployeeAppRollout })));
const EmployeeAppStatus = lazyPage(() => import('@/pages/EmployeeAppStatus').then(module => ({ default: module.EmployeeAppStatus })));
const EmployeeAppSettings = lazyPage(() => import('@/pages/EmployeeAppSettings').then(module => ({ default: module.EmployeeAppSettings })));
const TimekeepingAssignments = lazyPage(() => import('@/pages/TimekeepingAssignments'));
const TimekeepingToday = lazyPage(() => import('@/pages/TimekeepingToday'));
const TimekeepingPracticeChoices = lazyPage(() => import('@/pages/TimekeepingPracticeChoices'));
const TimekeepingStaffTimeHistory = lazyPage(() => import('@/pages/TimekeepingStaffTimeHistory'));
const TimekeepingKiosks = lazyPage(() => import('@/pages/TimekeepingKiosks'));
const TimekeepingTimeLock = lazyPage(() => import('@/pages/TimekeepingTimeLock'));
const TimekeepingShiftReview = lazyPage(() => import('@/pages/TimekeepingShiftReview'));
const ExternalWorkforceHistory = lazyPage(() => import('@/pages/ExternalWorkforceHistory'));
const TimekeepingSchedule = lazyPage(() => import('@/pages/TimekeepingSchedule'));
const TimekeepingTeam = lazyPage(() => import('@/pages/TimekeepingTeam'));
const TimekeepingLeave = lazyPage(() => import('@/pages/TimekeepingLeave'));
const TimekeepingWorkDetails = lazyPage(() => import('@/pages/TimekeepingWorkDetails'));
const TimekeepingClockRules = lazyPage(() => import('@/pages/TimekeepingClockRules'));
const TimekeepingHoursReport = lazyPage(() => import('@/pages/TimekeepingHoursReport'));
const TimekeepingRolesAccess = lazyPage(() => import('@/pages/TimekeepingRolesAccess'));
const TimekeepingPayStubs = lazyPage(() => import('@/pages/TimekeepingPayStubs'));
const TimekeepingLocationRules = lazyPage(() => import('@/pages/TimekeepingLocationRules'));
const TimekeepingWorkforceExports = lazyPage(() => import('@/pages/TimekeepingWorkforceExports'));
const TimekeepingActivityHistory = lazyPage(() => import('@/pages/TimekeepingActivityHistory'));
const SupervisorWorkspace = lazyPage(() => import('@/pages/supervisor/SupervisorWorkspace'));
const EmployeeAppSwitch = lazyPage(() => import('@/pages/EmployeeAppSwitch').then(module => ({ default: module.EmployeeAppSwitch })));
const ClientInbox = lazyPage(() => import('@/pages/ClientInbox').then(module => ({ default: module.ClientInbox })));
const AgencyNotices = lazyPage(() => import('@/pages/AgencyNotices').then(module => ({ default: module.AgencyNotices })));
const AccountingHandoff = lazyPage(() => import('@/pages/AccountingHandoff').then(module => ({ default: module.AccountingHandoff })));
const AccountingEntries = lazyPage(() => import('@/pages/accounting-entries/AccountingEntries'));
const Form941xCorrections = lazyPage(() => import('@/pages/Form941xCorrections').then(module => ({ default: module.Form941xCorrections })));
const W2cCorrections = lazyPage(() => import('@/pages/W2cCorrections').then(module => ({ default: module.W2cCorrections })));
const RemittanceQueue = lazyPage(() => import('@/pages/RemittanceQueue').then(module => ({ default: module.RemittanceQueue })));
const ClientMessages = lazyPage(() => import('@/pages/client/ClientMessages').then(module => ({ default: module.ClientMessages })));
const ClientMissingCheck = lazyPage(() => import('@/pages/client/ClientMissingCheck').then(module => ({ default: module.ClientMissingCheck })));
const PayrollPeriodsList = lazyPage(() => import('@/pages/payroll-submissions/PayrollPeriodsList').then(module => ({ default: module.PayrollPeriodsList })));
const PayrollPeriodPage = lazyPage(() => import('@/pages/payroll-submissions/PayrollPeriodPage').then(module => ({ default: module.PayrollPeriodPage })));
const Dashboard = lazyPage(() => import('@/pages/Dashboard').then((module) => ({ default: module.Dashboard })));
const EmployeeList = lazyPage(() => import('@/pages/employees/EmployeeList').then((module) => ({ default: module.EmployeeList })));
const EmployeeContactDetails = lazyPage(() => import('@/pages/employees/EmployeeContactDetails').then((module) => ({ default: module.EmployeeContactDetails })));
const StaffEmployeeContactDetails = lazyPage(() => import('@/pages/employees/StaffEmployeeContactDetails').then((module) => ({ default: module.StaffEmployeeContactDetails })));
const W4ReviewsPage = lazyPage(() => import('@/pages/employees/W4ReviewsPage').then((module) => ({ default: module.W4ReviewsPage })));
const W9ReviewsPage = lazyPage(() => import('@/pages/employees/W9ReviewsPage').then((module) => ({ default: module.W9ReviewsPage })));
const ClientW4ExemptRenewalsPage = lazyPage(() => import('@/pages/employees/W4ExemptRenewalsPage').then(module => ({ default: module.ClientW4ExemptRenewalsPage })));
const FormsTrackerPage = lazyPage(() => import('@/pages/employees/FormsTrackerPage').then((module) => ({ default: module.FormsTrackerPage })));
const WorkProfilesPage = lazyPage(() => import('@/pages/employees/WorkProfilesPage').then((module) => ({ default: module.WorkProfilesPage })));
const W4ExemptRenewalsPage = lazyPage(() => import('@/pages/employees/W4ExemptRenewalsPage').then((module) => ({ default: module.W4ExemptRenewalsPage })));
const EmployeeForm = lazyPage(() => import('@/pages/employees/EmployeeForm').then((module) => ({ default: module.EmployeeForm })));
const EmployeeWorkspace = lazyPage(() => import('@/pages/employees/EmployeeWorkspace').then((module) => ({ default: module.EmployeeWorkspace })));
const ClientEmployeeOverview = lazyPage(() => import('@/pages/employees/ClientEmployeeOverview').then((module) => ({ default: module.ClientEmployeeOverview })));
const Departments = lazyPage(() => import('@/pages/Departments').then((module) => ({ default: module.Departments })));
const PayPeriods = lazyPage(() => import('@/pages/PayPeriods').then((module) => ({ default: module.PayPeriods })));
const PayRunWorkspace = lazyPage(() => import('@/pages/pay-periods/PayRunWorkspace').then((module) => ({ default: module.PayRunWorkspace })));
const ImportedPayRunDetail = lazyPage(() => import('@/pages/pay-periods/ImportedPayRunDetail').then((module) => ({ default: module.ImportedPayRunDetail })));
const PayrollItemDetail = lazyPage(() => import('@/pages/payroll-items/PayrollItemDetail').then((module) => ({ default: module.PayrollItemDetail })));
const Reports = lazyPage(() => import('@/pages/Reports').then((module) => ({ default: module.Reports })));
const OverridesReport = lazyPage(() => import('@/pages/OverridesReport'));
const ClientProfitability = lazyPage(() => import('@/pages/ClientProfitability').then((module) => ({ default: module.ClientProfitability })));
const CheckCatchUp = lazyPage(() => import('@/pages/check-catch-up/CheckCatchUp'));
const ChecksPayments = lazyPage(() => import('@/pages/ChecksPayments').then((module) => ({ default: module.ChecksPayments })));
import { ClientGrant, ClientSupportView } from '@/support/ClientSupportView';
import { StartSupportView } from '@/support/StartSupportView';
import { SupportAccessLogs } from '@/support/SupportAccessLogs';
import { GiveCoworkerAccess } from '@/pages/client/GiveCoworkerAccess';
import { supportToken } from '@/support/grant';
import { practicePass } from '@/support/practice';
import { PracticeStopped, StaffPractice } from '@/support/StaffPractice';
import { duplicatePhoneClerkErrors, firstSignInCopy, reverificationCopy } from '@/lib/clerkReverificationCopy';

const ClientDashboard = lazyPage(() => import('@/pages/client/ClientDashboard').then((module) => ({ default: module.ClientDashboard })));
const ClientPayPeriods = lazyPage(() => import('@/pages/client/ClientPayPeriods').then((module) => ({ default: module.ClientPayPeriods })));
const ClientPayPeriodDetail = lazyPage(() => import('@/pages/client/ClientPayPeriodDetail').then((module) => ({ default: module.ClientPayPeriodDetail })));
const ClientReports = lazyPage(() => import('@/pages/client/ClientReports').then((module) => ({ default: module.ClientReports })));
const ClientDocuments = lazyPage(() => import('@/pages/client/ClientDocuments').then((module) => ({ default: module.ClientDocuments })));
const EmployeeContactChangesToConfirm = lazyPage(() => import('@/pages/EmployeeContactChangesToConfirm').then((module) => ({ default: module.EmployeeContactChangesToConfirm })));
const ClientChangeRequests = lazyPage(() => import('@/pages/client/ClientChangeRequests').then((module) => ({ default: module.ClientChangeRequests })));
const ClientTeamAccess = lazyPage(() => import('@/pages/client/ClientTeamAccess').then((module) => ({ default: module.ClientTeamAccess })));
const Form500Page = lazyPage(() => import('@/pages/Form500Page').then((module) => ({ default: module.Form500Page })));
const AdminClientDocumentsPage = lazyPage(() => import('@/pages/AdminClientDocumentsPage').then((module) => ({ default: module.AdminClientDocumentsPage })));
const AdminClientMessagesPage = lazyPage(() => import('@/pages/AdminClientMessagesPage').then((module) => ({ default: module.AdminClientMessagesPage })));
const EmployeeVerificationQueue = lazyPage(() => import('@/pages/EmployeeVerificationQueue').then(module => ({ default: module.EmployeeVerificationQueue })));
const AdminEmployeeChangeRequestsPage = lazyPage(() => import('@/pages/AdminEmployeeChangeRequestsPage').then((module) => ({ default: module.AdminEmployeeChangeRequestsPage })));
const TaxConfigs = lazyPage(() => import('@/pages/TaxConfigs'));
const Users = lazyPage(() => import('@/pages/Users').then((module) => ({ default: module.Users })));
const DemoAccess = lazyPage(() => import('@/pages/DemoAccess').then((module) => ({ default: module.DemoAccess })));
const Organizations = lazyPage(() => import('@/pages/Organizations').then((module) => ({ default: module.Organizations })));
const OrganizationPackage = lazyPage(() => import('@/pages/OrganizationPackage').then((module) => ({ default: module.OrganizationPackage })));
const AuditLogs = lazyPage(() => import('@/pages/AuditLogs').then((module) => ({ default: module.AuditLogs })));
const Activity = lazyPage(() => import('@/pages/Activity').then((module) => ({ default: module.Activity })));
const SavedPayeesTemplates = lazyPage(() => import('@/pages/SavedPayeesTemplates').then((module) => ({ default: module.SavedPayeesTemplates })));
const CheckSettingsPage = lazyPage(() => import('@/pages/CheckSettings').then((module) => ({ default: module.CheckSettingsPage })));
const EmployeeLoans = lazyPage(() => import('@/pages/EmployeeLoans'));
const PayrollFields = lazyPage(() => import('@/pages/PayrollFields'));
const Clients = lazyPage(() => import('@/pages/Clients').then((module) => ({ default: module.Clients })));
const YearEnd = lazyPage(() => import('@/pages/YearEnd').then((module) => ({ default: module.YearEnd })));
const YearEndChecklist = lazyPage(() => import('@/pages/YearEndChecklist').then((module) => ({ default: module.YearEndChecklist })));
const TimecardOcrTool = lazyPage(() => import('@/pages/TimecardOcrTool').then((module) => ({ default: module.TimecardOcrTool })));
const GeneralTransmittals = lazyPage(() => import('@/pages/GeneralTransmittals').then((module) => ({ default: module.GeneralTransmittals })));
const InvoiceMaker = lazyPage(() => import('@/pages/InvoiceMaker').then((module) => ({ default: module.InvoiceMaker })));
const InvoiceCenter = lazyPage(() => import('@/pages/InvoiceCenter').then((module) => ({ default: module.InvoiceCenter })));
const InvoiceNew = lazyPage(() => import('@/pages/InvoiceNew').then((module) => ({ default: module.InvoiceNew })));
const InvoiceStyleSettings = lazyPage(() => import('@/pages/InvoiceStyleSettings').then((module) => ({ default: module.InvoiceStyleSettings })));
const ExpenseLedger = lazyPage(() => import('@/pages/ExpenseLedger').then((module) => ({ default: module.ExpenseLedger })));
const FinanceOverview = lazyPage(() => import('@/pages/FinanceOverview').then((module) => ({ default: module.FinanceOverview })));
const FinanceAgentAccess = lazyPage(() => import('@/pages/FinanceAgentAccess').then((module) => ({ default: module.FinanceAgentAccess })));
const StandingChangesSettings = lazyPage(() => import('@/pages/StandingChangesSettings'));
const PayrollReminders = lazyPage(() => import('@/pages/PayrollReminders'));
const TimeTrackingSources = lazyPage(() => import('@/pages/TimeTrackingSources').then((module) => ({ default: module.TimeTrackingSources })));
const AireHistoryApproval = lazyPage(() => import('@/pages/AireHistoryApproval').then((module) => ({ default: module.AireHistoryApproval })));
const AireAccountConnection = lazyPage(() => import('@/pages/AireAccountConnection').then((module) => ({ default: module.AireAccountConnection })));
const NotificationSettings = lazyPage(() => import('@/pages/NotificationSettings').then((module) => ({ default: module.NotificationSettings })));
const WhatsNew = lazyPage(() => import('@/pages/WhatsNew').then((module) => ({ default: module.WhatsNew })));
const EmployeeLegalText = lazyPage(() => import('@/pages/EmployeeLegalText').then((module) => ({ default: module.EmployeeLegalText })));
const ReleaseNotesAdmin = lazyPage(() => import('@/pages/ReleaseNotesAdmin').then((module) => ({ default: module.ReleaseNotesAdmin })));
const AccountSecurity = lazyPage(() => import('@/pages/AccountSecurity').then((module) => ({ default: module.AccountSecurity })));
const PayScheduleSettings = lazyPage(() => import('@/pages/PayScheduleSettings').then((module) => ({ default: module.PayScheduleSettings })));
const PriorProviderHistory = lazyPage(() => import('@/pages/PriorProviderHistory').then(module => ({ default: module.PriorProviderHistory })));
const HistoricalPayroll = lazyPage(() => import('@/pages/HistoricalPayroll').then((module) => ({ default: module.HistoricalPayroll })));
const PayrollGoLive = lazyPage(() => import('@/pages/PayrollGoLive').then((module) => ({ default: module.PayrollGoLive })));
const TaxPracticeShell = lazyPage(() => import('@/components/tax/TaxPracticeShell').then((module) => ({ default: module.TaxPracticeShell })));
const TaxAdminRoute = lazyPage(() => import('@/components/tax/TaxPracticeShell').then((module) => ({ default: module.TaxAdminRoute })));
const TaxHome = lazyPage(() => import('@/pages/tax/TaxHome').then((module) => ({ default: module.TaxHome })));
const TaxClients = lazyPage(() => import('@/pages/tax/TaxClients').then((module) => ({ default: module.TaxClients })));
const TaxClientDetail = lazyPage(() => import('@/pages/tax/TaxClientDetail').then((module) => ({ default: module.TaxClientDetail })));
const TaxClientImport = lazyPage(() => import('@/pages/tax/TaxClientImport').then((module) => ({ default: module.TaxClientImport })));
const TaxServiceTypes = lazyPage(() => import('@/pages/tax/TaxServiceTypes').then((module) => ({ default: module.TaxServiceTypes })));
const TaxLetters = lazyPage(() => import('@/pages/tax/TaxLetters').then((module) => ({ default: module.TaxLetters })));
const TaxReturns = lazyPage(() => import('@/pages/tax/TaxReturns').then((module) => ({ default: module.TaxReturns })));
const TaxReturnDetail = lazyPage(() => import('@/pages/tax/TaxReturnDetail').then((module) => ({ default: module.TaxReturnDetail })));
const TaxWorkflowStages = lazyPage(() => import('@/pages/tax/TaxWorkflowStages').then((module) => ({ default: module.TaxWorkflowStages })));
const TaxOperations = lazyPage(() => import('@/pages/tax/TaxOperations').then((module) => ({ default: module.TaxOperations })));
const TaxDailyTasks = lazyPage(() => import('@/pages/tax/TaxDailyTasks').then((module) => ({ default: module.TaxDailyTasks })));
const TaxTransmittals = lazyPage(() => import('@/pages/tax/TaxTransmittals').then((module) => ({ default: module.TaxTransmittals })));
const TaxTransmittalDetail = lazyPage(() => import('@/pages/tax/TaxTransmittalDetail').then((module) => ({ default: module.TaxTransmittalDetail })));
const TaxPracticeSettings = lazyPage(() => import('@/pages/tax/TaxPracticeSettings').then((module) => ({ default: module.TaxPracticeSettings })));
const TaxIntakeReview = lazyPage(() => import('@/pages/tax/TaxIntakeReview').then((module) => ({ default: module.TaxIntakeReview })));
const TaxIntakeSubmissionDetail = lazyPage(() => import('@/pages/tax/TaxIntakeSubmissionDetail').then((module) => ({ default: module.TaxIntakeSubmissionDetail })));
const TaxAuditLogs = lazyPage(() => import('@/pages/tax/TaxAuditLogs').then((module) => ({ default: module.TaxAuditLogs })));
const TaxPracticeSetup = lazyPage(() => import('@/pages/TaxPracticeSetup').then((module) => ({ default: module.TaxPracticeSetup })));
const Login = lazyPage(() => import('@/pages/Login').then((module) => ({ default: module.Login })));
const Invite = lazyPage(() => import('@/pages/Invite').then((module) => ({ default: module.Invite })));
const PublicW9SignPage = lazyPage(() => import('@/pages/PublicW9SignPage').then((module) => ({ default: module.PublicW9SignPage })));
const PublicW4SignPage = lazyPage(() => import('@/pages/PublicW4SignPage').then((module) => ({ default: module.PublicW4SignPage })));
const AssistedW4SignPage = lazyPage(() => import('@/pages/AssistedW4SignPage').then((module) => ({ default: module.AssistedW4SignPage })));
const PublicWebsitePreview = lazyPage(() => import('@/pages/website/PublicWebsitePreview').then((module) => ({ default: module.PublicWebsitePreview })));
const PublicTaxIntake = lazyPage(() => import('@/pages/website/PublicTaxIntake').then((module) => ({ default: module.PublicTaxIntake })));
const CertifiedPayrollProjects = lazyPage(() => import('@/pages/certified-payroll/CertifiedPayrollProjects').then(module => ({ default: module.CertifiedPayrollProjects })));
const CertifiedPayrollProject = lazyPage(() => import('@/pages/certified-payroll/CertifiedPayrollProject').then(module => ({ default: module.CertifiedPayrollProject })));
const CertifiedPayrollClassifications = lazyPage(() => import('@/pages/certified-payroll/CertifiedPayrollClassifications').then(module => ({ default: module.CertifiedPayrollClassifications })));
const CertifiedPayrollDeductions = lazyPage(() => import('@/pages/certified-payroll/CertifiedPayrollDeductions').then(module => ({ default: module.CertifiedPayrollDeductions })));
const CertifiedPayrollHours = lazyPage(() => import('@/pages/certified-payroll/CertifiedPayrollHours').then(module => ({ default: module.CertifiedPayrollHours })));
const CertifiedPayrollReports = lazyPage(() => import('@/pages/certified-payroll/CertifiedPayrollReports').then(module => ({ default: module.CertifiedPayrollReports })));
const WebsiteEditorWorkspace = lazyPage(() => import('@/components/website-admin/WebsiteEditorWorkspace').then(module => ({ default: module.WebsiteEditorWorkspace })));
const WebsiteAdmin = lazyPage(() => import('@/pages/website/WebsiteAdmin').then((module) => ({ default: module.WebsiteAdmin })));
const PublicHome = lazyPage(() => import('@/pages/PublicHome').then((module) => ({ default: module.PublicHome })));
const PrivacyPolicy = lazyPage(() => import('@/pages/legal/PrivacyPolicy').then((module) => ({ default: module.PrivacyPolicy })));
const TermsOfService = lazyPage(() => import('@/pages/legal/TermsOfService').then((module) => ({ default: module.TermsOfService })));
const TaxPortalApp = lazyPage(() => import('@/pages/tax-portal/TaxPortalApp'));

// A branded Tax Client Portal host (<label>.portal.<base domain>, #990) serves
// only the portal: never Payroll's workspace, sign-in or analytics.
const portalHost = taxPortalHost(window.location, import.meta.env.DEV);

function CallbackRedirect(): ReactElement {
  const destination = readStoredAuthReturnPath() ?? '/app';
  return <Navigate to={destination} replace />;
}

function AdminOnlyRoute({ children }: { children: React.ReactNode }) {
  const { isAdmin, isLoading } = useAuth();

  if (isLoading) {
    return (
      <div className="min-h-screen flex items-center justify-center bg-gray-50">
        <div className="text-center">
          <svg className="animate-spin h-8 w-8 text-primary-600 mx-auto" viewBox="0 0 24 24">
            <circle className="opacity-25" cx="12" cy="12" r="10" stroke="currentColor" strokeWidth="4" fill="none" />
            <path className="opacity-75" fill="currentColor" d="M4 12a8 8 0 018-8V0C5.373 0 0 5.373 0 12h4zm2 5.291A7.962 7.962 0 014 12H0c0 3.042 1.135 5.824 3 7.938l3-2.647z" />
          </svg>
          <p className="mt-4 text-gray-500">Loading...</p>
        </div>
      </div>
    );
  }

  if (!isAdmin) {
    return <Navigate to="/app" replace />;
  }

  return <>{children}</>;
}

function AuditHistoryRoute({ children }: { children: React.ReactNode }): ReactElement {
  const { isAdmin, isAccountant, isLoading } = useAuth();

  if (isLoading) {
    return <PageLoader />;
  }

  if (!isAdmin && !isAccountant) {
    return <Navigate to="/app" replace />;
  }

  return <>{children}</>;
}

function SuperAdminOnlyRoute({ children }: { children: React.ReactNode }) {
  const { isSuperAdmin, isLoading } = useAuth();

  if (isLoading) {
    return (
      <div className="min-h-screen flex items-center justify-center bg-gray-50">
        <div className="text-center">
          <svg className="animate-spin h-8 w-8 text-primary-600 mx-auto" viewBox="0 0 24 24">
            <circle className="opacity-25" cx="12" cy="12" r="10" stroke="currentColor" strokeWidth="4" fill="none" />
            <path className="opacity-75" fill="currentColor" d="M4 12a8 8 0 018-8V0C5.373 0 0 5.373 0 12h4zm2 5.291A7.962 7.962 0 014 12H0c0 3.042 1.135 5.824 3 7.938l3-2.647z" />
          </svg>
          <p className="mt-4 text-gray-500">Loading...</p>
        </div>
      </div>
    );
  }

  if (!isSuperAdmin) {
    return <Navigate to="/app" replace />;
  }

  return <>{children}</>;
}

/** Organization-wide settings that only organization and platform admins manage (never a Payroll-only admin). */
function OrganizationAdminRoute({ children }: { children: React.ReactNode }): ReactElement {
  const { user, isLoading } = useAuth();
  if (isLoading) return <PageLoader />;
  if (user?.role !== 'org_admin' && user?.role !== 'super_admin') return <Navigate to="/app" replace />;
  return <>{children}</>;
}

function StaffOnlyRoute({ children }: { children: React.ReactNode }) {
  const { isClient, isLoading } = useAuth();

  if (isLoading) {
    return (
      <div className="min-h-screen flex items-center justify-center bg-gray-50">
        <div className="text-center">
          <svg className="animate-spin h-8 w-8 text-primary-600 mx-auto" viewBox="0 0 24 24">
            <circle className="opacity-25" cx="12" cy="12" r="10" stroke="currentColor" strokeWidth="4" fill="none" />
            <path className="opacity-75" fill="currentColor" d="M4 12a8 8 0 018-8V0C5.373 0 0 5.373 0 12h4zm2 5.291A7.962 7.962 0 014 12H0c0 3.042 1.135 5.824 3 7.938l3-2.647z" />
          </svg>
          <p className="mt-4 text-gray-500">Loading...</p>
        </div>
      </div>
    );
  }

  if (isClient) {
    return <Navigate to="/app" replace />;
  }

  return <>{children}</>;
}

function CompanyTimeRoute({ page: Page, capability }: {
  page: JSXElementConstructor<{ audience?: 'staff' | 'client' }>;
  capability: 'manage_client_configuration' | 'manage_client_administration';
}) {
  const { isClient, isLoading, user } = useAuth();
  const { activeCompany, activeCompanyId, loading } = useCompany();
  if (isLoading || loading) return <PageLoader />;
  if (isClient) {
    if (user?.client_access_level !== 'manager' || !activeCompany?.manage_client_timekeeping || activeCompany.id !== activeCompanyId) {
      return <Navigate to="/app" replace />;
    }
    return <Page key={activeCompany.id} audience="client" />;
  }

  return (
    <StaffOnlyRoute>
      <CapabilityRoute capability={capability} clientCapability={capability}><Page /></CapabilityRoute>
    </StaffOnlyRoute>
  );
}

interface HistoricalPayrollRouteProps {
  children: React.ReactNode;
}

function HistoricalPayrollRoute({ children }: HistoricalPayrollRouteProps): ReactElement {
  const { activeCompany, loading } = useCompany();

  if (loading) return <PageLoader />;
  if (!activeCompany?.historical_payroll_enabled) return <Navigate to="/app" replace />;

  return <StaffOnlyRoute>{children}</StaffOnlyRoute>;
}

function PayrollFilesRoute({ children }: { children: React.ReactNode }) {
  return <ClientOnlyRoute>{children}</ClientOnlyRoute>;
}

function ClientOnlyRoute({ children }: { children: React.ReactNode }) {
  const { isClient, isLoading } = useAuth();

  if (isLoading) {
    return (
      <div className="min-h-screen flex items-center justify-center bg-gray-50">
        <div className="text-center">
          <svg className="animate-spin h-8 w-8 text-primary-600 mx-auto" viewBox="0 0 24 24">
            <circle className="opacity-25" cx="12" cy="12" r="10" stroke="currentColor" strokeWidth="4" fill="none" />
            <path className="opacity-75" fill="currentColor" d="M4 12a8 8 0 018-8V0C5.373 0 0 5.373 0 12h4zm2 5.291A7.962 7.962 0 014 12H0c0 3.042 1.135 5.824 3 7.938l3-2.647z" />
          </svg>
          <p className="mt-4 text-gray-500">Loading...</p>
        </div>
      </div>
    );
  }

  if (!isClient) {
    return <Navigate to="/app" replace />;
  }

  return <>{children}</>;
}

export function PostHogSessionSync(): null {
  const { user } = useAuth();
  const posthog = usePostHog();
  const lastUserId = useRef<number | null>(null);

  useEffect(() => {
    if (!isPostHogEnabled || !posthog) return;
    if (user) {
      if (lastUserId.current !== null && lastUserId.current !== user.id) {
        resetAnalytics(posthog, { surface: 'staff', keepRole: false });
      }
      registerAnalyticsContext(posthog, {
        role: user.role,
        surface: 'staff',
      });
      lastUserId.current = user.id;
    } else if (lastUserId.current !== null) {
      resetAnalytics(posthog, { surface: 'staff', keepRole: false });
      lastUserId.current = null;
    }
  }, [user, posthog]);

  return null;
}

export { PageLoader };

function RouteErrorBoundary({ children }: { children: ReactNode }): ReactElement {
  return (
    <ErrorBoundary
      fallback={({ error }) => <AppErrorFallback error={error} />}
      onError={(error, componentStack) => {
        console.error('Route render failed:', error, { componentStack });
      }}
    >
      {children}
    </ErrorBoundary>
  );
}

/**
 * Staff review W-4s and W-9s through /admin. A client manager gets the same
 * screens through /client (onboarding slice 3); the API answers 404 while the
 * company's form requests gate is off and 403 when the manager's setting is
 * off, so this route shows nothing a manager isn't allowed to do.
 */
function FormReviewRoute({ page: Page }: { page: JSXElementConstructor<{ audience?: 'staff' | 'client' }> }) {
  const { isClient, isClientViewer } = useAuth();
  if (isClient) return isClientViewer ? <Navigate to="/app" replace /> : <Page audience="client" />;
  return <StaffOnlyRoute><CapabilityRoute capability="payroll_operations"><Page /></CapabilityRoute></StaffOnlyRoute>;
}

function W4ExemptRenewalsRoute() {
  const { isClient, isClientViewer } = useAuth();
  if (isClient) return isClientViewer ? <Navigate to="/app" replace /> : <ClientW4ExemptRenewalsPage />;
  return <CapabilityRoute capability="payroll_operations"><W4ExemptRenewalsPage /></CapabilityRoute>;
}

const taxPracticeRoutes = (
  <>
    <Route index element={<TaxHome />} />
    <Route path="clients" element={<TaxClients />} />
    <Route path="clients/:clientId/:tab?" element={<TaxClientDetail />} />
    <Route path="letters" element={<TaxLetters />} />
    <Route path="returns" element={<TaxReturns />} />
    <Route path="returns/:returnId/:tab?" element={<TaxReturnDetail />} />
    <Route path="stages" element={<TaxWorkflowStages />} />
    <Route path="import" element={<TaxAdminRoute><TaxClientImport /></TaxAdminRoute>} />
    <Route path="service-types" element={<TaxAdminRoute><TaxServiceTypes /></TaxAdminRoute>} />
    <Route path="operations" element={<TaxOperations />} />
    <Route path="daily-tasks" element={<TaxDailyTasks />} />
    <Route path="transmittals" element={<TaxTransmittals />} />
    <Route path="transmittals/:transmittalId" element={<TaxTransmittalDetail />} />
    <Route path="intake" element={<TaxIntakeReview />} />
    <Route path="intake/:submissionId" element={<TaxIntakeSubmissionDetail />} />
    <Route path="settings" element={<TaxAdminRoute><TaxPracticeSettings /></TaxAdminRoute>} />
    <Route path="audit-logs" element={<TaxAdminRoute><TaxAuditLogs /></TaxAdminRoute>} />
    <Route path="*" element={<Navigate to="/tax" replace />} />
  </>
);

function AppRoutes() {
  const { isClient, isClientViewer } = useAuth();

  return (
    <RouteErrorBoundary>
      <Suspense fallback={<PageLoader />}>
        <Routes>
      {/* Public routes */}
      <Route path="/" element={<PublicHome />} />
      <Route path="/login" element={<Login />} />
      <Route path="/login/invite/:inviteUserId" element={<Login />} />
      <Route path="/invite" element={<Invite />} />
      <Route path="/assisted-w4" element={<AssistedW4SignPage />} />
      <Route path="/privacy" element={<PrivacyPolicy />} />
      <Route path="/terms" element={<TermsOfService />} />
      <Route path="/callback" element={<CallbackRedirect />} />

      {/* Tax Practice uses the shared layout after checking Tax access. */}
      <Route path="/tax" element={<ProtectedRoute><TaxPracticeShell /></ProtectedRoute>}>
        {taxPracticeRoutes}
      </Route>

      {/* Protected routes */}
      <Route
        element={
          <ProtectedRoute>
            <Layout />
          </ProtectedRoute>
        }
      >
        <Route path="/app" element={isClient ? <ClientDashboard /> : <Dashboard />} />
        <Route path="/app/client-inbox" element={<StaffOnlyRoute><ClientInbox /></StaffOnlyRoute>} />
        <Route path="/app/agency-notices" element={<StaffOnlyRoute><CapabilityRoute capability="payroll_operations"><AgencyNotices /></CapabilityRoute></StaffOnlyRoute>} />
        <Route path="/app/form-941x" element={<StaffOnlyRoute><CapabilityRoute capability="payroll_operations"><Form941xCorrections /></CapabilityRoute></StaffOnlyRoute>} />
        <Route path="/app/w2c-corrections" element={<StaffOnlyRoute><CapabilityRoute capability="payroll_operations"><W2cCorrections /></CapabilityRoute></StaffOnlyRoute>} />
        <Route path="/app/remittance-queue" element={<StaffOnlyRoute><RemittanceQueue /></StaffOnlyRoute>} />
        <Route path="/app/sign-in-as" element={<CapabilityRoute capability="start_view_as"><StartSupportView /></CapabilityRoute>} />
        <Route path="/support-access" element={<ClientOnlyRoute><SupportAccessLogs /></ClientOnlyRoute>} />
        <Route path="/give-coworker-access" element={<ClientOnlyRoute><GiveCoworkerAccess /></ClientOnlyRoute>} />
        <Route path="/team-access" element={<ClientOnlyRoute><ClientTeamAccess /></ClientOnlyRoute>} />
        <Route path="/client/team-access" element={<ClientOnlyRoute><ClientTeamAccess /></ClientOnlyRoute>} />
        <Route path="/messages" element={<ClientOnlyRoute><ClientMessages /></ClientOnlyRoute>} />
        <Route path="/missing-check" element={<ClientOnlyRoute><ClientMissingCheck /></ClientOnlyRoute>} />
        <Route path="/payroll-files" element={<PayrollFilesRoute><PayrollPeriodsList audience="client" /></PayrollFilesRoute>} />
        <Route path="/payroll-files/:ref" element={<PayrollFilesRoute><PayrollPeriodPage audience="client" /></PayrollFilesRoute>} />
        <Route path="/app/notifications" element={<NotificationSettings />} />
        <Route path="/app/whats-new" element={<WhatsNew />} />
        <Route path="/app/account-security" element={<AccountSecurity />} />
        <Route path="/app/aire-account-connection" element={<CapabilityRoute capability="manage_own_aire_account_link"><AireAccountConnection /></CapabilityRoute>} />
        <Route path="/app/time-account-connection" element={<CapabilityRoute capability="manage_own_aire_account_link"><AireAccountConnection /></CapabilityRoute>} />
        <Route path="/app/aire-history-approval" element={<CapabilityRoute capability="payroll_operations"><AireHistoryApproval /></CapabilityRoute>} />
        <Route path="employees" element={<LegacyCompanyRedirect destination="employees" />} />
        <Route path="employees/contact-details" element={<LegacyCompanyRedirect destination="contact-details" />} />
        <Route path="contact-details" element={<LegacyCompanyRedirect destination="contact-details" />} />
        <Route path="employees/new" element={<LegacyCompanyRedirect destination="new-employee" />} />
        <Route path="employees/:id" element={<LegacyCompanyRedirect destination="employee" clientMode={isClient} />} />
        <Route path="departments" element={<Departments />} />
        <Route path="pay-periods" element={<LegacyCompanyRedirect destination="pay-runs" />} />
        <Route path="pay-periods/:id" element={<LegacyCompanyRedirect destination="pay-run" clientMode={isClient} />} />
        <Route path="companies/:companyId" element={<CompanyScopedRoute isClientViewer={isClientViewer} />}>
          <Route path="reports" element={<StaffOnlyRoute><Reports /></StaffOnlyRoute>} />
          <Route path="pay-schedule-settings" element={<StaffOnlyRoute><PayScheduleSettings /></StaffOnlyRoute>} />
          <Route path="audit-logs" element={<AuditHistoryRoute><AuditLogs /></AuditHistoryRoute>} />
          <Route path="historical-payroll" element={<HistoricalPayrollRoute><HistoricalPayroll /></HistoricalPayrollRoute>} />
          <Route path="aire-history-approval" element={<CapabilityRoute capability="payroll_operations"><AireHistoryApproval /></CapabilityRoute>} />
          <Route path="operating-profile" element={<StaffOnlyRoute><ClientOperatingProfile /></StaffOnlyRoute>} />
          <Route path="closeout-checklist" element={<StaffOnlyRoute><CapabilityRoute capability="manage_client_configuration" clientCapability="manage_client_configuration"><CompanyCloseoutChecklist /></CapabilityRoute></StaffOnlyRoute>} />
          <Route path="package" element={<StaffOnlyRoute><CapabilityRoute capability="payroll_operations"><CompanyPackage /></CapabilityRoute></StaffOnlyRoute>} />
          <Route path="website" element={<WebsiteAdmin mode="company" />} />
          <Route path="policies" element={<CompanyPolicies />} />
          <Route path="credentials" element={<CompanyCredentials />} />
          <Route path="employee-app" element={<EmployeeAppSettings />} />
          <Route path="employee-app/rollout" element={<EmployeeAppRollout audience={isClient ? 'client' : 'admin'} />} />
          <Route path="employee-app/status" element={<EmployeeAppStatus audience={isClient ? 'client' : 'admin'} />} />
          <Route path="employee-app/switch" element={<StaffOnlyRoute><CapabilityRoute capability="manage_employee_app_switch"><EmployeeAppSwitch /></CapabilityRoute></StaffOnlyRoute>} />
          <Route path="certified-payroll/projects" element={<StaffOnlyRoute><CapabilityRoute capability="payroll_operations"><CertifiedPayrollProjects /></CapabilityRoute></StaffOnlyRoute>} />
          <Route path="certified-payroll/projects/:projectId" element={<StaffOnlyRoute><CapabilityRoute capability="payroll_operations"><CertifiedPayrollProject /></CapabilityRoute></StaffOnlyRoute>} />
          <Route path="certified-payroll/classifications" element={<StaffOnlyRoute><CapabilityRoute capability="payroll_operations"><CertifiedPayrollClassifications /></CapabilityRoute></StaffOnlyRoute>} />
          <Route path="certified-payroll/deductions" element={<StaffOnlyRoute><CapabilityRoute capability="payroll_operations"><CertifiedPayrollDeductions /></CapabilityRoute></StaffOnlyRoute>} />
          <Route path="certified-payroll/hours" element={<StaffOnlyRoute><CapabilityRoute capability="payroll_operations"><CertifiedPayrollHours /></CapabilityRoute></StaffOnlyRoute>} />
          <Route path="certified-payroll/reports" element={<StaffOnlyRoute><CapabilityRoute capability="payroll_operations"><CertifiedPayrollReports /></CapabilityRoute></StaffOnlyRoute>} />
          <Route path="timekeeping-today" element={<StaffOnlyRoute><CapabilityRoute capability="manage_client_configuration" clientCapability="manage_client_configuration"><TimekeepingToday /></CapabilityRoute></StaffOnlyRoute>} />
          <Route path="timekeeping-assignments" element={<CompanyTimeRoute page={TimekeepingAssignments} capability="manage_client_administration" />} />
          <Route path="timekeeping-practice-choices" element={<StaffOnlyRoute><CapabilityRoute capability="manage_client_administration" clientCapability="manage_client_administration"><TimekeepingPracticeChoices /></CapabilityRoute></StaffOnlyRoute>} />
          <Route path="timekeeping-staff-time-history" element={<StaffOnlyRoute><CapabilityRoute capability="manage_client_administration" clientCapability="manage_client_administration"><TimekeepingStaffTimeHistory /></CapabilityRoute></StaffOnlyRoute>} />
          <Route path="timekeeping-kiosks" element={<CompanyTimeRoute page={TimekeepingKiosks} capability="manage_client_administration" />} />
          <Route path="timekeeping-review" element={<CompanyTimeRoute page={TimekeepingShiftReview} capability="manage_client_configuration" />} />
          <Route path="timekeeping-lock" element={<StaffOnlyRoute><TimekeepingTimeLock /></StaffOnlyRoute>} />
          <Route path="timekeeping-schedule" element={<CompanyTimeRoute page={TimekeepingSchedule} capability="manage_client_administration" />} />
          <Route path="timekeeping-team" element={<CompanyTimeRoute page={TimekeepingTeam} capability="manage_client_configuration" />} />
          <Route path="timekeeping-leave" element={<StaffOnlyRoute><CapabilityRoute capability="manage_client_configuration" clientCapability="manage_client_configuration"><TimekeepingLeave /></CapabilityRoute></StaffOnlyRoute>} />
          <Route path="timekeeping-work-details" element={<StaffOnlyRoute><CapabilityRoute capability="manage_client_configuration" clientCapability="manage_client_configuration"><TimekeepingWorkDetails /></CapabilityRoute></StaffOnlyRoute>} />
          <Route path="timekeeping-clock-rules" element={<StaffOnlyRoute><CapabilityRoute capability="manage_client_configuration" clientCapability="manage_client_configuration"><TimekeepingClockRules /></CapabilityRoute></StaffOnlyRoute>} />
          <Route path="timekeeping-hours-report" element={<StaffOnlyRoute><CapabilityRoute capability="manage_client_configuration" clientCapability="manage_client_configuration"><TimekeepingHoursReport /></CapabilityRoute></StaffOnlyRoute>} />
          <Route path="timekeeping-roles-access" element={<StaffOnlyRoute><CapabilityRoute capability="manage_client_configuration"><TimekeepingRolesAccess /></CapabilityRoute></StaffOnlyRoute>} />
          <Route path="timekeeping-pay-stubs" element={<StaffOnlyRoute><CapabilityRoute capability="manage_client_configuration" clientCapability="manage_client_configuration"><TimekeepingPayStubs /></CapabilityRoute></StaffOnlyRoute>} />
          <Route path="timekeeping-location-rules" element={<CompanyTimeRoute page={TimekeepingLocationRules} capability="manage_client_configuration" />} />
          <Route path="timekeeping-workforce-exports" element={<CompanyTimeRoute page={TimekeepingWorkforceExports} capability="manage_client_configuration" />} />
          <Route path="workforce-history" element={<StaffOnlyRoute><CapabilityRoute capability="manage_external_workforce_history"><ExternalWorkforceHistory /></CapabilityRoute></StaffOnlyRoute>} />
          <Route path="timekeeping-activity-history" element={<CompanyTimeRoute page={TimekeepingActivityHistory} capability="manage_client_configuration" />} />
          <Route path="messages" element={<ClientOnlyRoute><ClientMessages /></ClientOnlyRoute>} />
          <Route path="documents" element={<ClientOnlyRoute><ClientDocuments /></ClientOnlyRoute>} />
          <Route path="change-requests" element={<ClientOnlyRoute><ClientChangeRequests /></ClientOnlyRoute>} />
          <Route path="payroll-files" element={<PayrollFilesRoute><PayrollPeriodsList audience="client" /></PayrollFilesRoute>} />
          <Route path="payroll-files/:ref" element={<PayrollFilesRoute><PayrollPeriodPage audience="client" /></PayrollFilesRoute>} />
          <Route path="client-documents" element={<StaffOnlyRoute><AdminClientDocumentsPage /></StaffOnlyRoute>} />
          <Route path="client-messages" element={<StaffOnlyRoute><AdminClientMessagesPage /></StaffOnlyRoute>} />
          <Route path="payroll-submissions" element={<StaffOnlyRoute><PayrollPeriodsList audience="staff" /></StaffOnlyRoute>} />
          <Route path="payroll-submissions/:ref" element={<StaffOnlyRoute><PayrollPeriodPage audience="staff" /></StaffOnlyRoute>} />
          <Route path="contact-changes-to-confirm" element={<StaffOnlyRoute><CapabilityRoute capability="payroll_operations"><EmployeeContactChangesToConfirm /></CapabilityRoute></StaffOnlyRoute>} />
          <Route path="verifications" element={<StaffOnlyRoute><CapabilityRoute capability="payroll_operations"><EmployeeVerificationQueue /></CapabilityRoute></StaffOnlyRoute>} />
          <Route path="client-change-requests" element={<CapabilityRoute capability="manage_client_configuration" clientCapability="manage_client_configuration"><AdminEmployeeChangeRequestsPage /></CapabilityRoute>} />
          <Route path="employees" element={<EmployeeList />} />
          <Route path="employees/contact-details" element={isClient ? <EmployeeContactDetails /> : <StaffEmployeeContactDetails />} />
          <Route path="employees/w4-reviews/:reviewId?" element={<FormReviewRoute page={W4ReviewsPage} />} />
          <Route path="employees/w9-reviews/:reviewId?" element={<FormReviewRoute page={W9ReviewsPage} />} />
          <Route path="employees/w4-exempt-renewals" element={<W4ExemptRenewalsRoute />} />
          <Route path="employees/forms" element={<FormsTrackerPage />} />
          <Route path="employees/work-profiles" element={<StaffOnlyRoute><WorkProfilesPage /></StaffOnlyRoute>} />
          <Route path="employees/new" element={<EmployeeForm />} />
          <Route path="employees/:id/edit" element={<EmployeeForm />} />
          <Route path="employees/:id/:tab?" element={isClient ? <ClientEmployeeOverview /> : <EmployeeWorkspace />} />
          <Route path="pay-runs" element={isClient ? <ClientPayPeriods /> : <PayPeriods />} />
          <Route path="pay-runs/imported/:id" element={<ImportedPayRunDetail audience={isClient ? 'client' : 'staff'} />} />
          <Route path="pay-runs/:id/payroll-items/:payrollItemId" element={<StaffOnlyRoute><PayrollItemDetail /></StaffOnlyRoute>} />
          <Route path="pay-runs/:id/:tab?" element={isClient ? <ClientPayPeriodDetail /> : <PayRunWorkspace />} />
          <Route path="prior-provider-history" element={<StaffOnlyRoute><PriorProviderHistory /></StaffOnlyRoute>} />
          <Route path="payroll-go-live" element={<StaffOnlyRoute><PayrollGoLive /></StaffOnlyRoute>} />
          <Route path="payroll-fields" element={<CapabilityRoute capability="manage_payroll_fields"><PayrollFields /></CapabilityRoute>} />
          <Route path="year-end" element={<StaffOnlyRoute><YearEndChecklist /></StaffOnlyRoute>} />
        </Route>
        <Route path="historical-payroll" element={<HistoricalPayrollRoute><HistoricalPayroll /></HistoricalPayrollRoute>} />
        <Route path="checks-payments/catch-up" element={<CapabilityRoute capability="catch_up_checks" requireCompany><CheckCatchUp /></CapabilityRoute>} />
        <Route path="checks-payments" element={<StaffOnlyRoute><ChecksPayments /></StaffOnlyRoute>} />
        <Route path="checks-payments/saved-payees" element={<StaffOnlyRoute><CapabilityRoute capability="payroll_operations" requireCompany><SavedPayeesTemplates /></CapabilityRoute></StaffOnlyRoute>} />
        <Route path="pay-periods/:id/form-500" element={<StaffOnlyRoute><Form500Page /></StaffOnlyRoute>} />
        <Route path="payroll/run" element={<Navigate to="/pay-periods" replace />} />
        <Route path="reports" element={isClient ? <ClientReports /> : <Reports />} />
        <Route path="accounting-entries" element={<StaffOnlyRoute><CapabilityRoute capability="payroll_operations"><AccountingEntries /></CapabilityRoute></StaffOnlyRoute>} />
        <Route path="reports/overrides" element={<StaffOnlyRoute><CapabilityRoute capability="manage_client_administration"><OverridesReport /></CapabilityRoute></StaffOnlyRoute>} />
        <Route path="reports/client-profitability" element={<CapabilityRoute capability="view_client_profitability"><ClientProfitability /></CapabilityRoute>} />
        <Route path="reports/accounting-handoff" element={<StaffOnlyRoute><CapabilityRoute capability="payroll_operations"><AccountingHandoff /></CapabilityRoute></StaffOnlyRoute>} />
        <Route path="year-end" element={<StaffOnlyRoute><YearEnd /></StaffOnlyRoute>} />
        <Route path="documents" element={<ClientOnlyRoute><ClientDocuments /></ClientOnlyRoute>} />
        <Route path="change-requests" element={<ClientOnlyRoute><ClientChangeRequests /></ClientOnlyRoute>} />
        <Route path="employee-loans" element={<StaffOnlyRoute><EmployeeLoans /></StaffOnlyRoute>} />
        <Route path="payroll-fields" element={<CapabilityRoute capability="manage_payroll_fields"><PayrollFields /></CapabilityRoute>} />
        <Route path="tools/timecard-ocr" element={<StaffOnlyRoute><TimecardOcrTool /></StaffOnlyRoute>} />
        <Route path="tools/transmittals" element={<StaffOnlyRoute><GeneralTransmittals /></StaffOnlyRoute>} />
        <Route path="tools/invoices" element={<AdminOnlyRoute><FinanceBookGate key="invoice-center"><InvoiceCenter /></FinanceBookGate></AdminOnlyRoute>} />
        <Route path="tools/finance" element={<AdminOnlyRoute><FinanceBookGate><FinanceOverview /></FinanceBookGate></AdminOnlyRoute>} />
        <Route path="tools/finance/agent-access" element={<AdminOnlyRoute><FinanceBookGate><FinanceAgentAccess /></FinanceBookGate></AdminOnlyRoute>} />
        <Route path="tools/expenses" element={<AdminOnlyRoute><FinanceBookGate><ExpenseLedger /></FinanceBookGate></AdminOnlyRoute>} />
        <Route path="tools/invoices/new" element={<AdminOnlyRoute><FinanceBookGate><InvoiceNew /></FinanceBookGate></AdminOnlyRoute>} />
        <Route path="tools/invoices/assistant" element={<AdminOnlyRoute><FinanceBookGate><InvoiceMaker /></FinanceBookGate></AdminOnlyRoute>} />
        <Route path="tools/invoices/billing-profiles/:profileId/style" element={<AdminOnlyRoute><FinanceBookGate><InvoiceStyleSettings /></FinanceBookGate></AdminOnlyRoute>} />
        <Route path="settings/users" element={<AdminOnlyRoute><Users /></AdminOnlyRoute>} />
        <Route path="settings/demo-access" element={<AdminOnlyRoute><DemoAccess /></AdminOnlyRoute>} />
        <Route path="settings/organizations" element={<SuperAdminOnlyRoute><Organizations /></SuperAdminOnlyRoute>} />
        <Route path="settings/tax-practice" element={<OrganizationAdminRoute><TaxPracticeSetup /></OrganizationAdminRoute>} />
        <Route path="settings/website" element={<OrganizationAdminRoute><WebsiteAdmin mode="organization" /></OrganizationAdminRoute>} />
        {/* A support view signs in as a client, so it skips the admin gate to show the page's explanation instead of a silent redirect. */}
        <Route path="settings/organization-package" element={supportToken ? <OrganizationPackage /> : <AdminOnlyRoute><OrganizationPackage /></AdminOnlyRoute>} />
        <Route path="settings/tax-config" element={<AdminOnlyRoute><TaxConfigs /></AdminOnlyRoute>} />
        <Route path="settings/audit-logs" element={<AuditHistoryRoute><AuditLogs /></AuditHistoryRoute>} />
        <Route path="settings/activity" element={<AdminOnlyRoute><Activity /></AdminOnlyRoute>} />
        <Route path="settings/release-notes" element={<CapabilityRoute capability="manage_release_notes"><ReleaseNotesAdmin /></CapabilityRoute>} />
        <Route path="settings/employee-legal-text" element={<OrganizationAdminRoute><EmployeeLegalText /></OrganizationAdminRoute>} />
        <Route path="settings/client-documents" element={<StaffOnlyRoute><AdminClientDocumentsPage /></StaffOnlyRoute>} />
        <Route path="settings/client-messages" element={<StaffOnlyRoute><AdminClientMessagesPage /></StaffOnlyRoute>} />
        <Route path="settings/payroll-submissions" element={<StaffOnlyRoute><PayrollPeriodsList audience="staff" /></StaffOnlyRoute>} />
        <Route path="settings/payroll-submissions/:ref" element={<StaffOnlyRoute><PayrollPeriodPage audience="staff" /></StaffOnlyRoute>} />
        <Route path="settings/client-change-requests" element={<CapabilityRoute capability="manage_client_configuration" clientCapability="manage_client_configuration"><AdminEmployeeChangeRequestsPage /></CapabilityRoute>} />
        <Route path="check-settings" element={<CapabilityRoute capability="use_printer_profiles"><CheckSettingsPage /></CapabilityRoute>} />
        <Route path="payroll-reminders" element={<CapabilityRoute capability="manage_client_configuration" clientCapability="manage_client_configuration"><PayrollReminders /></CapabilityRoute>} />
        <Route path="time-tracking-sources" element={<AdminOnlyRoute><TimeTrackingSources /></AdminOnlyRoute>} />
        <Route path="standing-changes" element={<CapabilityRoute capability="manage_client_configuration" clientCapability="manage_client_configuration"><StandingChangesSettings /></CapabilityRoute>} />
        <Route path="pay-schedule-settings" element={<CapabilityRoute capability="payroll_operations" requireCompany><PayScheduleSettings /></CapabilityRoute>} />
        <Route path="settings/clients" element={<StaffOnlyRoute><Clients /></StaffOnlyRoute>} />
      </Route>

      {/* Catch-all redirect */}
      <Route path="*" element={<Navigate to="/app" replace />} />
        </Routes>
      </Suspense>
    </RouteErrorBoundary>
  );
}

/** A Tax-only login has no Payroll workspace: it lands in Tax Practice and never sees Payroll navigation. */
function TaxOnlyRoutes(): ReactElement {
  const { user } = useAuth();
  return (
    <FeedbackProvider key={`${user?.id ?? 'signed-out'}:tax`} scopeKey={`${user?.id ?? 'signed-out'}:tax`}>
      <RouteErrorBoundary>
        <Suspense fallback={<PageLoader />}>
          <Routes>
            <Route path="/tax" element={<ProtectedRoute><TaxPracticeShell /></ProtectedRoute>}>
              {taxPracticeRoutes}
            </Route>
            <Route path="*" element={<Navigate to="/tax" replace />} />
          </Routes>
        </Suspense>
      </RouteErrorBoundary>
    </FeedbackProvider>
  );
}

const clerkPubKey = import.meta.env.VITE_CLERK_PUBLISHABLE_KEY;
const staffClerkLocalization = {
  ...firstSignInCopy,
  reverification: reverificationCopy,
  unstable__errors: duplicatePhoneClerkErrors,
};


// Staff, client and tax logins never add a sign-in phone under Profile: with
// employee phone sign-in on in Clerk, it would become a text-code sign-in.
// Two-step text codes are set up under Two-step verification
// (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md).
// Clerk's own windows ("Verify it's you", account settings) use 13px fields; iPhones
// zoom into anything under 16px and stay zoomed.
const CLERK_APPEARANCE = { elements: { profileSection__phoneNumbers: { display: 'none' }, formFieldInput: { fontSize: 'max(16px, 1rem)' } } };

function AppWithClerk({ children }: { children: React.ReactNode }) {
  if (!clerkPubKey || practicePass) {
    // Dev mode, or a practice tab — no Clerk, AuthProvider handles fallback
    return <>{children}</>;
  }
  return (
    <ClerkProvider publishableKey={clerkPubKey} ui={clerkUi} localization={staffClerkLocalization} appearance={CLERK_APPEARANCE}>
      {children}
    </ClerkProvider>
  );
}

function AppFeedback({ children }: { children: ReactNode }) {
  const { user, isLoading: authLoading } = useAuth();
  const { activeCompanyId, activeOrganizationId, loading: companyLoading } = useCompany();
  const { pathname } = useLocation();
  if (!isPublicPath(pathname) && (authLoading || companyLoading)) return <AppShellLoader />;
  const taxPage = pathname === '/tax' || pathname.startsWith('/tax/');
  const financePage = pathname.startsWith('/tools/invoices') || pathname.startsWith('/tools/expenses') || pathname.startsWith('/tools/finance');
  const scope = `${user?.id ?? 'signed-out'}:${activeOrganizationId ?? 'none'}:${taxPage ? 'tax' : financePage ? 'finance' : activeCompanyId ?? 'none'}`;
  return <FeedbackProvider key={scope} scopeKey={scope}>{children}<HoursSourceConflictDialog /><WorksheetDraftPromptDialog /></FeedbackProvider>;
}

const developmentToken = async () => null;

function StaffWorkspace(): ReactElement {
  const { user, isAuthenticated, isLoading, refreshUser, signOutStatus } = useAuth();
  const { pathname } = useLocation();
  // Practicing has no sign-in page to go to: the session opens, or it says why not.
  if (practicePass && !isLoading && !isAuthenticated) return <PracticeStopped problem="failed" onRetry={() => { refreshUser().catch(() => undefined); }} />;
  if (practicePass && /^\/login(\/|$)/.test(pathname)) return <Navigate to="/app" replace />;
  // One "Signing out" screen for every staff surface, including the notices
  // and supervisor workspace that sit outside ProtectedRoute.
  if (signOutStatus && signOutStatus !== 'idle' && !isPublicPath(pathname)) {
    return <SignOutScreen status={signOutStatus} />;
  }
  const content = <AppFeedback><AppRoutes /></AppFeedback>;
  if (isAuthenticated && user?.role === 'portal_employee') {
    return isPublicPath(pathname) ? content : <EmployeeAppAccessNotice />;
  }
  if (isAuthenticated && user?.role === 'tax_only') {
    if (isPublicPath(pathname)) return content;
    return <TaxOnlyEntry workspace={<TaxOnlyRoutes />} />;
  }
  if (isAuthenticated && user?.role === 'website_editor') {
    if (isPublicPath(pathname)) return content;
    return <RouteErrorBoundary><Suspense fallback={<PageLoader />}>
      <FeedbackProvider scopeKey={'website-' + user.id}>
        <Routes>
          <Route path="/companies/:companyId/website" element={<WebsiteEditorWorkspace />} />
          <Route path="*" element={<WebsiteEditorWorkspace />} />
        </Routes>
      </FeedbackProvider>
    </Suspense></RouteErrorBoundary>;
  }
  // A company-scoped time supervisor (#874) gets its own workspace and never
  // mounts the staff or client shell.
  if (isAuthenticated && user?.role === 'time_supervisor') {
    // It mounts no CompanyProvider; SupervisorWorkspace scopes its toasts to the company it selects.
    return isPublicPath(pathname) ? content : (
      <RouteErrorBoundary>
        <Suspense fallback={<PageLoader />}>
          <SupervisorWorkspace />
        </Suspense>
      </RouteErrorBoundary>
    );
  }

  return <CompanyProvider>{content}</CompanyProvider>;
}

function AppContents() {
  const { pathname } = useLocation();
  if (portalHost) {
    return (
      <RouteErrorBoundary>
        <TaxPortalApp host={portalHost} />
      </RouteErrorBoundary>
    );
  }
  // Isolate /assisted-w4 completely from Clerk, AuthProvider, CompanyProvider,
  // Layout, and PostHog so zero manager state or telemetry mounts on the shared device.
  if (isAssistedW4Path(pathname)) {
    return (
      <RouteErrorBoundary>
        <Suspense fallback={<PageLoader />}>
          <AssistedW4SignPage />
        </Suspense>
      </RouteErrorBoundary>
    );
  }

  // The contractor's W-9 link: same isolation, so a staff browser's remembered
  // company or sign-in cannot remount the page and drop the link's token.
  if (isPublicW9Path(pathname)) {
    return (
      <RouteErrorBoundary>
        <Suspense fallback={<PageLoader />}>
          <PublicW9SignPage />
        </Suspense>
      </RouteErrorBoundary>
    );
  }

  // A W-2 employee's emailed W-4 link: the same isolation.
  if (isPublicW4Path(pathname)) {
    return (
      <RouteErrorBoundary>
        <Suspense fallback={<PageLoader />}>
          <PublicW4SignPage />
        </Suspense>
      </RouteErrorBoundary>
    );
  }

  // Public Personal Tax Intake (with its front-desk kiosk) and the Business
  // Tax Inquiry at a site's root (#991): same isolation as the templates.
  if (isPublicIntakePath(pathname)) {
    return (
      <RouteErrorBoundary>
        <PublicTaxIntake />
      </RouteErrorBoundary>
    );
  }

  // The curated public Website templates (#988) render from static site data
  // only: no Clerk, AuthProvider, CompanyProvider, PostHog, or API call on load.
  if (isPublicWebsitePath(pathname)) {
    return (
      <RouteErrorBoundary>
        <Routes>
          <Route path="/website-preview/:templateKey/*" element={<PublicWebsitePreview />} />
          <Route path="*" element={<Navigate to="/website-preview/accounting_tax_firm" replace />} />
        </Routes>
      </RouteErrorBoundary>
    );
  }

  const workspace = (
    <AuthProvider>
      {!supportToken && <PostHogSessionSync />}
      <StaffWorkspace />
    </AuthProvider>
  );
  const appShell = (
    <>
      {!supportToken && <PostHogPageView surface="staff" />}
      <AppWithClerk>
        {practicePass ? <StaffPractice>{workspace}</StaffPractice> : supportToken
          ? clerkPubKey
            ? <ClientSupportView>{workspace}</ClientSupportView>
            : import.meta.env.DEV ? <ClientGrant getToken={developmentToken}>{workspace}</ClientGrant> : <p>Staff sign-in is unavailable.</p>
          : workspace}
      </AppWithClerk>
    </>
  );

  return supportToken ? appShell : <PostHogProvider surface="staff">{appShell}</PostHogProvider>;
}

const router = createBrowserRouter([{ path: '*', element: <AppContents /> }]);

function isolateAssistedW4Location(pathname: string): void {
  if (isAssistedW4Path(pathname)) stopAnalyticsForAssistedW4();
}

isolateAssistedW4Location(router.state.location.pathname);
// Subscribe before RouterProvider so teardown runs before the lazy route renders.
// A blocked or pending transition leaves the committed location unchanged.
router.subscribe(({ location }) => isolateAssistedW4Location(location.pathname));

function App() {
  return <RouterProvider router={router} />;
}

export default App;
