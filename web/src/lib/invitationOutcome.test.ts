import { describe, expect, it } from 'vitest';
import { invitationNotSent, invitationOutcomeMessage } from './invitationOutcome';

describe('invitationOutcomeMessage', () => {
  it('strips trailing periods from server invitation errors so sentences never double-dot', () => {
    const message = invitationOutcomeMessage({
      invitation_delivery_status: 'failed',
      invitation_sent: false,
      invitation_error: "This email address can't be used for this organization.",
    });
    expect(message).toBe(
      "Invitation email failed: This email address can't be used for this organization. You can retry from the user list.",
    );
    expect(message).not.toContain('..');
    expect(invitationNotSent({ invitation_delivery_status: 'failed', invitation_sent: false })).toBe(true);
    expect(
      invitationOutcomeMessage(
        {
          invitation_delivery_status: 'failed',
          invitation_sent: false,
          invitation_error: "This email address can't be used for this organization.",
        },
        'this page',
      ),
    ).toBe(
      "Invitation email failed: This email address can't be used for this organization. You can retry from this page.",
    );
  });

  it('formats skipped and queued outcomes cleanly', () => {
    expect(
      invitationOutcomeMessage({
        invitation_delivery_status: 'skipped',
        invitation_sent: false,
        invitation_error: 'Email delivery is not set up.',
      }),
    ).toBe('Invitation email not sent: Email delivery is not set up. Resend it from the user list once email is set up.');

    expect(
      invitationOutcomeMessage({
        invitation_delivery_status: 'queued',
        invitation_sent: false,
      }),
    ).toBe('Invitation queued for email delivery.');
  });
});
