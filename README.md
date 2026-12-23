# Cardbed

A static page (`index.html`, `claim.html`) with a Supabase backend. With no keys in `config.js`, the page runs as a simulated demo.

| Feature | Backend |
|---|---|
| Sign in | Supabase Auth, emailed link |
| Balance, cards, ledger | `get_vault()` |
| Add funds | `create-deposit`, then Stripe Checkout, then `stripe-webhook` |
| Wake & Spend | `issue-card`, then Tango |
| Send a gift | `send-gift`: money goes to escrow, claim link by email (Resend), SMS (Twilio) or copied |
| Open a gift | `claim.html`, then `claim-gift`, then Tango |
| Unconfirmed Tango orders | `reconcile-orders` |
| Daily interest | `accrue_daily_interest()` through pg_cron, 00:05 UTC |

## Set up

1. Create a Supabase project, then:
   ```sh
   supabase link --project-ref <ref>
   supabase db push
   cp supabase/functions/.env.example supabase/functions/.env   # fill it in
   supabase secrets set --env-file supabase/functions/.env
   supabase functions deploy
   ```
2. Supabase, Authentication, URL Configuration: set the site URL and add it as a redirect URL. Set up custom SMTP before launch.
3. Stripe: add a webhook to `https://<ref>.supabase.co/functions/v1/stripe-webhook` for `checkout.session.completed` and `checkout.session.async_payment_succeeded`.
4. Replace the placeholder UTIDs in `brands` with real ones from your Tango catalog.
5. Schedule the retry job in the SQL editor:
   ```sql
   create extension if not exists pg_net;
   select vault.create_secret('<CRON_SECRET>', 'cron_secret');
   select cron.schedule('cardbed-reconcile', '*/5 * * * *', $$
     select net.http_post(
       url := 'https://<ref>.supabase.co/functions/v1/reconcile-orders',
       headers := jsonb_build_object('Authorization', 'Bearer ' ||
         (select decrypted_secret from vault.decrypted_secrets where name = 'cron_secret')))
   $$);
   ```
6. Put the project URL and publishable key in `config.js`.

## Not built

- Physical cards. Activating one safely also needs a card issuing program and an authorization webhook that debits the ledger. Live mode hides that panel.
- Stripe refunds and chargebacks do not reduce a balance yet.
- Paying gifts out as cash through Venmo or Cash App. Senders share the claim link there instead.
- Holding deposits at a bank and funding the yield. The ledger records interest, but no bank is connected.
- Card credentials are stored unencrypted in `gift_transfers`, which browser clients cannot read.
