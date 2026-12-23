# frozen_string_literal: true

# The login-free W-4 link's numbers: the W-9 link's, so a worker who has
# done one knows the other (docs/design/LOGIN_FREE_W4_LINK_2026-12-22.md).
module W4LinkRules
  INVITE_LIFETIME = W9Digital::INVITE_LIFETIME
  OTP_LIFETIME = W9Digital::OTP_LIFETIME
  OTP_MAX_ATTEMPTS = W9Digital::OTP_MAX_ATTEMPTS
  OTP_RESEND_COOLDOWN = W9Digital::OTP_RESEND_COOLDOWN
  OTP_SENDS_PER_WINDOW = W9Digital::OTP_SENDS_PER_WINDOW
  OTP_SEND_WINDOW = W9Digital::OTP_SEND_WINDOW
  EXCHANGE_LIFETIME = W9Digital::EXCHANGE_LIFETIME
  # The verified session that fills in and signs. Signing records when the
  # code was verified, which must fall inside it.
  SESSION_LIFETIME = W9Digital::SESSION_LIFETIME
  TOKEN_PATTERN = W9Digital::TOKEN_PATTERN
end
