# SplitSub master upgrade: discovery report (Step 0)

Nothing was edited during discovery. Everything below was read from the repo (`main` @ 842aad7) and the live Supabase project `merpfrmpxsvtxbkazgdy`.

## 1. Architecture and stack
- **Frontend:** plain HTML/CSS/JS, no build step. `index.html` (customer app, ~1600 lines), `admin/index.html` (admin dashboard), `api.js` (Supabase client: auth, `rpc`, storage, edge functions), `config.js` (public URL + publishable key).
- **Hosting:** GitHub Pages (`CNAME` = splitsub.app, `pages-build-deployment` workflow). A push to `main` goes live in about a minute.
- **Backend:** Supabase Postgres. Business rules live in `security definer` SQL functions, called with `API.rpc(...)`. Row-level security (RLS) is on for every table.
- **Edge functions (8, JWT verification off, each does its own checks):** `payments-init`, `payments-verify`, `paystack-webhook`, `flutterwave-webhook`, `send-emails`, `process-emails`, `bulk-send`, `admin-delete-user`.
- **Background jobs (pg_cron):** release escrow (every 15 min), expiry reminders (daily), send emails (every 5 min), renewals (hourly).
- **Tests:** `tests/` (SQL suites, e2e with Playwright). Run against a local Postgres 16.

## 2. Pages and routes
Single page app with tabs: Explore, My Subs, Wallet, Account. Everything else opens as a bottom sheet. Static pages: `help.html`, `terms.html`, `privacy.html`, `refund-policy.html`, `user-policy.html`, `404.html`. Admin at `/admin/`.

## 3. Database (35 tables, all with RLS)
Key tables: `profiles`, `admin_users`, `platform_settings` (1 row), `services`, `service_plans`, `listings`, `listing_access` (login details), `memberships` (one row per paid period), `wallet_accounts`, `wallet_transactions` (immutable ledger), `payments`, `withdrawals`, `disputes`, `order_messages`, `order_reads`, `notifications`, `email_outbox`, `admin_audit_logs`, `manual_deposits`, `referrals`, `promotions`, `creators*`, `seat_moves`, `broadcast_*`, `support_*`.
~232 public functions. Migrations 001 to 020 are in `database/` and match the live migration list.

## 4. Payment architecture (current)
- `payments-init` creates a `payments` row through `payment_create` (the **database** decides the amount) and starts a **Flutterwave** checkout.
- `payments-verify` and `flutterwave-webhook` verify with Flutterwave and call `payment_complete`, which is idempotent per reference, checks currency, credits the wallet once (ledger `TOP_UP`) and then joins the seat from the wallet.
- `paystack-webhook` already exists in the repo (HMAC SHA-512, re-verifies with Paystack) but `payments-init`/`payments-verify` do not use Paystack.
- Live notice banner (`platform_settings.notice`) currently says to use Direct Bank Transfer and not Flutterwave.
- Manual bank transfer deposits (`manual_deposits`) already exist and stay.

## 5. Flutterwave references
Active code: `payments-init`, `payments-verify`, `flutterwave-webhook`, `api.js` comment, `handlePaymentReturn()` in `index.html` (reads `tx_ref`/`transaction_id`). Text: `help.html`, `privacy.html`, `terms.html`, `refund-policy.html`, admin copy. Historical: migration `receipts_say_flutterwave`, old payments rows with `provider_id`. Tests: `tests/local-supabase.mjs`, `stress_functions.mjs`, `e2e.mjs`.
Decision: switch to Paystack; keep `flutterwave-webhook` deployed so in-flight Flutterwave payments still settle; never edit historical rows.

## 6. Wallet, escrow, renewals (current)
- Two wallets per user (WALLET and EARNINGS) plus PENDING escrow and a PLATFORM account. All balance changes go through `_post()`.
- Seat price = `_seat_price()`; host markup 10-30%; platform fee 10% on the host's earnings; buyer pays a flat N200 `buyer_fee_kobo()` once per order.
- A buyer picks 1/3/6/12 months and a start date; one `memberships` row per month; host earnings stay in PENDING escrow (30 days after period end).
- `listings.host_paid_until` is already a shared per-listing cycle end that the host re-confirms each cycle (`host_renew_answer`). This becomes the shared renewal date.

## 7. Messaging (current)
`order_messages` (one thread per membership), `order_reads` (unread tracking), RPCs `order_chat`, `order_send`, `my_orders` (with `unread`), admin `admin_order_chats` / `admin_order_chat` / `admin_order_send`. No header inbox icon, no avatars.

## 8. Admin (current)
Dashboard, users, listings, approvals, money, disputes, support tickets, manual deposits, fee tiers (withdrawal), plans, settings, audit logs, creators, broadcasts, order chats.

## 9. Legal and policy documents found
`terms.html`, `privacy.html`, `refund-policy.html`, `user-policy.html`, `help.html`, `legal.css`, in-app FAQ in `viewAccount()`, in-app help sheet (`helpSheet`), `_agreement_text()` (host escrow agreement), email templates in `backend/functions/send-emails`, the notice banner, README.

## 10. Where the master prompt differs from reality (conflicts and decisions)
| Prompt assumes | Reality | Decision |
|---|---|---|
| Messages table needed | `order_messages` exists | Extend it (`visible_to_user`, `admin_archived`); no new table |
| Settings table may be missing | `platform_settings` exists | Add buyer fee columns there |
| Fixed N200 fee | `buyer_fee_kobo()` returns 20000 | Replace with `buyer_fee_for(amount)`; defaults reproduce N200 exactly |
| Buyer picks months and start date | Existing behaviour | Keep for listings **without** a renewal date; use shared-date proration for listings **with** one. No silent invention of dates |
| Credentials in `listing_access.details` plaintext | Plaintext | Encrypt in place (pgcrypto + key in Supabase Vault); old rows migrated |
| Paystack replaces Flutterwave | Needs `PAYSTACK_SECRET_KEY` secret | `payments-init` uses Paystack as soon as the secret exists, otherwise keeps Flutterwave, so card payments never break during cutover |

## 11. Risks
Live money system: all migrations are additive and idempotent, no drops, existing functions are renamed (not deleted) when replaced. Frontend ships only after the matching migrations are live. Paystack secret and webhook URL must be set by the owner.
