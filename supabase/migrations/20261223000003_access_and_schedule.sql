-- Supabase grants anon/authenticated access to new tables and functions by
-- default. Without this file anyone holding the public key could call the
-- money functions directly with another user's id.

ALTER TABLE ledger_accounts ENABLE ROW LEVEL SECURITY;
ALTER TABLE ledger_transactions ENABLE ROW LEVEL SECURITY;
ALTER TABLE ledger_entries ENABLE ROW LEVEL SECURITY;
ALTER TABLE gift_transfers ENABLE ROW LEVEL SECURITY;
ALTER TABLE physical_cards ENABLE ROW LEVEL SECURITY;
ALTER TABLE earmarks ENABLE ROW LEVEL SECURITY;
ALTER TABLE brands ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON ledger_accounts, ledger_transactions, ledger_entries, gift_transfers,
  physical_cards, earmarks, brands FROM anon, authenticated;
GRANT SELECT ON brands TO anon, authenticated;
CREATE POLICY "Anyone can list active brands" ON brands FOR SELECT USING (active);

REVOKE EXECUTE ON FUNCTION
  post_transfer(TEXT, TEXT, TEXT, JSONB, UUID, UUID, NUMERIC),
  credit_deposit(UUID, NUMERIC, TEXT, TEXT),
  reserve_transfer(UUID, TEXT, NUMERIC, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT),
  begin_gift_claim(TEXT), complete_tango_order(UUID, TEXT, JSONB),
  refund_failed_order(UUID, TEXT), stuck_orders(), accrue_daily_interest(DATE),
  get_vault(), allocate_yield(TEXT), cancel_gift(UUID), peek_gift(TEXT),
  enforce_balanced_transaction(), prevent_ledger_mutation(),
  update_account_cached_balance(), create_wallet_for_new_user()
FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION get_vault(), allocate_yield(TEXT), cancel_gift(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION peek_gift(TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION
  credit_deposit(UUID, NUMERIC, TEXT, TEXT),
  reserve_transfer(UUID, TEXT, NUMERIC, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT),
  begin_gift_claim(TEXT), complete_tango_order(UUID, TEXT, JSONB),
  refund_failed_order(UUID, TEXT), stuck_orders(), accrue_daily_interest(DATE)
TO service_role;

CREATE EXTENSION IF NOT EXISTS pg_cron;
SELECT cron.schedule('cardbed-daily-interest', '5 0 * * *', 'SELECT public.accrue_daily_interest()');
