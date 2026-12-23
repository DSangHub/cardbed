-- All money movement. Lock order is always transfer row, then wallet row.

CREATE FUNCTION post_transfer(
  p_key TEXT, p_type TEXT, p_description TEXT, p_metadata JSONB,
  p_from UUID, p_to UUID, p_amount NUMERIC
) RETURNS BOOLEAN LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_tx UUID;
BEGIN
  -- User wallets first, then system accounts, always in the same order: no deadlocks.
  PERFORM 1 FROM ledger_accounts WHERE id IN (p_from, p_to) ORDER BY type, id FOR UPDATE;
  INSERT INTO ledger_transactions (idempotency_key, tx_type, description, metadata)
  VALUES (p_key, p_type, p_description, p_metadata)
  ON CONFLICT (idempotency_key) DO NOTHING RETURNING id INTO v_tx;
  IF v_tx IS NULL THEN RETURN FALSE; END IF;
  INSERT INTO ledger_entries (transaction_id, account_id, amount)
  VALUES (v_tx, p_from, -p_amount), (v_tx, p_to, p_amount);
  RETURN TRUE;
END $$;

-- Stripe deposit. Returns FALSE when this payment was already credited.
CREATE FUNCTION credit_deposit(p_user_id UUID, p_amount_usd NUMERIC, p_utid TEXT, p_payment_ref TEXT)
RETURNS BOOLEAN LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_wallet UUID;
BEGIN
  IF p_amount_usd <= 0 OR p_amount_usd <> ROUND(p_amount_usd, 2) THEN RAISE EXCEPTION 'Invalid amount'; END IF;
  SELECT id INTO v_wallet FROM ledger_accounts
  WHERE user_id = p_user_id AND type = 'user_yield_wallet' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Wallet not found'; END IF;

  IF NOT post_transfer('deposit:' || p_payment_ref, 'deposit',
      'Loaded ' || (SELECT name FROM brands WHERE utid = p_utid),
      jsonb_build_object('utid', p_utid, 'payment_ref', p_payment_ref),
      '00000000-0000-0000-0000-000000000003', v_wallet, p_amount_usd) THEN
    RETURN FALSE;
  END IF;
  INSERT INTO earmarks (account_id, utid, balance) VALUES (v_wallet, p_utid, p_amount_usd)
  ON CONFLICT (account_id, utid) DO UPDATE SET balance = earmarks.balance + EXCLUDED.balance;
  RETURN TRUE;
END $$;

-- Takes money out of a brand earmark, for the user's own card or for a gift.
CREATE FUNCTION reserve_transfer(
  p_user_id UUID, p_kind TEXT, p_amount_usd NUMERIC, p_utid TEXT, p_recipient TEXT,
  p_idempotency_key TEXT, p_channel TEXT DEFAULT NULL, p_theme TEXT DEFAULT 'gold', p_message TEXT DEFAULT NULL
) RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_wallet UUID;
  v_brand TEXT;
  v_t gift_transfers;
BEGIN
  IF p_amount_usd IS NULL OR p_amount_usd < 5 OR p_amount_usd > 5000 OR p_amount_usd <> ROUND(p_amount_usd, 2) THEN
    RAISE EXCEPTION 'Amount must be between $5.00 and $5,000.00';
  END IF;
  IF COALESCE(p_idempotency_key, '') = '' THEN RAISE EXCEPTION 'Idempotency key required'; END IF;

  SELECT id INTO v_wallet FROM ledger_accounts
  WHERE user_id = p_user_id AND type = 'user_yield_wallet' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Wallet not found'; END IF;

  -- Checked after taking the wallet lock, so two identical requests cannot both pass.
  SELECT * INTO v_t FROM gift_transfers
  WHERE sender_account_id = v_wallet AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF v_t.kind <> p_kind OR v_t.amount_usd <> p_amount_usd OR v_t.tango_utid <> p_utid THEN
      RAISE EXCEPTION 'Idempotency key was already used for a different request';
    END IF;
    RETURN to_jsonb(v_t) || '{"already_existed": true}';
  END IF;

  SELECT name INTO v_brand FROM brands WHERE utid = p_utid AND active;
  IF NOT FOUND THEN RAISE EXCEPTION 'Brand is not available'; END IF;

  UPDATE earmarks SET balance = balance - p_amount_usd
  WHERE account_id = v_wallet AND utid = p_utid AND balance >= p_amount_usd;
  IF NOT FOUND THEN RAISE EXCEPTION 'Insufficient % balance', v_brand; END IF;

  INSERT INTO gift_transfers (kind, sender_account_id, recipient_contact, delivery_channel, gift_wrap_theme,
    gift_message, amount_usd, tango_utid, status, idempotency_key, processing_since)
  VALUES (p_kind, v_wallet, p_recipient, p_channel, COALESCE(p_theme, 'gold'), p_message, p_amount_usd, p_utid,
    CASE p_kind WHEN 'gift' THEN 'pending_claim' ELSE 'processing' END, p_idempotency_key,
    CASE p_kind WHEN 'gift' THEN NULL ELSE NOW() END)
  RETURNING * INTO v_t;

  PERFORM post_transfer('reserve:' || v_t.id,
    CASE p_kind WHEN 'gift' THEN 'gift_split' ELSE 'tango_redemption' END,
    CASE p_kind WHEN 'gift' THEN 'Gift: ' || v_brand || ' to ' || p_recipient ELSE 'Card issued: ' || v_brand END,
    jsonb_build_object('transfer_id', v_t.id, 'utid', p_utid), v_wallet,
    (CASE p_kind WHEN 'gift' THEN '00000000-0000-0000-0000-000000000004'
                 ELSE '00000000-0000-0000-0000-000000000002' END)::uuid, p_amount_usd);
  RETURN to_jsonb(v_t) || '{"already_existed": false}';
