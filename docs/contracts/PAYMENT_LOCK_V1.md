# The payment lock and Grant contract, v1

**Date:** 2026-12-03. **Ticket:** KAN-borce28. **Migration:** `migrations/next-release/530_payment-lock-and-grants.sql`
(renumber at promotion if 530 is taken). **Rollback:** `migrations/next-release/rollback/530_payment-lock-and-grants.rollback.sql`.
**Test:** `tests/payment-lock-contract.sql`, run with `tests/run-payment-lock-contract.sh`.
**Owner:** this repository. **Callers:** the app (redeem, checkout, free activation), the engine (card added and removed),
the back office (Grants, codes, locks, the 15-minute job). Staff page: back office `docs/cs/GRANTS.md`.

## 1. What it is

A new workspace is locked until it is paid for, redeems a code, or is given a Grant by staff. A Grant is an amount and
an end date, usage only, never invoiced. At its end the workspace locks until a card is added or a new code is
redeemed. With a card on file it is not locked, and billing on the card goes on.

With the switch off (`billing_settings` key `lock_new_workspaces` is 0 or missing) nothing locks by itself, and every
existing row reads as before (`payment_lock` NULL).

## 2. Columns

| Table.column | Type | Meaning |
|---|---|---|
| `organization.payment_lock` | text, NULL or `not_paid`, `grant_ended`, `card_required` | Why the workspace may not work. `not_paid`: never paid; opens with a package by card, a code or a Grant (adding only a card does not). `grant_ended`: opens when a card is added or by a new code. `card_required`: activated without paying here; opens when a card is added. |
| `organization.payment_locked_at` | timestamptz | When the lock holds from. While a Grant runs, the Grant's end. |
| `organization.payment_lock_by` | text | A person's email, or `system:signup`, `system:discount_code`, `system:package_code`, `system:card_removed`. |
| `package_codes.kind` | text NOT NULL DEFAULT `package`, one of `package`, `grant`, `card_only` | What the code does. |
| `package_codes.allowance_id` | uuid | The `workspace_allowances` row the redemption started. No key: the row may be deleted. |
| `billing_settings` key `lock_new_workspaces` | numeric, unit `count` | 1 on; 0 or missing off. |

`package_codes.invoice_ref` may now be empty. The check `package_codes_terms_check` says: a `package` code needs an
invoice reference and a package or its own grant and days; a `grant` code has a grant amount and days and no package; a
`card_only` code has none of them.

The lock is its own column, not a `dispatch_suspended` reason: payment failure, card removal and paid webhooks
overwrite and clear that one. **A running override beats the lock**: `work_access_mode = 'force_allow'` with no end or an
end in the future. A Grant is such an override over a lock that is already armed as `grant_ended`, so when its time
passes the lock holds by itself and no job is needed. A reader that finds no `payment_lock` column reads "no lock".

A Grant is a `workspace_allowances` row of kind `pilot`, `on_end` `pause`, `invoiced` false, reason `Grant: <why>`, plus
the override with reason `Allowance: Grant <amount> USD until <date>`. Billing v2 invoices nothing inside such a window.

## 3. Triggers

| Trigger | When | What |
|---|---|---|
| `organization_guard_access_columns` (`guard_workspace_access_columns()`, SECURITY INVOKER) | BEFORE INSERT OR UPDATE on `organization` | For `anon` and `authenticated` only: refuses (SQLSTATE 42501, "workspace access is set by Sellton only") a change to `signup_source`, `payment_lock`, `payment_locked_at`, `payment_lock_by`, `activation_paid_at`, `work_access_mode`, `work_access_reason`, `work_access_until`, `dispatch_suspended`, `dispatch_suspended_reason`, `billing_cohort`, `billing_cycle_anchor`, `fees_paused_at`. On insert it refuses the same columns set to anything but their defaults and clears the lock columns. The service role, the table owner and the SECURITY DEFINER functions below pass. |
| `organization_lock_new_workspace` (`lock_new_workspace()`, SECURITY DEFINER) | BEFORE INSERT on `organization` | Sets `payment_lock = 'not_paid'`, `payment_lock_by = 'system:signup'` when the switch is on, the id looks like a Clerk id (`^org_[0-9A-Za-z]{20,}$`) and `activation_paid_at` is empty. Other ids (made by tests and jobs) are untouched. Phone sign-ups are locked too (they read "Phone only" in the back office). |

## 4. Functions

All are `SECURITY DEFINER`, `search_path = public`, and `EXECUTE` is revoked from PUBLIC, `anon` and `authenticated` and
granted to `service_role`. The functions that change a workspace do it in one transaction under the workspace's row lock.
Answers are `jsonb`.

