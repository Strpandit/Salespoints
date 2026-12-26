# One row per client "place order" attempt, so a retried or double-tapped request cannot create a second order.
class IdempotencyKey < ApplicationRecord
  # A row with no response after this long belongs to a request that died; a retry may take over.
  STALE_AFTER = 5.minutes
end
