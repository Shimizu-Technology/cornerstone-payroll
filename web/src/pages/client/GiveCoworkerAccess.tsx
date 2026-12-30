import { useId, useState, type FormEvent, type ReactElement } from 'react';
import { useNavigate } from 'react-router';
import { Header } from '@/components/layout/Header';
import { Button } from '@/components/ui/button';
import { Card, CardContent } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { useOptionalAuth } from '@/contexts/AuthContext';
import { useCompany } from '@/contexts/CompanyContext';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';
import { messageDraftScope, startDraft } from '@/components/client-portal/messageDrafts';
import { AskFirm } from '@/components/client-portal/AskFirm';
import { ViewOnlyNotice } from '@/components/client-portal/ViewOnlyNotice';
import { WhoToCall } from '@/components/client-portal/WhoToCall';
import { SupportSessionNote } from '@/components/support/SupportSessionNote';
import { useSupportSession } from '@/lib/support-session';
import { coworkerAccessBlock, PORTALS_MODULE } from '@/lib/coworker-access';
import { useEntitlements } from '@/hooks/useEntitlements';

export const GIVE_COWORKER_ACCESS_PATH = '/give-coworker-access';

const CAN_DO = {
  manager: 'Send payroll files, approve payroll and send messages',
  viewer: 'Look and send messages (no sending files or approving)',
} as const;
type CanDo = keyof typeof CAN_DO;

/** The message the firm gets: who, their email, and what they should be able to do. */
function coworkerAccessMessage(name: string, email: string, canDo: CanDo): { subject: string; body: string } {
  return {
    subject: `Give ${name} access`,
    body: `Please give my coworker access to our payroll site.\n\nName: ${name}\nEmail: ${email}\nWhat they should be able to do: ${CAN_DO[canDo]}`,
  };
}

/**
 * "Give a coworker access": only the firm creates logins, so this writes the
 * request as a message to the firm and opens it in Messages, ready to send.
 * Nothing is sent and no login is made here.
 */
export function GiveCoworkerAccess(): ReactElement {
  const firm = useFirmName();
  const Firm = sentenceStart(firm);
  const auth = useOptionalAuth();
  const { activeCompanyId, activeCompany } = useCompany();
  const navigate = useNavigate();
  const supportSession = useSupportSession();
  const { permitsCompanyModule } = useEntitlements();
  // Offered only where coworkerAccessBlock allows it (see its note on support sessions).
  const blocked = coworkerAccessBlock(activeCompany, {
    isClientViewer: auth?.isClientViewer === true, supportSession, portalMessagesAllowed: permitsCompanyModule(PORTALS_MODULE, activeCompanyId),
  });
  const ids = { name: useId(), email: useId(), canDo: useId() };
  const [name, setName] = useState('');
  const [email, setEmail] = useState('');
  const [canDo, setCanDo] = useState<CanDo>('manager');
  const [error, setError] = useState<string | null>(null);

  const submit = (event: FormEvent): void => {
    event.preventDefault();
    const cleanName = name.trim();
    const cleanEmail = email.trim();
    if (!cleanName) { setError('Enter your coworker’s name.'); return; }
    if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(cleanEmail)) { setError('Enter your coworker’s email, like name@example.com.'); return; }
    setError(null);
    startDraft(`${messageDraftScope(auth?.user?.id, activeCompanyId)}:new`, coworkerAccessMessage(cleanName, cleanEmail, canDo));
    navigate('/messages?compose=1');
  };

  return (
    <>
      <Header title="Give a coworker access" description={`Only ${firm} can set up a login. Tell them who it's for, and they'll email your coworker an invite.`} />
      <div className="p-4 sm:p-6 lg:p-8">
        <Card className="max-w-2xl">
          <CardContent className="space-y-4 pt-6">
            {blocked === 'view_only' ? (
              <div className="space-y-3">
                <ViewOnlyNotice does="asks for a coworker's login" />
                <AskFirm question="Questions about logins?" subject="Logins for our payroll site" body="I have a question about who can sign in to our payroll site." />
              </div>
            ) : blocked === 'support_session' ? (
              <SupportSessionNote />
            ) : blocked ? (
              <div className="space-y-3">
                <p className="text-sm text-neutral-700">{blocked === 'practice'
                  ? `This is your practice copy, so a message from here doesn't reach ${firm}. To add a coworker to your real payroll site, contact ${firm}.`
                  : blocked === 'no_messages'
                  ? `Messages to ${firm} aren't part of your plan, so this page can't send them the request. To add a coworker, contact ${firm}.`
                  : `This payroll site can't send messages right now. To add a coworker, contact ${firm}.`}</p>
                <WhoToCall question="Want a coworker added?" />
              </div>
            ) : (
              <form noValidate onSubmit={submit} className="space-y-4">
                <div className="space-y-1.5">
                  <label className={FIELD_LABEL} htmlFor={ids.name}>Coworker’s name</label>
                  <Input id={ids.name} value={name} autoComplete="off" onChange={event => setName(event.target.value)} />
                </div>
                <div className="space-y-1.5">
                  <label className={FIELD_LABEL} htmlFor={ids.email}>Their email</label>
                  <Input id={ids.email} type="email" inputMode="email" autoComplete="off" value={email} onChange={event => setEmail(event.target.value)} />
                </div>
                <fieldset className="space-y-2">
                  <legend className={FIELD_LABEL}>What should they be able to do?</legend>
                  {(Object.keys(CAN_DO) as CanDo[]).map(option => (
                    <label key={option} className="flex min-h-11 items-center gap-3 text-sm">
                      <input type="radio" name={ids.canDo} className="h-5 w-5" checked={canDo === option} onChange={() => setCanDo(option)} />
                      {CAN_DO[option]}
                    </label>
                  ))}
                </fieldset>
                {error && <p role="alert" className="text-sm font-semibold text-danger-700">{error}</p>}
                <p className="text-sm text-neutral-700">This writes the message to {firm} in Messages. You look it over and tap Send. {Firm} sets up the login.</p>
                <Button type="submit">Write the message</Button>
              </form>
            )}
          </CardContent>
        </Card>
      </div>
    </>
  );
}
