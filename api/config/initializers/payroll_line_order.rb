# frozen_string_literal: true

# #1334: with PAYROLL_LINE_ORDER_FROM_ID unset, every paycheck, including ones
# with posted stubs and sealed check packages, reads its lines in id order.
# Production sets it before the deploy (docs/runbooks/PAYROLL_LINE_ORDER_THRESHOLD.md).
Rails.application.config.after_initialize do
  next unless Rails.env.production?

  if ENV[PayrollItem::LINE_ORDER_FROM_ID_ENV].nil?
    Rails.logger.warn("#{PayrollItem::LINE_ORDER_FROM_ID_ENV} is unset; every paycheck, including existing ones, prints its deduction and field lines in id order")
  else
    PayrollItem.line_order_from_id # logs a malformed value
  end
end