END $$;

-- Recipient opened the gift: move it from escrow to Tango clearing.
CREATE FUNCTION begin_gift_claim(p_token TEXT) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_t gift_transfers;
BEGIN
  SELECT * INTO v_t FROM gift_transfers WHERE claim_token = p_token AND kind = 'gift' FOR UPDATE;
  IF NOT FOUND THEN RETURN NULL; END IF;
  IF v_t.status <> 'pending_claim' THEN RETURN to_jsonb(v_t) || '{"started": false}'; END IF;

  UPDATE gift_transfers SET status = 'processing', processing_since = NOW(),
    attempts = attempts + 1, failure_reason = NULL
  WHERE id = v_t.id RETURNING * INTO v_t;
  PERFORM post_transfer('claim:' || v_t.id || ':' || v_t.attempts, 'gift_claim', 'Gift claimed',
    jsonb_build_object('transfer_id', v_t.id),
    '00000000-0000-0000-0000-000000000004', '00000000-0000-0000-0000-000000000002', v_t.amount_usd);
  RETURN to_jsonb(v_t) || '{"started": true}';
END $$;

CREATE FUNCTION complete_tango_order(p_transfer_id UUID, p_order_id TEXT, p_credentials JSONB) RETURNS VOID
LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  UPDATE gift_transfers SET status = 'minted_tango', tango_reference_order_id = p_order_id,
    tango_credentials = p_credentials, processing_since = NULL
  WHERE id = p_transfer_id AND status = 'processing';
$$;

-- Tango definitively refused the order. A redemption goes back to the buyer;
-- a gift goes back to escrow so the recipient can retry or the sender can cancel.
CREATE FUNCTION refund_failed_order(p_transfer_id UUID, p_reason TEXT) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_t gift_transfers;
BEGIN
  SELECT * INTO v_t FROM gift_transfers WHERE id = p_transfer_id FOR UPDATE;
  IF NOT FOUND OR v_t.status <> 'processing' THEN RETURN; END IF;

  IF v_t.kind = 'gift' THEN
    PERFORM post_transfer('unclaim:' || v_t.id || ':' || v_t.attempts, 'gift_claim_reversed', 'Gift claim reversed',
      jsonb_build_object('transfer_id', v_t.id, 'reason', p_reason),
      '00000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-000000000004', v_t.amount_usd);
    UPDATE gift_transfers SET status = 'pending_claim', processing_since = NULL, failure_reason = p_reason WHERE id = v_t.id;
  ELSE
    PERFORM post_transfer('refund:' || v_t.id, 'refund', 'Refund: card could not be issued',
      jsonb_build_object('transfer_id', v_t.id, 'reason', p_reason),
      '00000000-0000-0000-0000-000000000002', v_t.sender_account_id, v_t.amount_usd);
    UPDATE earmarks SET balance = balance + v_t.amount_usd
    WHERE account_id = v_t.sender_account_id AND utid = v_t.tango_utid;
    UPDATE gift_transfers SET status = 'failed', processing_since = NULL, failure_reason = p_reason WHERE id = v_t.id;
  END IF;
END $$;

CREATE FUNCTION stuck_orders() RETURNS SETOF gift_transfers
LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  SELECT * FROM gift_transfers WHERE status = 'processing' AND processing_since < NOW() - INTERVAL '2 minutes'
  ORDER BY processing_since LIMIT 25;
$$;

-- Interest. Safe to re-run: one posting per wallet per date.
CREATE FUNCTION accrue_daily_interest(p_accrual_date DATE DEFAULT CURRENT_DATE) RETURNS INTEGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE w RECORD; v_interest NUMERIC(18, 6); v_count INTEGER := 0;
BEGIN
  FOR w IN SELECT * FROM ledger_accounts
    WHERE type = 'user_yield_wallet' AND cached_balance > 0 AND apy_rate > 0 ORDER BY id FOR UPDATE
  LOOP
    v_interest := ROUND(w.cached_balance * w.apy_rate / 365, 6);
    IF v_interest > 0 AND post_transfer('daily_interest:' || w.id || ':' || p_accrual_date, 'daily_interest',
        'Daily yield for ' || p_accrual_date,
        jsonb_build_object('accrual_date', p_accrual_date, 'principal', w.cached_balance, 'apy_rate', w.apy_rate),
        '00000000-0000-0000-0000-000000000001', w.id, v_interest) THEN
      v_count := v_count + 1;
    END IF;
  END LOOP;
  RETURN v_count;
