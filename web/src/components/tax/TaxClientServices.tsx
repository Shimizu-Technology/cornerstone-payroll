import { useEffect, useRef, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { Plus, X } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Select } from '@/components/ui/select';
import { validationMessage } from '@/lib/tax-practice';
import { taxPracticeApi, type TaxServiceType, type TaxServiceTypeReference } from '@/services/tax-practice';

interface TaxClientServicesProps {
  clientId: number;
  isAdmin: boolean;
  assigned: TaxServiceTypeReference[];
  onChange: (assigned: TaxServiceTypeReference[]) => void;
}

/** Services the practice provides this client. Every Tax user sees them; Tax admins assign and remove them. */
export function TaxClientServices({ clientId, isAdmin, assigned, onChange }: TaxClientServicesProps): ReactElement {
  const [catalog, setCatalog] = useState<TaxServiceType[]>();
  const [catalogError, setCatalogError] = useState(false);
  const [choice, setChoice] = useState('');
  const [busyId, setBusyId] = useState<number | 'add' | null>(null);
  const [failure, setFailure] = useState<string>();
  const running = useRef(false);

  useEffect(() => {
    if (!isAdmin) return;
    const controller = new AbortController();
    taxPracticeApi.listServiceTypes(controller.signal)
      .then(setCatalog)
      .catch(() => { if (!controller.signal.aborted) setCatalogError(true); });
    return () => controller.abort();
  }, [isAdmin]);

  const available = (catalog ?? []).filter((type) => type.is_active && !assigned.some((item) => item.id === type.id));

  async function run(id: number | 'add', task: () => Promise<void>): Promise<void> {
    if (running.current) return;
    running.current = true;
    setBusyId(id);
    setFailure(undefined);
    try {
      await task();
    } catch (error) {
      setFailure(`${validationMessage(error, 'The service couldn’t be changed.')} Nothing was changed.`);
    } finally {
      running.current = false;
      setBusyId(null);
    }
  }

  return (
    <section aria-labelledby="tax-services-title" className="space-y-3">
      <div>
        <h2 id="tax-services-title" className="text-base font-bold text-neutral-950">Services</h2>
        <p className="text-sm text-neutral-600">
          {isAdmin ? 'What your practice does for this client.' : 'What your practice does for this client. A Tax admin adds or removes services.'}
        </p>
      </div>
      {failure && <Alert tone="error">{failure}</Alert>}
      {assigned.length === 0 ? (
        <p className="rounded-xl border border-dashed border-neutral-300 px-4 py-6 text-center text-sm text-neutral-600">No services assigned yet.</p>
      ) : (
        <ul className="flex flex-wrap gap-2" aria-label="Assigned services">
          {assigned.map((type) => (
            <li key={type.id} className="inline-flex min-h-11 items-center gap-2 rounded-full border border-neutral-200 bg-white pl-3.5 pr-1 text-sm font-semibold text-neutral-800 sm:min-h-10">
              <span aria-hidden="true" className="h-2.5 w-2.5 shrink-0 rounded-full" style={{ backgroundColor: type.color ?? '#64748b' }} />
              <span>{type.name}{type.is_active ? '' : ' (retired)'}</span>
              {isAdmin ? (
                <button
                  type="button"
                  aria-label={`Remove ${type.name}`}
                  disabled={busyId !== null}
                  onClick={() => { void run(type.id, async () => {
                    await taxPracticeApi.removeServiceType(clientId, type.id);
                    onChange(assigned.filter((item) => item.id !== type.id));
                  }); }}
                  className="inline-flex h-11 w-11 items-center justify-center rounded-full text-neutral-500 sm:h-9 sm:w-9 sm:pointer-coarse:h-11 sm:pointer-coarse:w-11 hover:bg-neutral-100 hover:text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 disabled:opacity-50"
                >
                  <X aria-hidden="true" className="h-4 w-4" />
                </button>
              ) : <span className="w-2" />}
            </li>
          ))}
        </ul>
      )}
      {isAdmin && (
        catalogError ? <Alert tone="error">The service list couldn’t be loaded. Reload the page to try again.</Alert>
          : catalog && catalog.length === 0 ? (
            <p className="text-sm text-neutral-600">
              Your practice has no services yet. <Link to="/tax/service-types" className="font-semibold text-primary-700 underline underline-offset-4">Add services</Link> first.
            </p>
          ) : (
            <div className="flex flex-col gap-2 sm:flex-row sm:items-end">
              <div className="sm:w-72">
                <Select label="Add a service" value={choice} disabled={!catalog || available.length === 0} onChange={(event) => setChoice(event.target.value)}>
                  <option value="">{available.length === 0 && catalog ? 'Every active service is assigned' : 'Choose a service'}</option>
                  {available.map((type) => <option key={type.id} value={type.id}>{type.name}</option>)}
                </Select>
              </div>
              <Button
                type="button"
                variant="outline"
                disabled={!choice}
                loading={busyId === 'add'}
                onClick={() => { void run('add', async () => {
                  const added = await taxPracticeApi.assignServiceType(clientId, Number(choice));
                  onChange([...assigned.filter((item) => item.id !== added.id), added]);
                  setChoice('');
                }); }}
              >
                <Plus aria-hidden="true" className="mr-2 h-4 w-4" />Add service
              </Button>
            </div>
          )
      )}
    </section>
  );
}
