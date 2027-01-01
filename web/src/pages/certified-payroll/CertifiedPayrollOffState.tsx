import { Link } from 'react-router';
import { companyModulesPath } from '@/lib/routes';
import { Badge } from '@/components/ui/badge';
import { Card, CardContent } from '@/components/ui/card';

/** What every certified payroll screen shows while the module is off for the company. */
export function CertifiedPayrollOffState({ companyId, canOpenModules }: { companyId: number; canOpenModules: boolean }) {
  return (
    <Card>
      <CardContent className="space-y-3 py-6">
        <div className="flex flex-wrap items-center gap-2">
          <h2 className="font-medium text-neutral-950">Certified payroll is turned off for this company.</h2>
          <Badge variant="outline">Off</Badge>
        </div>
        <p className="text-sm text-neutral-700">
          Projects, wage regimes and classifications are available only after certified payroll is turned on. It is not
          available to live clients yet.
        </p>
        {canOpenModules && (
          <Link
            to={companyModulesPath(companyId)}
            className="inline-flex min-h-11 items-center text-sm font-medium text-primary-700 underline"
          >
            Open client modules
          </Link>
        )}
      </CardContent>
    </Card>
  );
}