END $$;

-- ---------- Called directly by the browser ----------

CREATE FUNCTION get_vault() RETURNS JSONB
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT jsonb_build_object(
    'balance', w.cached_balance,
    'apy_rate', w.apy_rate,
    'yield_earned', (SELECT COALESCE(SUM(e.amount), 0) FROM ledger_entries e
      JOIN ledger_transactions t ON t.id = e.transaction_id
      WHERE e.account_id = w.id AND t.tx_type = 'daily_interest'),
    'cards', (SELECT COALESCE(jsonb_agg(jsonb_build_object('utid', m.utid, 'brand', b.name, 'tag', b.tag,
        'accent', b.accent, 'balance', m.balance, 'created_at', m.created_at) ORDER BY m.balance DESC), '[]')
      FROM earmarks m JOIN brands b USING (utid) WHERE m.account_id = w.id AND m.balance > 0),
    'ledger', (SELECT COALESCE(jsonb_agg(x ORDER BY x.created_at DESC), '[]') FROM (
      SELECT e.id, t.tx_type AS type, t.description, e.amount, t.created_at
      FROM ledger_entries e JOIN ledger_transactions t ON t.id = e.transaction_id
      WHERE e.account_id = w.id ORDER BY t.created_at DESC LIMIT 50) x),
    -- Card numbers are returned for the user's own cards only, never for gifts they sent.
    'transfers', (SELECT COALESCE(jsonb_agg(x ORDER BY x.created_at DESC), '[]') FROM (
      SELECT g.id, g.kind, g.status, b.name AS brand, g.amount_usd, g.recipient_contact, g.created_at,
        g.tango_reference_order_id,
        CASE WHEN g.kind = 'gift' AND g.status = 'pending_claim' THEN g.claim_token END AS claim_token,
        CASE WHEN g.kind = 'redemption' THEN g.tango_credentials END AS credentials
      FROM gift_transfers g JOIN brands b ON b.utid = g.tango_utid
      WHERE g.sender_account_id = w.id ORDER BY g.created_at DESC LIMIT 50) x)
  ) FROM ledger_accounts w WHERE w.user_id = auth.uid() AND w.type = 'user_yield_wallet';
$$;

-- Assign whole cents of earned yield to a brand so it can be spent.
CREATE FUNCTION allocate_yield(p_utid TEXT) RETURNS NUMERIC
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE w ledger_accounts; v_free NUMERIC;
BEGIN
  SELECT * INTO w FROM ledger_accounts WHERE user_id = auth.uid() AND type = 'user_yield_wallet' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Wallet not found'; END IF;
  IF NOT EXISTS (SELECT 1 FROM brands WHERE utid = p_utid AND active) THEN RAISE EXCEPTION 'Brand is not available'; END IF;
  v_free := TRUNC(w.cached_balance - (SELECT COALESCE(SUM(balance), 0) FROM earmarks WHERE account_id = w.id), 2);
  IF v_free <= 0 THEN RETURN 0; END IF;
  INSERT INTO earmarks (account_id, utid, balance) VALUES (w.id, p_utid, v_free)
  ON CONFLICT (account_id, utid) DO UPDATE SET balance = earmarks.balance + EXCLUDED.balance;
  RETURN v_free;
END $$;

CREATE FUNCTION cancel_gift(p_transfer_id UUID) RETURNS BOOLEAN
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_t gift_transfers;
BEGIN
  SELECT g.* INTO v_t FROM gift_transfers g JOIN ledger_accounts a ON a.id = g.sender_account_id
  WHERE g.id = p_transfer_id AND g.kind = 'gift' AND a.user_id = auth.uid() FOR UPDATE OF g;
  IF NOT FOUND OR v_t.status <> 'pending_claim' THEN RETURN FALSE; END IF;
  PERFORM post_transfer('cancel:' || v_t.id, 'refund', 'Gift cancelled: ' || v_t.recipient_contact,
    jsonb_build_object('transfer_id', v_t.id),
    '00000000-0000-0000-0000-000000000004', v_t.sender_account_id, v_t.amount_usd);
  UPDATE earmarks SET balance = balance + v_t.amount_usd
  WHERE account_id = v_t.sender_account_id AND utid = v_t.tango_utid;
  UPDATE gift_transfers SET status = 'cancelled' WHERE id = v_t.id;
  RETURN TRUE;
END $$;

CREATE FUNCTION peek_gift(p_token TEXT) RETURNS JSONB
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT jsonb_build_object('brand', b.name, 'amount', g.amount_usd, 'message', g.gift_message,
    'theme', g.gift_wrap_theme, 'status', g.status)
  FROM gift_transfers g JOIN brands b ON b.utid = g.tango_utid
  WHERE g.claim_token = p_token AND g.kind = 'gift';
$$;
