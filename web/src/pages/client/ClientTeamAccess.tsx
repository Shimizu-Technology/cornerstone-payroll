import { useCallback, useEffect, useId, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Link } from 'react-router';
import { ArrowRight, Lock, MessagesSquare, ShieldAlert, Users } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { MobileField, MobileRecordCard } from '@/components/ui/mobile-record';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { useFeedback } from '@/components/ui/action-feedback';
import { useAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { useSupportSession } from '@/lib/support-session';
import { SupportSessionNote } from '@/components/support/SupportSessionNote';
import { formatGuamDateTime } from '@/lib/utils';
import {
  ApiError,
  clientTeamAccessApi,
  type ClientTeamAccessMember,
  type ClientTeamAccessRequestType,
  type ClientTeamAccessResponse,
} from '@/services/api';
import type { ClientAccessLevel } from '@/types';

const REQUEST_TYPE_OPTIONS: Array<{ value: ClientTeamAccessRequestType; label: string }> = [
  { value: 'add_user', label: 'Add a team member' },
  { value: 'change_role', label: 'Change role' },
  { value: 'remove_user', label: 'Remove access' },
];

const ROLE_OPTIONS: Array<{ value: ClientAccessLevel; label: string }> = [
  { value: 'manager', label: 'Manager (full portal access)' },
  { value: 'viewer', label: 'View-only (can look and send messages)' },
];

function createIdempotencyKey(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return `team-access-${crypto.randomUUID()}`;
  }
  return `team-access-${Date.now()}-${Math.random().toString(36).slice(2, 10)}`;
}

function formatLastSignIn(value: string | null): string {
  if (!value) return 'Never signed in';
  return formatGuamDateTime(value, { second: undefined });
}

function roleBadgeVariant(level: ClientAccessLevel): 'info' | 'outline' {
  return level === 'manager' ? 'info' : 'outline';
}

function statusBadgeVariant(status: ClientTeamAccessMember['status']): 'success' | 'warning' {
  return status === 'active' ? 'success' : 'warning';
}

function extractApiErrorCode(err: unknown): string | undefined {
  if (!(err instanceof ApiError)) return undefined;
  if (err.data && typeof err.data === 'object' && 'code' in err.data && typeof err.data.code === 'string') {
    return err.data.code;
  }
  return undefined;
}

