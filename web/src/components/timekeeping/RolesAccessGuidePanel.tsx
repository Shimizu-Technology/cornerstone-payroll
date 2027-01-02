import type { ReactElement } from 'react';
import { Check, X } from 'lucide-react';
import { Badge } from '@/components/ui/badge';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import type { RolesAccessGuide } from '@/services/timekeeping-roles-access';

/** The Roles & access guide (#874): the same server-sent wording for staff and supervisors. */
export function RolesAccessGuidePanel({ guide }: { guide: RolesAccessGuide }): ReactElement {
  const viewerRole = guide.roles.find((role) => role.key === guide.viewer.role);
  return (
    <div className="space-y-6">
      <Card>
        <CardHeader>
          <CardTitle>Your access at {guide.company.name}</CardTitle>
        </CardHeader>
        <CardContent className="space-y-2 text-sm leading-6 text-neutral-700">
          <p>
            You are signed in as <span className="font-semibold text-neutral-950">{viewerRole?.name ?? 'a user'}</span>.
          </p>
          {guide.viewer.review_groups.length > 0 ? (
            <p>You approve time for: {guide.viewer.review_groups.map((group) => group.name).join(', ')}.</p>
          ) : (
            <p>You don&apos;t approve anyone&apos;s time here yet. An organization admin can add you as a reviewer.</p>
          )}
          {guide.viewer.employee_view_available && <p>You also have an employee view here, with the same sign-in.</p>}
        </CardContent>
      </Card>

      <Card>
        <CardHeader>
          <div className="flex flex-wrap items-center gap-2">
            <CardTitle>Self-review rule</CardTitle>
            <Badge variant="info">{guide.self_review.label}</Badge>
          </div>
        </CardHeader>
        <CardContent>
          <p className="text-sm leading-6 text-neutral-700">{guide.self_review.description}</p>
        </CardContent>
      </Card>

      <div className="grid gap-4 lg:grid-cols-2">
        {guide.roles.map((role) => (
          <Card key={role.key}>
            <CardHeader>
              <div className="flex flex-wrap items-center gap-2">
                <CardTitle>{role.name}</CardTitle>
                {role.key === guide.viewer.role && <Badge variant="success">You</Badge>}
              </div>
              <p className="text-sm text-neutral-600">{role.scope}</p>
            </CardHeader>
            <CardContent className="space-y-4 text-sm leading-6">
              <div>
                <h3 className="font-semibold text-neutral-950">Can</h3>
                <ul className="mt-1 space-y-1">
                  {role.can.map((item) => (
                    <li key={item} className="flex gap-2 text-neutral-700">
                      <Check aria-hidden="true" className="mt-1 size-4 shrink-0 text-success-700" />
                      <span className="min-w-0 break-words">{item}</span>
                    </li>
                  ))}
                </ul>
              </div>
              <div>
                <h3 className="font-semibold text-neutral-950">Cannot</h3>
                <ul className="mt-1 space-y-1">
                  {role.cannot.map((item) => (
                    <li key={item} className="flex gap-2 text-neutral-700">
                      <X aria-hidden="true" className="mt-1 size-4 shrink-0 text-danger-700" />
                      <span className="min-w-0 break-words">{item}</span>
                    </li>
                  ))}
                </ul>
              </div>
            </CardContent>
          </Card>
        ))}
      </div>
    </div>
  );
}