| Function | Arguments | Answers |
|---|---|---|
| `start_workspace_grant` | `p_org_id text, p_amount_usd numeric, p_days integer, p_reason text, p_actor text, p_dedupe_key text, p_by_staff boolean = false, p_recommendation_id uuid = NULL` | `status` is `started` (`allowance_id`, `amount_usd`, `expires_at`, `card_on_file`, `replaced_goodwill_id`), `already_done` (same dedupe key; `allowance_id`, `amount_usd`, `expires_at`), `unknown_organization`, `archived`, `invalid_request` (amount above 0 and up to 1,000,000; days 1 to 3650; a reason), `paying` (existing cohort, or a card with billing started), `payment_failed`, `blocked_by_admin`, `already_open` (an override already allows; only when not by staff), `grant_running` (another allowance runs; `allowance_id`). Does not activate the workspace. Sets `billing_cohort` to `new` when empty. With no card it clears the billing start, spend limit and card date and arms the lock. Goodwill that runs is ended. By staff it replaces a manual "allow" and opens web seats for a phone sign-up. |
| `extend_workspace_grant` | `p_allowance_id uuid, p_add_usd numeric, p_add_days integer, p_actor text` | `extended` (`allowance_id`, `amount_usd`, `expires_at`), `not_running`, `invalid_request` (nothing to add, or too much). Alerts start again where the Grant now stands. |
| `end_workspace_grant` | `p_allowance_id uuid, p_status text` (`spent`, `expired` or `ended`)`, p_actor text, p_spent_usd numeric = NULL, p_expected_amount numeric = NULL, p_expected_expires_at timestamptz = NULL` | `ended` (`allowance_id`, `organization_id`, `locked`, `card_on_file`), `not_running` (also when the expected amount or date no longer matches, so an extension in between makes a late end stale), `invalid_request`. The override goes back to automatic. With a card: no lock and `activation_paid_at` is set. Without: `grant_ended`. A `card_required` lock is kept. |
| `payment_lock_card_added` | `p_org_id text` | `{cleared, payment_lock}`. Clears `grant_ended` and `card_required`, sets `activation_paid_at`. Never clears `not_paid` while the workspace was never activated. Needs a card on file. A card during a Grant that needs no lock still activates. |
| `payment_lock_card_removed` | `p_org_id text` | `{grant_running}`; when true also `allowance_id` and `expires_at`. Arms `grant_ended` again while a Grant runs and clears the billing start. |
| `activate_with_discount_code` | `p_org_id text, p_code text, p_user_id text, p_discounted_cents integer` | `status` is `activated` (`activation_paid_at`, `card_on_file`), `already_activated`, `archived`, `unknown_organization`. Writes an `activation_fees` row with source `discount_code`. Lock `card_required` when no card. Never replaces another block. |
| `lock_unpaid_workspace` | `p_org_id text, p_actor text` | `status` is `locked` (`payment_lock`: `not_paid`, or `card_required` for a workspace activated or billed before), `already_locked` (`payment_lock`), `card_on_file`, `grant_running`, `paying`, `archived`, `unknown_organization`. |
| `redeem_package_code` | `p_code text, p_org_id text, p_email text, p_user_id text` | `{ok: true, kind, blocked, package_id, grant_usd, validity_days, allowance_id, expires_at}` (`already_redeemed: true` when the same workspace sends it again), or `{ok: false, reason}`. Reasons: `too_many_attempts` (10 in 24 hours), `not_found`, `inactive`, `expired`, `used`, `email_mismatch`, `archived`, `existing_cohort`, `already_activated_with_grant`, `package_pending`, `already_activated` (card only), `blocked_by_admin`, `payment_failed`, `already_open`. A refused code stays unused, and the refusal goes to `package_code_attempts`. It no longer returns `recommendation_id` for new redemptions. Opens at once, with no approval. |
| `activate_package_checkout` | `p_session_id text, p_org_id text, p_package_id text, p_amount_paid_cents integer, p_currency text, p_payment_intent_id text, p_user_id text` | As in 454. A purchase also clears the lock, a missing-card pause and the block an ended Grant or budget left. A running Grant or goodwill ends. |
| `workspace_card_on_file` | `p_org_id text` | boolean: a payment method id, last4 or brand on `billing_customers`, as Modal counts it. |
| `workspace_is_archived` | `p_org_id text` | boolean: deleted, the `archived` dispatch reason, or an open `workspace_deletions` request. |
| `close_past_workspace_grant` | `p_org_id text, p_actor text` | nothing. Closes an active Grant row whose date has passed. |
| `open_web_seats` | `p_org_id text, p_user_id text, p_actor text` | nothing. For a phone sign-up: web seats for that person, or for everyone whose seat nobody decided by hand. |

By kind, `redeem_package_code` does this: `grant` starts a Grant through `start_workspace_grant` (its refusals leave the
code unused); `card_only` activates and sets `card_required` when no card is on file; `package` replaces a running
Grant, trial, budget or goodwill with a usage grant paid by invoice (`prepaid`, `continue_billed`, `invoiced`).

## 5. Server-only tables

`discount_codes`, `activation_fees` and `discount_code_redemptions` (when it exists): all rights are revoked from PUBLIC,
`anon` and `authenticated`, and given to `service_role`. A browser cannot read or write them.

## 6. Open security gap

The guard trigger protects the access columns of `organization` only. `organization`, `user_organizations` and `org_seats`
still have row level security off with `anon` rights. See `docs/cross-project/README.md`, "Row Level Security".

## 7. Rollback

The script header says to deal first with the app, engine and back office commits that read `payment_lock` and call these functions. The script ends running Grants (with their override), drops
the triggers and functions, the three lock columns and the setting row. It is lossy once rows exist: which workspaces are locked,
and the `grant` and `card_only` codes (deleted). The rights on `discount_codes` and `activation_fees` are not given back to browsers. Apply 454 again after it: that puts back `redeem_package_code` and
`activate_package_checkout` as they were.