export function ClientTeamAccess(): ReactElement {
  const { user, isClient, isClientViewer } = useAuth();
  // Sign in as or View As: no access request goes out as the client (the server refuses it).
  const supportSession = useSupportSession();
  const { activeCompany, activeCompanyId, loading: companyLoading } = useCompany();
  const firm = useFirmName();
  const Firm = sentenceStart(firm);

  const isManager = isClient && !isClientViewer && user?.client_access_level === 'manager';
  const firmOpsEnabled = activeCompany?.firm_ops_enabled === true && !activeCompany?.practice_portal;
  // Clients who manage their own staff add and update employees themselves.
  const managesOwnStaff = activeCompany?.employee_lifecycle_mode === 'client_managed';

  const [directory, setDirectory] = useState<ClientTeamAccessResponse | null>(null);
  const [loading, setLoading] = useState(true);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [serverBlocked, setServerBlocked] = useState<'manager_only' | 'switch_off' | null>(null);

  const [requestType, setRequestType] = useState<ClientTeamAccessRequestType>('add_user');
  const [selectedUserId, setSelectedUserId] = useState('');
  const [targetName, setTargetName] = useState('');
  const [targetEmail, setTargetEmail] = useState('');
  const [requestedRole, setRequestedRole] = useState<ClientAccessLevel>('viewer');
  const [notes, setNotes] = useState('');
  const [submitting, setSubmitting] = useState(false);
  const [submitError, setSubmitError] = useState<string | null>(null);
  const [submittedThread, setSubmittedThread] = useState<{ threadId: number; summary: string } | null>(null);
  const { notify } = useFeedback();

  const idempotencyKeyRef = useRef<string>(createIdempotencyKey());
  const loadGenerationRef = useRef(0);
  const notesFieldId = useId();

  const resetSubmissionKey = useCallback(() => {
    idempotencyKeyRef.current = createIdempotencyKey();
  }, []);

  const loadDirectory = useCallback(async () => {
    const generation = ++loadGenerationRef.current;
    setLoading(true);
    setLoadError(null);
    setServerBlocked(null);

    try {
      const response = await clientTeamAccessApi.get();
      if (generation !== loadGenerationRef.current) return;
      setDirectory(response);
    } catch (err) {
      if (generation !== loadGenerationRef.current) return;
      if (err instanceof ApiError && err.status === 403) {
        const code = extractApiErrorCode(err);
        setServerBlocked(code === 'module_switch_off' ? 'switch_off' : 'manager_only');
      } else {
        setLoadError(err instanceof Error ? err.message : 'Could not load Team Access.');
      }
      setDirectory(null);
    } finally {
      if (generation === loadGenerationRef.current) {
        setLoading(false);
      }
    }
  }, []);

  useEffect(() => {
    setSubmittedThread(null);
    setSubmitError(null);
    setSelectedUserId('');
    setTargetName('');
    setTargetEmail('');
    setNotes('');
    resetSubmissionKey();
    if (companyLoading) return;
    if (!isManager || !firmOpsEnabled) {
      setLoading(false);
      setDirectory(null);
      return;
    }
    void loadDirectory();
    return () => {
      loadGenerationRef.current += 1;
    };
  }, [activeCompanyId, companyLoading, firmOpsEnabled, isManager, loadDirectory, resetSubmissionKey]);

  const members = directory?.members ?? [];

  const handleRequestTypeChange = (nextType: ClientTeamAccessRequestType) => {
    setRequestType(nextType);
    setSubmitError(null);
    setSubmittedThread(null);
    resetSubmissionKey();

    if (nextType === 'add_user') {
      setSelectedUserId('');
      setRequestedRole('viewer');
    } else if (members.length > 0) {
      const defaultMember = members.find((member) => !member.is_current_user) ?? members[0];
      setSelectedUserId(String(defaultMember.id));
      if (nextType === 'change_role') {
        setRequestedRole(defaultMember.access_level === 'manager' ? 'viewer' : 'manager');
      }
    }
  };

  const handleSelectedMemberChange = (nextId: string) => {
    setSelectedUserId(nextId);
    setSubmitError(null);
    setSubmittedThread(null);
    resetSubmissionKey();

    if (requestType === 'change_role') {
      const match = members.find((member) => String(member.id) === nextId);
      if (match) {
        setRequestedRole(match.access_level === 'manager' ? 'viewer' : 'manager');
      }
    }
  };

  const handleSubmit = async (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    if (submitting) return;

    setSubmitError(null);
    setSubmittedThread(null);

    const trimmedNotes = notes.trim();
    const payload: Parameters<typeof clientTeamAccessApi.createChangeRequest>[0] = {
      request_type: requestType,
      notes: trimmedNotes || undefined,
      idempotency_key: idempotencyKeyRef.current,
    };

    if (requestType === 'add_user') {
      const trimmedName = targetName.trim();
      const trimmedEmail = targetEmail.trim();
      if (!trimmedName) {
        setSubmitError('Enter the person’s full name.');
        return;
      }
      if (!trimmedEmail || !trimmedEmail.includes('@')) {
        setSubmitError('Enter a valid email address.');
        return;
      }
      payload.target_name = trimmedName;
      payload.target_email = trimmedEmail;
      payload.requested_role = requestedRole;
    } else {
      const parsedUserId = Number(selectedUserId);
      const selectedMember = members.find((member) => member.id === parsedUserId);
      if (!selectedMember) {
        setSubmitError('Select a team member from your company.');
        return;
      }
      if (requestType === 'change_role') {
        if (selectedMember.access_level === requestedRole) {
          setSubmitError('Choose a different role than their current access level.');
          return;
        }
        payload.requested_role = requestedRole;
      }
      payload.target_user_id = selectedMember.id;
    }

    setSubmitting(true);
    try {
      const response = await clientTeamAccessApi.createChangeRequest(payload);
      const actionLabel =
        requestType === 'add_user'
          ? `Request to add ${response.request.target_name} sent to ${firm}.`
          : requestType === 'remove_user'
            ? `Request to remove ${response.request.target_name} sent to ${firm}.`
            : `Request to update ${response.request.target_name}’s role sent to ${firm}.`;

      setSubmittedThread({ threadId: response.thread_id, summary: actionLabel });
      notify({ tone: 'success', message: actionLabel });
      setTargetName('');
      setTargetEmail('');
      setNotes('');
      resetSubmissionKey();
    } catch (err) {
      if (err instanceof ApiError && err.status === 403) {
        const code = extractApiErrorCode(err);
        if (code === 'module_switch_off') {
          setServerBlocked('switch_off');
        } else if (code === 'client_manager_required' || code === 'client_view_only') {
          setServerBlocked('manager_only');
        }
      }
      // Validation stays beside the form; a refused send is reported as a toast.
      setSubmittedThread(null);
      notify({ tone: 'error', message: err instanceof Error ? err.message : 'Could not send your request. Please try again.' });
    } finally {
      setSubmitting(false);
    }
  };

  if (companyLoading) {
    return (
      <div>
        <Header
          title="Team Access"
          description={`View who has client portal access for your company and ask ${firm} to make changes.`}
        />
        <div className="p-4 sm:p-6 lg:p-8">
          <div className="rounded-2xl border border-neutral-200 bg-white p-6 text-sm text-neutral-600">
            Loading Team Access...
          </div>
        </div>
      </div>
    );
  }

  if (!isManager || serverBlocked === 'manager_only') {
    return (
      <div>
        <Header
          title="Team Access"
          description="Client portal user directory and access requests."
        />
        <div className="p-4 sm:p-6 lg:p-8">
          <Card className="max-w-xl">
            <CardHeader>
              <div className="flex items-center gap-3">
                <span className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl bg-neutral-100 text-neutral-700">
                  <Lock aria-hidden="true" className="h-5 w-5" />
                </span>
                <div>
                  <CardTitle>Manager access required</CardTitle>
                  <CardDescription>
                    Team Access is available to client managers only. Your account has view-only access.
                  </CardDescription>
                </div>
              </div>
            </CardHeader>
            <CardContent>
              <Link
                to="/app"
                className="inline-flex min-h-11 items-center justify-center rounded-full border border-neutral-300 bg-white px-4 py-2 text-sm font-semibold text-neutral-800 transition hover:border-neutral-400 hover:bg-neutral-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300"
              >
                Back to dashboard
              </Link>
            </CardContent>
          </Card>
        </div>
      </div>
    );
  }

  if (!firmOpsEnabled || serverBlocked === 'switch_off') {
    return (
      <div>
        <Header
          title="Team Access"
          description="Client portal user directory and access requests."
        />
        <div className="p-4 sm:p-6 lg:p-8">
          <Card className="max-w-xl">
            <CardHeader>
              <div className="flex items-center gap-3">
                <span className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl bg-neutral-100 text-neutral-700">
                  <ShieldAlert aria-hidden="true" className="h-5 w-5" />
                </span>
                <div>
                  <CardTitle>Team Access is not enabled</CardTitle>
                  <CardDescription>
                    Team Access is not turned on for this company yet. Ask {firm} in Messages to add, change or remove a portal login.
                  </CardDescription>
                </div>
              </div>
            </CardHeader>
            <CardContent className="flex flex-wrap gap-3">
              <Link
                to="/messages"
                className="inline-flex min-h-11 items-center justify-center rounded-full bg-primary-700 px-4 py-2 text-sm font-semibold text-white transition hover:bg-primary-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300"
              >
                Go to Messages
              </Link>
              <Link
                to="/app"
                className="inline-flex min-h-11 items-center justify-center rounded-full border border-neutral-300 bg-white px-4 py-2 text-sm font-semibold text-neutral-800 transition hover:border-neutral-400 hover:bg-neutral-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300"
              >
                Back to dashboard
              </Link>
            </CardContent>
          </Card>
        </div>
      </div>
    );
  }

  const companyName = directory?.company.name ?? activeCompany?.name ?? 'your company';

  return (
    <div>
      <Header
        title="Team Access"
        description={`See who can sign in to your company’s client portal and ask ${firm} for changes.`}
      />

      <div className="space-y-6 p-4 sm:p-6 lg:p-8">
        <p className="max-w-3xl text-sm leading-6 text-neutral-700" data-testid="team-access-roles">
          <strong className="font-semibold text-neutral-900">Managers</strong> {managesOwnStaff
            ? `can send files and messages, approve payroll, and add and update employees, which ${firm} then checks.`
            : 'can send files and messages, approve payroll and ask for employee changes.'}{' '}
          <strong className="font-semibold text-neutral-900">View-only</strong> people can see payroll, pay stubs and files, and send messages. They can’t send files, approve or change anything, and don’t see birth dates.
        </p>
        {directory && (
          <div className="grid grid-cols-2 gap-3 sm:grid-cols-4">
            <div className="rounded-2xl border border-neutral-200/80 bg-white p-4">
              <p className="text-xs font-semibold text-neutral-600">Portal users</p>
              <p className="mt-1 text-2xl font-bold tabular-nums text-neutral-950">{directory.counts.total}</p>
            </div>
            <div className="rounded-2xl border border-neutral-200/80 bg-white p-4">
              <p className="text-xs font-semibold text-neutral-600">Managers</p>
              <p className="mt-1 text-2xl font-bold tabular-nums text-neutral-950">{directory.counts.managers}</p>
            </div>
            <div className="rounded-2xl border border-neutral-200/80 bg-white p-4">
              <p className="text-xs font-semibold text-neutral-600">View-only</p>
              <p className="mt-1 text-2xl font-bold tabular-nums text-neutral-950">{directory.counts.viewers}</p>
            </div>
            <div className="rounded-2xl border border-neutral-200/80 bg-white p-4">
              <p className="text-xs font-semibold text-neutral-600">Pending invites</p>
              <p className="mt-1 text-2xl font-bold tabular-nums text-neutral-950">{directory.counts.invited}</p>
            </div>
          </div>
        )}

        <div className="grid grid-cols-1 gap-6 xl:grid-cols-12">
          <div className="xl:col-span-7">
            <Card>
              <CardHeader>
                <div className="flex items-start justify-between gap-3">
                  <div>
                    <CardTitle className="flex items-center gap-2">
                      <Users aria-hidden="true" className="h-5 w-5 text-primary-700" />
                      <span>Portal users for {companyName}</span>
                    </CardTitle>
                    <CardDescription className="mt-1">
                      Read-only directory of active and invited client portal logins assigned to your company. {Firm} makes every role and account change after confirming your request.
                    </CardDescription>
                  </div>
                </div>
              </CardHeader>
              <CardContent>
                {loading ? (
                  <p className="py-6 text-sm text-neutral-600">Loading team directory...</p>
                ) : loadError ? (
                  <div role="alert" className="rounded-xl border border-danger-200 bg-danger-50/70 p-4 text-sm text-danger-800">
                    <p>{loadError}</p>
                    <Button
                      type="button"
                      variant="secondary"
                      size="sm"
                      onClick={() => void loadDirectory()}
                      className="mt-3 min-h-11"
                    >
                      Try again
                    </Button>
                  </div>
                ) : members.length === 0 ? (
                  <p className="py-6 text-sm text-neutral-600">
                    No active or invited portal users were found for this company.
                  </p>
                ) : (
                  <>
                    {/* Desktop table */}
                    <div className="hidden md:block">
                      <Table>
                        <TableHeader>
                          <TableRow>
                            <TableHead>Name</TableHead>
                            <TableHead>Email</TableHead>
                            <TableHead>Role</TableHead>
                            <TableHead>Status</TableHead>
                            <TableHead>Last sign-in</TableHead>
                          </TableRow>
                        </TableHeader>
                        <TableBody>
                          {members.map((member) => (
                            <TableRow key={member.id}>
                              <TableCell className="font-medium text-neutral-950">
                                <div className="flex items-center gap-2">
                                  <span>{member.name}</span>
                                  {member.is_current_user && <Badge variant="default">You</Badge>}
                                </div>
                              </TableCell>
                              <TableCell className="break-all text-neutral-700">{member.email}</TableCell>
                              <TableCell>
                                <Badge variant={roleBadgeVariant(member.access_level)}>
                                  {member.access_level_label}
                                </Badge>
                              </TableCell>
                              <TableCell>
                                <Badge variant={statusBadgeVariant(member.status)}>
                                  {member.status_label}
                                </Badge>
                              </TableCell>
                              <TableCell className="whitespace-nowrap text-sm text-neutral-600">
                                {formatLastSignIn(member.last_sign_in_at)}
                              </TableCell>
                            </TableRow>
                          ))}
                        </TableBody>
                      </Table>
                    </div>

                    {/* Mobile 390px cards */}
                    <div className="space-y-3 md:hidden" data-testid="team-access-mobile-cards">
                      {members.map((member) => (
                        <MobileRecordCard key={member.id}>
                          <div className="flex items-start justify-between gap-2">
                            <div className="min-w-0">
                              <div className="flex flex-wrap items-center gap-1.5">
                                <p className="text-sm font-semibold text-neutral-950">{member.name}</p>
                                {member.is_current_user && <Badge variant="default">You</Badge>}
                              </div>
                              <p className="mt-0.5 break-all text-sm text-neutral-600">{member.email}</p>
                            </div>
                          </div>
                          <div className="mt-3 flex flex-wrap gap-2">
                            <Badge variant={roleBadgeVariant(member.access_level)}>
                              {member.access_level_label}
                            </Badge>
                            <Badge variant={statusBadgeVariant(member.status)}>
                              {member.status_label}
                            </Badge>
                          </div>
                          <MobileField
                            className="mt-3"
                            label="Last sign-in"
                            value={formatLastSignIn(member.last_sign_in_at)}
                          />
                        </MobileRecordCard>
                      ))}
                    </div>
                  </>
                )}
              </CardContent>
            </Card>
          </div>

          <div className="xl:col-span-5">
            <Card>
              <CardHeader>
                <CardTitle className="flex items-center gap-2">
                  <MessagesSquare aria-hidden="true" className="h-5 w-5 text-primary-700" />
                  <span>Request a change</span>
                </CardTitle>
                <CardDescription>
                  Send a message to {firm} to add a new portal user, change someone’s access level, or remove access. Nothing changes until {firm} makes the change.
                </CardDescription>
              </CardHeader>
              <CardContent>
                {supportSession ? <SupportSessionNote /> : <form onSubmit={handleSubmit} className="space-y-4" noValidate>
                  <Select
                    label="What would you like to request?"
                    value={requestType}
                    onChange={(event) => handleRequestTypeChange(event.target.value as ClientTeamAccessRequestType)}
                    options={REQUEST_TYPE_OPTIONS}
                    disabled={submitting}
                  />

                  {requestType === 'add_user' ? (
                    <>
                      <Input
                        label="Full name"
                        value={targetName}
                        onChange={(event) => {
                          setTargetName(event.target.value);
                          setSubmitError(null);
                          resetSubmissionKey();
                        }}
                        placeholder="e.g., Alex Morgan"
                        maxLength={160}
                        required
                        disabled={submitting}
                      />
                      <Input
                        label="Email address"
                        type="email"
                        value={targetEmail}
                        onChange={(event) => {
                          setTargetEmail(event.target.value);
                          setSubmitError(null);
                          resetSubmissionKey();
                        }}
                        placeholder="alex@company.example"
                        maxLength={254}
                        required
                        disabled={submitting}
                      />
                      <Select
                        label="Requested role"
                        value={requestedRole}
                        onChange={(event) => {
                          setRequestedRole(event.target.value as ClientAccessLevel);
                          setSubmitError(null);
                          resetSubmissionKey();
                        }}
                        options={ROLE_OPTIONS}
                        disabled={submitting}
                      />
                    </>
                  ) : (
                    <>
                      <Select
                        label="Team member"
                        value={selectedUserId}
                        onChange={(event) => handleSelectedMemberChange(event.target.value)}
                        disabled={submitting || members.length === 0}
                      >
                        <option value="">Select a team member</option>
                        {members.map((member) => (
                          <option key={member.id} value={String(member.id)}>
                            {member.name} ({member.email}) — {member.access_level_label}
                          </option>
                        ))}
                      </Select>

                      {requestType === 'change_role' && (
                        <Select
                          label="Requested role"
                          value={requestedRole}
                          onChange={(event) => {
                            setRequestedRole(event.target.value as ClientAccessLevel);
                            setSubmitError(null);
                            resetSubmissionKey();
                          }}
                          options={ROLE_OPTIONS}
                          disabled={submitting}
                        />
                      )}
                    </>
                  )}

                  <div className="space-y-1.5">
                    <label htmlFor={notesFieldId} className={FIELD_LABEL}>
                      Notes (optional)
                    </label>
                    <textarea
                      id={notesFieldId}
                      rows={3}
                      maxLength={1000}
                      value={notes}
                      onChange={(event) => {
                        setNotes(event.target.value);
                        setSubmitError(null);
                        resetSubmissionKey();
                      }}
                      disabled={submitting}
                      placeholder="Add helpful context, such as an effective date or which reports they need."
                      className="block w-full rounded-xl border border-neutral-300 bg-white px-3.5 py-2.5 text-base text-neutral-900 shadow-sm transition-[border-color,box-shadow] placeholder:text-neutral-400 focus-visible:border-primary-400 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-200 disabled:cursor-not-allowed disabled:bg-neutral-50 disabled:text-neutral-500 sm:text-sm"
                    />
                  </div>

                  {/* UI-07: Constant button label, aria-busy, and reserved feedback area below so tapping never shifts or resizes the control */}
                  <div className="pt-1">
                    <Button
                      type="submit"
                      disabled={submitting}
                      aria-busy={submitting || undefined}
                      className="min-h-11 w-full sm:w-auto"
                    >
                      Send request
                    </Button>
                  </div>

                  <div
                    className="min-h-[4.5rem]"
                    data-testid="team-access-request-feedback"
                  >
                    {submitError && (
                      <div
                        role="alert"
                        className="rounded-xl border border-danger-200 bg-danger-50/70 px-3.5 py-2.5 text-sm text-danger-800"
                      >
                        {submitError}
                      </div>
                    )}
                    {/* The toast announces the request; this card only keeps the Messages link. */}
                    {submittedThread && !submitError && (
                      <div
                        className="rounded-xl border border-emerald-200 bg-emerald-50/80 px-3.5 py-2.5 text-sm text-emerald-900"
                      >
                        <p className="font-medium">Request sent. {Firm} replies in Messages.</p>
                        <Link
                          to={`/messages?thread_id=${submittedThread.threadId}`}
                          className="mt-1 inline-flex min-h-11 items-center gap-1.5 font-semibold text-primary-700 underline underline-offset-2 hover:text-primary-800"
                        >
                          <span>Open conversation in Messages</span>
                          <ArrowRight aria-hidden="true" className="h-4 w-4" />
                        </Link>
                      </div>
                    )}
                  </div>
                </form>}
              </CardContent>
            </Card>
          </div>
        </div>
      </div>
    </div>
  );
}
