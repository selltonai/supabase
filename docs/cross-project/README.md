# Cross-Project Contracts - Supabase

This directory documents how all services interact with Supabase and shared database contracts.

---

## Overview

Supabase (PostgreSQL) is the **shared database** for all Sellton services. This document defines:
- Table ownership (which service writes/reads)
- Shared schema contracts
- Row Level Security rules
- Migration conventions

---

## Service Access Patterns

| Service | Access Type | Key Used | RLS? |
|---------|------------|----------|------|
| **selltonai** (frontend) | Read/Write | Anon key | ✅ Enforced |
| **selltonai-modal** (backend) | Full access | Service role | ❌ Bypasses |
| **backoffice** (admin) | Full access | Service role | ❌ Bypasses |
| **selltonai-crawler** | Write only | Service role | ❌ Bypasses |
| **selltonai-onboard** | Write only | Anon key | ✅ Enforced |

**Critical**: All services must filter by `organization_id` for data isolation.

---

## Table Ownership Matrix

### Core Tables

| Table | Primary Writer | Primary Readers | Purpose |
|-------|---------------|-----------------|---------|
| **organization** | selltonai-onboard | All | Organization accounts |
| **user** | selltonai-onboard | All | Canonical user identities and email addresses |
| **user_organizations** | selltonai-onboard | All | User-org membership |
| **internal_support_users** | backoffice | selltonai-modal | Internal staff identities excluded from customer billing |
| **support_workspace_sessions** | backoffice | selltonai, backoffice | Short-lived non-member support access sessions |
| **support_audit_events** | selltonai, backoffice | backoffice | Audit log for support access and actions |
| **support_resource_locks** | selltonai, backoffice | selltonai, backoffice | Optional edit locks for risky support writes |
| **organization_settings** | backoffice, selltonai | All | Per-org settings; selltonai owns CRM deal defaults and the database notification rollout switch |

`organization_settings.company_name` is the public sender identity used by
generated outreach. `selltonai` owns the setting; `selltonai-modal` reads it
and falls back to `organization.name` for existing workspaces where it is
NULL or blank.

### Campaign & Company Tables

| Table | Primary Writer | Primary Readers | Purpose |
|-------|---------------|-----------------|---------|
| **campaigns** | selltonai-modal | selltonai, backoffice | Campaign management |
| **campaign_companies** | selltonai-modal | selltonai | Campaign-company linking |
| **campaign_seed_companies** | selltonai-modal | selltonai | Seed companies for lookalikes |
| **companies** | selltonai-modal, crawler | selltonai, backoffice | Company records |
| **contacts** | selltonai-modal | selltonai, backoffice | Contact records |
| **company_contacts** | selltonai-modal | selltonai | Company-contact relationships |
| **tasks** | selltonai-modal, selltonai | selltonai, backoffice | Shared operational tasks; optional `deal_id` links CRM work |
| **email_reply_events** | selltonai-modal | selltonai dashboard RPC | Idempotent, PII-minimized inbound reply analytics projection |
| **ai_ark_enrollment_runs** | selltonai-modal | backoffice | Idempotency ledger for AI-Ark enrollment recovery |

`email_reply_events` is service-role-only. Its unique
`(organization_id, dedup_key)` contract makes Gmail webhook retries safe. The
dashboard rollup counts one first reply per campaign/thread and excludes
conversational reply sends from the outbound denominator.

### CRM Tables

| Table | Primary Writer | Primary Readers | Purpose |
|-------|---------------|-----------------|---------|
| **crm_lists** | selltonai-modal | selltonai | CRM import lists |
| **crm_list_members** | selltonai-modal | selltonai | Manual memberships for existing contacts/companies in CRM lists |
| **crm_raw_records** | selltonai-modal | selltonai | Raw CSV data |
| **crm_import_jobs** | selltonai-modal | selltonai via Modal API | Durable progress for large CRM CSV imports |
| **company_work_queue** | selltonai-modal (`company_work_cron`) | selltonai (asks through `company_work_*`) | 520: company details to fetch and ticked research to run; service role only |
| **deals** | selltonai, database projection | selltonai, selltonai-modal, backoffice | Authoritative company-scoped CRM opportunities |
| **deal_activities** | selltonai, selltonai-modal, database audit triggers | selltonai, selltonai-modal, backoffice | Deal audit and explicit engagement clock events |
| **crm_deal_projection_failures** | database projection trigger/reconciliation | database operators | Failure ledger that prevents deal sync from breaking contact writes |

`deals.stage` is authoritative. Contact stage events may create or advance a deal,
but never regress it, never auto-win it, and never receive write-back from a manual
deal move. There is at most one open deal per `(organization_id, company_id)`.
`deal_activities.bumps_last_activity` is opt-in so system-created work cannot
accidentally reset future nurture eligibility.

CRM workflow additions:

- `tasks.deal_id` is validated against the task organization, company, and
  contact. Task creation/completion produces idempotent `task_created` /
  `task_completed` activities; only completion bumps `last_activity_at`.
- Open nurture work is unique per deal across `pending`, `in_progress`,
  `scheduled`, and `in_review`; `linkedin_connect` is unique per deal forever.
- Deal owner changes reassign all open deal tasks in the same transaction.
- Closing a deal cancels its open nurture, LinkedIn-connect, and manual-outreach
  tasks. Removing an owner leaves open tasks explicitly unassigned.
- `record_crm_deal_activity_for_contact(...)` is service-role-only and projects
  stable email/LinkedIn provider events idempotently.
- `create_crm_deal(...)` is service-role-only and validates every organization-
  scoped reference before manual creation.
- Notification types `deal_created`, `deal_stage_changed`, and
  `deal_owner_changed` are in-app-only and deduplicated. Reconciliation sets
  `app.crm_suppress_notifications=true` to keep backfills silent. Lifecycle
  notifications remain dark until
  `organization_settings.crm_pipeline_enabled=true` for that organization.
- Reconciliation applies a 13-day activity floor before nurture can scan the
  historical backlog and then chooses the highest-stage active company contact
  as the deal primary.
- CRM flags may be enabled only after the organization-scoped reconciliation
  readiness report has no missing/lagging deals, primary-contact mismatches,
  duplicate open deals, or unresolved projection failures. The database guard
  enforces this for both the operator RPC and direct settings writes.
- Additive task enum values are `nurture_reminder`, `linkedin_connect`, and
  `manual_outreach`; Backoffice generic task aggregation remains compatible.
- Migration `370_deal-delete-and-brief-metadata.sql` adds
  `companies.sales_brief_generated_at`, replaces
  `finish_crm_manual_outreach_copy(...)` with the additive
  `p_reasoning_note` argument, and adds service-role-only
  `delete_crm_deal(organization, deal, actor)`. Deal deletion first cancels
  open deal-workflow tasks, records `cancelled_reason = 'deal_deleted'`, and
  then hard-deletes the deal. Browser roles cannot execute either RPC.
- Migration `next-release/372_crm-company-delete-deal-cleanup.sql` runs that
  same deal cleanup before a company is deleted. This cancels open deal-workflow
  tasks and clears their deal references before the company foreign key clears
  company references. It prevents task-scope validation from seeing a deleted
  deal during a company cascade (KAN-304). Completed task history and normal
  organization/company/contact validation remain intact. Modal list deletion
  and frontend company deletion require no request/response changes.

### Document & Email Tables

| Table | Primary Writer | Primary Readers | Purpose |
|-------|---------------|-----------------|---------|
| **organization_files** | selltonai-modal | selltonai | Uploaded documents |
| **organization_files_chunks** | selltonai-modal | selltonai | Document chunks |
| **email_accounts** | selltonai-gmail-api | selltonai, modal | Gmail OAuth tokens |
| **email_tokens** | selltonai-gmail-api | selltonai-modal | Email token tracking |
| **unmatched_replies** | selltonai-modal | backoffice | Incoming replies that could not be mapped to a contact |

`organization_files.file_category` values currently include `documents`, `transcripts`, `linkedin_voice`, `internal_documents`, `sales_papers`, `sait_guidelines`, `brand_guidelines`, `case_study`, and `sales_scripts`. New values must be added to the Supabase enum and kept aligned in `selltonai`, `selltonai-modal`, and `selltonai-vector-api`.

`organization_files.processing_status` and `organization_files.error_detail` are
owned exclusively by `selltonai-modal` after document analysis starts. A row may
be marked `processed` only after the vector API confirms `success=true` and at
least one chunk. The frontend treats both fields as read-only and may only ask
Modal to retry analysis. `error_detail` is nullable, limited to 500 characters,
and must contain a sanitized, non-secret failure summary.

### Billing Tables

**A workspace delete keeps its billing records (554, GAP-701).** `billing_invoices`, `billing_cycle_charges`,
`billing_credits`, `billing_allowance_deductions` and `billing_customers` have no foreign key to `organization`: their
rows stay after the workspace is deleted (tax records), with the links between them. A new row, or a changed
`organization_id`, must still name an existing workspace (trigger `trg_<table>_workspace_exists`, error 23503 as the
key gave). `org_seats` still cascades. So a query that joins these rows to `organization` can find no workspace for a
deleted one.

| Table | Primary Writer | Primary Readers | Purpose |
|-------|---------------|-----------------|---------|
| **billing_customers** | selltonai-modal | selltonai, backoffice | Workspace billing settings, monthly spend limits, and optional Stripe customer/payment details |
| **billing_invoices** | selltonai-modal | selltonai, backoffice | Usage invoices, totals, Stripe invoice ids, and hosted invoice links |
| **billing_invoice_sequences** | selltonai-modal | selltonai-modal | Year-scoped reservation state for explicit Stripe invoice numbers like `SLTN-2026/100001` |
| **usage** | selltonai-modal | selltonai, backoffice | Billable usage rows linked to generated invoices |
| **billing_settings** | backoffice | backoffice; selltonai-modal and selltonai from their billing releases | One row per price or rule (`usd`, `days`, `count`): activation tiers, 4-week infrastructure and seat prices, the web and phone trials (length and credit, set apart), referral credit and cap |
| **package_codes** | backoffice (create, deactivate); `redeem_package_code` (redeem) | backoffice; selltonai through the function | 530: activation codes of three kinds (`package`, `grant`, `card_only`), one use, bound to a domain or an exact email |
| **discount_codes**, **activation_fees**, **discount_code_redemptions** | selltonai (service role), backoffice | selltonai, backoffice | Server only since 530: no rights for `anon` or `authenticated` |
| **billing_credits** | backoffice (manual, trial); selltonai-modal draws it down from its billing release | backoffice, selltonai-modal | Credits ledger: `trial`, `referral`, `manual`, with remaining amount and expiry |
| **billing_web_trial_operations** | Web trial RPCs invoked by backoffice | backoffice/service_role | Private mutation receipts; atomic retries with one start and end per org |
| **billing_referrals** | selltonai and the mobile service (their releases) | backoffice | Who referred whom, the status, and the credit it earned |

`billing_customers.auto_charge_enabled=false` marks a workspace as non-billable in Stripe. `selltonai-modal` must skip scheduled invoices, bill-now, and manual invoice payment while the flag is false. Usage rows remain unstamped/uninvoiced so monthly spend-limit enforcement can still block work when the configured limit is reached.

Migration `release_1.3.0/370_billing-invoice-link-recovery.sql` must precede the Modal billing-recovery release. It adds internal `billing_invoices.usage_link_state` (`legacy`, `pending`, `awaiting_payment`, `linked`) and the service-role-only `billing_usage_for_period_v1` RPC, aggregating exact half-open UTC periods `[start, end)`. Old writers default to `legacy`, which is excluded from automatic recovery. Modal writes `pending` for weekly invoices and `awaiting_payment` for bill-now invoices; the latter may be linked only after confirmed payment. Invoice linkage uses batches of 250 and retries through the hourly billing cron. New invoices cannot reuse usage from unresolved overlapping invoices.

Migration `release_1.3.0/373_phone-usage-billing-category.sql` keeps the same billing RPC response while classifying Airscale phone finder rows as `phone_discovery_service`, including older uninvoiced rows from contact discovery. Deploy it with the Modal producer fix. Existing paid invoice line items remain unchanged and need an evidence-based reconciliation before any correction.

Migration `next-release/382_billing-model.sql` (KAN-317, billing model B-113 to B-124) is additive. It adds `billing_settings` (seeded with today's prices, the same on stage and production), `billing_credits` and `billing_referrals` (RLS on, `service_role` only), plus nullable columns: `billing_customers.trial_started_at/trial_ends_at/trial_granted_by` (the web trial, one per org), `organization.web_billing_started_at/mobile_billing_started_at/billing_cycle_anchor/fees_paused_at/referral_limit` (product state: the apps write it, backoffice overrides it for fixes), `org_seats.mobile_trial_started_at/mobile_trial_ends_at/mobile_activated_at` (the phone trial and activation, per person) and `activation_fees.tier` (`tier1`, `tier2`, `invoiced`). Apply it before the backoffice release that uses it; the backoffice tolerates the reverse order. selltonai-modal and selltonai read none of it until their own billing releases, so applying it changes no invoice. The weekly seat rate is never stored: it is the 4-week price divided by 4. Readers must tolerate the new columns missing during staggered environment upgrades.

Migration `next-release/384_billing-web-trial-transactions.sql` must follow 382 before deploying the updated backoffice trial actions. Its service-role-only RPCs `start_billing_web_trial` and `end_billing_web_trial` accept `p_organization_id`, `p_actor`, `p_operation_id` (UUID), and `p_now` (timestamptz, optional server-clock default). They serialize on the organization row and atomically save trial dates, credits and a durable `billing_web_trial_operations` receipt. Replaying the same UUID, organization, actor and action returns the original JSON result without duplicate credit or audit. New independent starts are refused after any prior trial; new ends are refused after the trial ends. SQLSTATE `23514` is a trial/settings refusal, `22023` is invalid input or a mismatched replay, and `P0002` is an unknown organization. Audit failure is best effort and never rolls back the action. Receipt rows have RLS enabled, no browser grants, and only SELECT granted to service_role; mutations occur through the definer RPCs.

`billing_credits.trial_product` is nullable and accepts `web` or `mobile` only for `kind=trial`. The new start RPC marks its credit `web`; End closes only positive `web` credits. Migration 384 backfills only the known legacy `source=backoffice_trial`; unknown/card/mobile sources remain unclassified and are preserved. Future web/mobile trial producers must populate their own product marker before enabling the shared billing release. Existing manual and referral credits remain NULL. Current invoices and public HTTP payloads are unchanged.

Run the disposable PostgreSQL contract checks without installing dependencies into this repository:

```bash
npm install --prefix /tmp/sellton-billing-contract @electric-sql/pglite@0.3.16 --ignore-scripts --no-audit --no-fund
PGLITE_MODULE_PATH=/tmp/sellton-billing-contract/node_modules/@electric-sql/pglite/dist/index.js node tests/run-billing-web-trial-contract.mjs
```

This uses the actual billing migrations with a focused fixture and covers atomic rollback, replay, role grants, credit product scoping, settings, audit failure, and reapplication. PGlite uses a single connection; separate-session lock contention and the live runner still require stage verification.

Monthly limits count all billable usage occurring in the calendar month exactly once, independent of `usage.invoice_id`, plus infrastructure/user fees on nonfailed invoices ending in the month and pending current-cycle fees. Usage from the previous month on a weekly invoice is excluded. Existing spend-limit response fields and dispatch-suspension contracts are preserved; invoice totals remain unchanged. Legacy invoice-link reconciliation requires explicit subtotal/period validation and is not part of the schema migration.

### Usage Analytics projection

Migration `345_usage-analytics-projection.sql` adds the internal, trigger-maintained `usage_analytics_projection_*` relations and `analytics_usage_rollup_v3(...)`. `selltonai` is the only interactive reader, through its authenticated `/api/analytics/usage-rollup` BFF route; `selltonai-modal` continues to write `public.usage` unchanged. The projection must be historically backfilled in bounded batches and marked complete before deploying the v3 route. The v3 function does not serve partial data or fall back to raw-row scans when that marker is absent.

Billing work-access overrides live on the singular `organization` table because some workspaces do not have `billing_customers` rows yet. Backoffice writes the override fields, while `selltonai-modal` and `selltonai` enforce the effective decision.

```sql
work_access_mode text not null default 'auto'
work_access_reason text
work_access_until timestamptz
work_access_updated_by text
work_access_updated_at timestamptz
```

Allowed `work_access_mode` values:

- `auto`: follow billing and spend-limit automation.
- `force_allow`: allow billable/outbound work even when billing is suspended.
- `force_block`: block billable/outbound work even when billing is healthy.

The legacy dispatch mirror remains on `organization`:

```sql
dispatch_suspended boolean
dispatch_suspended_reason text
dispatch_suspended_at timestamptz
```

During staggered environment upgrades, readers must tolerate missing `work_access_*` columns and fall back to the legacy dispatch fields.

Backoffice reads `backoffice_billing_workspace_rollup_v1(p_start, p_end)` for the `/billing`
workspace list when available. The function is additive and returns one row per workspace with
usage, uninvoiced usage, invoices, billing customer state, and organization work-access fields for a
selected period.

### ICP & Settings Tables

| Table | Primary Writer | Primary Readers | Purpose |
|-------|---------------|-----------------|---------|
| **organization_icp_linkedin_urls** | selltonai-modal | selltonai | ICP URL lists |
| **style_guidelines** | selltonai-modal | selltonai | Writing style guidelines |
| **deep_research_settings** | selltonai-modal | selltonai | Research provider settings |
| **prompts** | backoffice, selltonai-modal sync script | selltonai-modal, backoffice | Global master Jinja prompt templates |
| **org_prompt_overrides** | backoffice | selltonai-modal, backoffice | Optional per-workspace prompt override content |
| **prompt_revisions** | backoffice | backoffice | Prompt edit snapshots for audit and rollback |

Prompt resolution in `selltonai-modal` is override → master → checked-in file fallback.
Master prompts are workspace-independent; workspace-specific modifications live only in
`org_prompt_overrides`.

### Onboarding Tables

| Table | Primary Writer | Primary Readers | Purpose |
|-------|---------------|-----------------|---------|
| **onboarding_research** | selltonai-modal | selltonai | V1/V2 onboarding research state |
| **onboarding_funnel_events** | selltonai, selltonai-modal | selltonai, backoffice | Funnel transition audit log |
| **onboarding_reengagement_sends** | backoffice | backoffice | Idempotent onboarding lifecycle email send ledger |
| **email_sequence_steps** | backoffice | backoffice | Configurable onboarding lifecycle email drip steps |
| **email_suppressions** | backoffice | backoffice | Manual suppressions for lifecycle/broadcast sends |
| **outreach_email_suppressions** | selltonai-modal, gmail-api, selltonai | selltonai-modal, gmail-api, selltonai | Prospect addresses never written to or sent to again (hard bounce, unknown recipient, manual); one list across all workspaces (545) |
| **outreach_email_unsubscribes** | selltonai | selltonai, gmail-api, selltonai-modal | Addresses that clicked the unsubscribe link of one workspace's email; stops email from that workspace only (547) |
| **email_broadcasts** | backoffice | backoffice | Reserved operator broadcast definitions |
| **email_broadcast_sends** | backoffice | backoffice | Reserved broadcast send ledger |
| **avatar_interviews** | selltonai | selltonai-modal, selltonai | Retell call tracking for onboarding and sender voice |
| **sender_voice** | selltonai-modal | selltonai | Per-user LinkedIn writing voice distilled from Retell |

Backoffice drains active `email_sequence_steps` via `emails:tick`.
Migration `344_email-sequence-audience-mode.sql` adds `audience_mode` with
`not_activated` as the default for existing and new rows. In this mode Backoffice
targets every workspace old enough for the step while `activation_paid_at` is
null and no `billing_customers.card_brand/card_last4` exists. The optional
`funnel_stage` mode preserves `find_funnel_dropouts()` targeting. Both modes use
`onboarding_reengagement_sends` for per-workspace/step idempotency and honor
`email_suppressions` before delivery.

Migration `next-release/422_backoffice-cs-agent-core.sql` widens `audience_mode` with `chase` (workspaces in a
customer-success stage, each email approved as a `cs_recommendations` row) and `segment` (a group of workspaces
approved as one batch), and adds the nullable `email_sequence_steps.signup_source` (`web` | `mobile`; NULL = no
filter) so a step can be kept to workspaces created on the web or on the phone. Existing rows are unchanged.

### Backoffice Customer Success Tables

| Table | Primary Writer | Primary Readers | Purpose |
|-------|---------------|-----------------|---------|
| **cs_threads** | backoffice | backoffice | A staff user's chat thread with the customer-success agent, about all workspaces or one |
| **cs_messages** | backoffice | backoffice | The messages of a thread, with what the agent read to answer |
| **cs_briefs** | backoffice | backoffice | The morning brief, one row per day and scope (`global` or a workspace) |
| **cs_recommendations** | backoffice | backoffice | What the agent or a staff user proposes for a workspace, its approval, execution and outcome |
| **cs_costs** | backoffice | backoffice | The backoffice's own model and data spend, one row per call; never invoiced |

Migration `next-release/422_backoffice-cs-agent-core.sql` adds these five tables. They are additive, RLS is on with
no policies, and `anon` and `authenticated` hold no privileges: only the service role reads or writes. No other
service reads them. `cs_recommendations` holds a row in `approved`, `executed` or `failed` only with `approved_by`
and `approved_at` set, and `dedupe_key` (unique when set) keeps a proposal single per workspace, kind and period.
`cs_costs` is not the customers' ledger: the backoffice writes no row to `usage`, which stays Modal's. Deleting an
organization deletes its threads, messages, briefs and proposals; its cost rows stay with `organization_id` NULL.
The contract runs on a disposable database with `tests/run-backoffice-cs-agent-core-contract.sh`.

| Function / column | Writer | Readers | Purpose |
|-------|---------------|-----------------|---------|
| **backoffice_cs_segment_inputs_v1()** | (read-only) | backoffice | One row per organization with `deleted = false`: the lifecycle classifier's inputs |
| **backoffice_cs_workspace_facts_v1(p_org text)** | (read-only) | backoffice | One workspace's facts as one jsonb object (aggregates and the workspace's own data) |
| **user_profiles.last_seen_at** | selltonai, later the mobile service (their releases) | backoffice | When the person was last seen in the workspace, written at most hourly |
| **user_profiles.consent_marketing_at** | selltonai, later the mobile service (their releases) | backoffice | When the person agreed to marketing email; NULL = no consent |

Migration `next-release/423_backoffice-cs-agent-facts.sql` adds the two functions and the two nullable columns
(`user_profiles` has one row per person and workspace, so both are per workspace). Both functions are STABLE,
SECURITY INVOKER, `search_path = public`, and executable by the service role only. The rollup reads each source
table once, grouped by `organization_id`; the facts read filters every table by the workspace. The facts never hold
a prospect's name, a prospect's email address or a reply body; `segment` and `health_score` are null (the backoffice
computes them). A human action is a task completed or created by a member of the workspace (`user_organizations`),
a play created, or a file uploaded: rows written as `api`, NULL or by a non-member (support staff) do not count.
Nothing writes the two columns in 423; until a writer ships, every member reads as never seen and without consent.
The backoffice builds the same rows from the tables while the functions are missing. The contract runs on a
disposable database with `tests/run-backoffice-cs-agent-facts-contract.sh`.

| Table | Primary Writer | Primary Readers | Purpose |
|-------|---------------|-----------------|---------|
| **workspace_plans** | backoffice | backoffice; selltonai-modal later (its billing release) | A workspace's commercial plan (`self_serve`, `pilot`, `deployment`) with the deal's own fee, included usage, term, seats and success criteria |
| **workspace_price_overrides** | backoffice | backoffice; selltonai-modal later (its billing release) | A price per workspace, or per person for a seat, for a price-list item (`billing_settings` key), as `value_usd` or `percent` off |
| **workspace_allowances** | backoffice | backoffice | A usage limit (amount, end time, or both) the backoffice enforces through the work-access override, with its 15-minute job's spend and claim |
| **seat_discounts** | backoffice | backoffice; selltonai-modal later (its billing release) | A time-boxed percent off a seat (`mobile_seat`, `web_seat`), per workspace or per person; never on usage |
| **trial_policies** | backoffice | backoffice | The trial policy per door and segment; every change is a row |
| **discount_policies** | backoffice | backoffice | The seat-discount policy per door, segment and product; every change is a row |
| **connection_ledger** | backoffice (nightly, correctable by staff) | backoffice | Which person held which provider account from when to when, and its monthly cost |
| **workspace_company_profile** | backoffice | backoffice | The company data held per workspace, and the signals watchlist (`watch`, `watch_reason`) |
| **cs_customer_signals** | backoffice | backoffice | A Brain signal on a watched company, one row per `brain_signal_id`, with the agent's grade and who handled it |
| **cs_brain_cursor** | backoffice | backoffice | The backoffice's own place in the Brain's signals feed, one row per environment (not `brain_signal_cursor`) |

Migration `next-release/427_backoffice-cs-agent-commercial.sql` adds these ten tables. They are additive, RLS is on
with no policies, and `anon` and `authenticated` hold no privileges: only the service role reads or writes. No price
value changes and no `billing_settings` row is written. A plan, price override, allowance or seat discount reaches
`active` (or a later state) only with `approved_by` and `approved_at`; a policy row is `current` (or `superseded`)
only with `confirmed_by` and `confirmed_at`, and `mode = 'auto'` or `autonomy_enabled` needs its default terms. The
trial and discount caps are CHECKs on the rows. The seed is one current `trial_policies` row per door (`web`,
`mobile`) and one `discount_policies` row for the phone seat, with caps and `mode = 'manual'` only: no default terms.
At most one active plan and one active allowance per workspace, and one active seat discount per workspace, product
and person. `dedupe_key` (unique when set) makes an insert single, as on `cs_recommendations`. Nothing outside the
backoffice reads these tables until Modal's billing release, so nothing here changes what is billed. Deleting an
organization deletes its rows; its `connection_ledger` rows stay with `organization_id` NULL. The contract runs on a
disposable database with `tests/run-backoffice-cs-agent-commercial-contract.sh`.

| Table | Primary Writer | Primary Readers | Purpose |
|-------|---------------|-----------------|---------|
| **workspace_deletions** | backoffice (the request and its own parts); selltonai-modal, the mobile service, the vector service and the gmail-api service each write only their own part's columns (their releases) | backoffice, and each of those services for its own part | A workspace archive or delete request, drained by every system for its part, and kept as the receipt |

Migration `next-release/428_backoffice-cs-agent-deletion.sql` adds this table. It is additive, RLS is on with no
policies, and `anon` and `authenticated` hold no privileges: only the service role reads or writes.
`organization_id` is plain text with no foreign key, so the row outlives the organization it removed. `systems`
lists the parts that apply (`supabase`, `pinecone`, `mongo`, `gmail_api`, `unipile`, `mobile`, `stripe`, `clerk`).
A service claims a listed part by setting `<part>_claimed_at` and `<part>_claimed_by` where they are NULL (or the
claim is stale), then writes `<part>_receipt`, a jsonb object with `status` `done`, `failed` or `skipped` and its
counts and times; each part has its own columns, so services never overwrite each other's receipt. In `delete` mode
no part is claimed before `purge_not_before` (at least 24 hours after `requested_at`). A request runs only once
`confirmed_at` is set, and is `completed` only when every listed part is `done` or `skipped`. At most one open
request (`pending`, `running`, `failed`) per organization. The contract runs on a disposable database with
`tests/run-backoffice-cs-agent-deletion-contract.sh`.

| Table | Primary Writer | Primary Readers | Purpose |
|-------|---------------|-----------------|---------|
| **workspace_economics** | backoffice (nightly) | backoffice | A workspace's (or one person's) revenue, costs, contribution and margin in one 4-week cycle, with the inputs they came from |

Migration `next-release/430_backoffice-cs-agent-economics.sql` adds this table. It is additive, RLS is on with no
policies, and `anon` and `authenticated` hold no privileges: only the service role reads or writes. One row per
workspace (`user_id` NULL) and one per person (`user_id` set) for each cycle `[cycle_start, cycle_end)`: seat,
workspace and usage revenue, the usage's original cost, the provider cost, the allocated infrastructure, the
contribution and the margin percent, plus `inputs` (a jsonb object naming where each number came from) and
`computed_at`. The backoffice computes every number; the table checks the arithmetic (`contribution_usd` is the
revenue minus the costs, `margin_percent` is NULL without revenue) and that no revenue or cost is negative. Unique on
(`organization_id`, coalesce(`user_id`, ''), `cycle_start`): `user_key` is that coalesce as a stored generated column,
so the nightly upsert names `on_conflict=organization_id,user_key,cycle_start`; it is never written. Deleting an
organization deletes its rows. `usage`, `billing_settings`, `billing_invoices`, `billing_credits` and
`connection_ledger` are read to fill it and are not changed. The contract runs on a disposable database with
`tests/run-backoffice-cs-agent-economics-contract.sh`.

| Function | Writer | Readers | Purpose |
|-------|---------------|-----------------|---------|
| **backoffice_cs_segment_inputs_v1()** (as 432 redefines it) | (read-only) | backoffice | The rollup of 423; its trial columns read an active trial allowance as the trial |
| **backoffice_cs_workspace_facts_v1(p_org text)** (as 432 redefines it) | (read-only) | backoffice | The facts of 423; `billing.trial_*` read the same trial, `billing.trial_source` says which row, `billing.paying` has one definition |

Migration `next-release/432_backoffice-cs-agent-trial-facts.sql` replaces the two functions of 423 with the same
signatures and return types (CREATE OR REPLACE); no table, column, index or row changes, and both stay STABLE,
SECURITY INVOKER, `search_path = public`, service role only. A workspace's trial is its own trial while it runs (the
web trial in `billing_customers`, or for a phone-first workspace the phone trial in `org_seats`), else an active
`workspace_allowances` row of kind `trial` (427), else its own trial as recorded. A workspace is paying when
`organization.web_billing_started_at` or `mobile_billing_started_at` is set, when `billing_customers.billing_started_at`
is set with status `active` or `past_due`, or when an invoice was paid in the last 60 days. The backoffice applies
the same definitions when it grants terms and reads either shape, so this file and the backoffice build can ship in
either order. The rollback restores 423's definitions exactly. The contract runs on a disposable database with
`tests/run-backoffice-cs-agent-trial-facts-contract.sh`.

| Table | Primary Writer | Primary Readers | Purpose |
|-------|---------------|-----------------|---------|
| **cs_settings** | backoffice (a super admin, /cs/settings) | backoffice (the agent's model client) | Runtime settings of the customer-success agent, one row per key; first key `cs_llm_daily_usd_cap` |
| **cs_settings_history** | the database (a trigger on cs_settings) | backoffice | Every insert, update and delete of a cs_settings row, append-only |

Migration `next-release/433_backoffice-cs-agent-settings.sql` adds these two tables. They are additive, RLS is on with
no policies, and `anon` and `authenticated` hold no table or function privileges: only the service role reads or
writes. `cs_settings` has one row per `key` (`^[a-z][a-z0-9_]{0,79}$`) with a jsonb `value`, `updated_by` (the
person's email, required), `updated_at` (set by the database on every write) and `reason`. The known key
`cs_llm_daily_usd_cap` is a JSON number from 1 to 500: the agent's model spend cap per UTC day, in USD, over the
backoffice's `CS_LLM_DAILY_USD_CAP`; the backoffice reads it at most once a minute. Nothing is seeded, so nothing
changes until a super admin saves a value. A trigger writes every change to `cs_settings_history` (operation, old and
new value, who, why, when), which refuses updates, deletes and truncate. The contract runs on a disposable database
with `tests/run-backoffice-cs-agent-settings-contract.sh`.

| Function | Writer | Readers | Purpose |
|-------|---------------|-----------------|---------|
| **backoffice_cs_workspace_facts_v1(p_org text)** (as 434 redefines it) | (read-only) | backoffice | The facts of 432 and a new top-level key `plan`: the workspace's active pilot or deployment (`workspace_plans`, 427), or null |

Migration `next-release/434_backoffice-cs-agent-plan-facts.sql` replaces the facts function of 432 with the same
signature and return type (CREATE OR REPLACE); no table, column, index or row changes, it stays STABLE, SECURITY
INVOKER, `search_path = public`, service role only, and `backoffice_cs_segment_inputs_v1()` is not touched. Every key
432 returns is unchanged. `plan` is the `workspace_plans` row with status `active` and plan `pilot` or `deployment`
(an active `self_serve` plan, or a plan proposed, converted, ended or cancelled, is null): `kind`, `status`
(`active`), `term_start` and `term_end` (dates), `term_days` (`term_end - term_start`), `days_elapsed` (UTC days since
`term_start`, at least 0; null without dates), `fee_usd`, `included_usage_usd` and `seats_included` as stored, and
`success_criteria`, the stored object's entries whose value is a number (any other stored shape reads as `{}`). The
backoffice's playbook reads it (a pilot behind its success criteria past half its term, a deployment three quarters
through its term) and reads a missing `plan` as no plan, so this file and the backoffice build can ship in either
order. The rollback restores 432's definition exactly. The contract runs on a disposable database with
`tests/run-backoffice-cs-agent-plan-facts-contract.sh`.

| Table | Primary Writer | Primary Readers | Purpose |
|-------|---------------|-----------------|---------|
| **people_search_requests** | selltonai (play save route), selltonai-modal (closes it) | selltonai-modal (people_research_cron) | Roles added to a launched play: one row per save, the added titles only |
| **people_search_request_companies** | selltonai-modal (people_research_cron) | selltonai-modal | One company of a request: the claim before the search is paid for, then its outcome |

Migration `next-release/435_people-search-requests.sql` adds these two tables. They are additive, RLS is on with no
policies, and `anon` and `authenticated` hold no privileges: only the service role reads or writes. The roles queue
used to live in `campaigns.metadata.people_search_pending`, which other writers overwrote. A request is `pending`
until Modal closes it as `done` (every company in `company_ids`, the play's approved companies when its first run
started, has a row) or `excluded` (a play on the rep's existing connections, or a cancelled play). Modal claims a
company by inserting its row; the primary key (`request_id`, `company_id`) makes the claim atomic, so no company is
paid for twice. A release (spend limit, AI Ark unavailable) deletes the row. Counts are counted from the rows.

Since `next-release/437_campaigns-play-own-targeting.sql` a request closes only when every company has a row with
`done_at` set (searched, failed or skipped). A released company has no row, so the request stays `pending` and a later
run takes the company again; a row with `done_at` NULL older than Modal's stale window (30 minutes, above the cron's
900 s timeout) is a claim whose run died, and Modal deletes it so the company is taken again. A row with `done_at` set
is never taken again. 437 also adds `campaigns.play_own_targeting text[]` (NULL means none): which of `job_titles`,
`company_size` and `regions` a play with an ICP profile set for itself on the edit page. The app's save route writes
it; Modal reads it, and reads the old `campaigns.metadata.play_own_targeting` key only while the column is NULL. The
migration copies the existing metadata values into the column once; the app no longer writes the key.

### Locked workspaces and the Grant (530)

Contract: `docs/contracts/PAYMENT_LOCK_V1.md` (columns, triggers, every function with arguments and answers).

| Who | What it does with the lock |
|-----|----------------------------|
| **supabase** | Owns `organization.payment_lock` (`not_paid`, `grant_ended`, `card_required` or NULL), `package_codes.kind`, the trigger that locks a new sign-up (behind `billing_settings` `lock_new_workspaces`), the guard trigger and the functions |
| **backoffice** | Gives, extends and ends a Grant, locks unpaid workspaces, creates codes, writes the switch. Calls the functions with the service role |
| **selltonai** (app) | Redeems codes (`redeem_package_code`), buys a package (`activate_package_checkout`), free activation (`activate_with_discount_code`), and refuses work and payment routes while the lock holds |
| **selltonai-modal** (engine) | Calls `payment_lock_card_added` after a card is stored and `payment_lock_card_removed` when it is removed. Refuses spending work while the lock holds |
| **mobile service** | Reads nothing here. The lock closes the web, not the phone app |

Order of reading: a running work-access override (`force_allow`, not ended) beats the lock. Without the column, or with NULL, a workspace is open. Which lock reasons the app and the engine show and how they gate each route lives in their own repositories.

### The new engine's rows (548 to 553, lane D1 for `sellton-new-engine`)

All are service role only (RLS on, no policies; anon and authenticated have no rights), called by `sellton-new-engine`
through PostgREST. Each migration has a contract test in `tests/` (`bash tests/run-<name>-contract.sh`).

| Table or function | Migration | Owner of the rows | Other readers | What it is |
|---|---|---|---|---|
| `engine_limits_add(p_org_id, p_user_id, p_kind, p_period, p_counts jsonb) -> jsonb` | 548 (D1-6) | sellton-new-engine | none | atomic key-by-key add to a 444 `engine_limits` month or day row; answers the row's counts (E-M1, GAP-1044) |
| `engine_play_leases`, `engine_play_lock(p_org_id, p_play_id, p_holder, p_seconds) -> boolean`, `engine_play_unlock(...)` | 548 (D1-6) | sellton-new-engine | none | one lease row per held play, on the database's clock. A lease row, not an advisory lock: each PostgREST RPC is its own transaction on a pooled connection, so a transaction lock ends with the call and a session lock stays on the wrong connection |
| `play_members`, view `play_members_json` | 549 (D1-8) | sellton-new-engine | none | a play's companies and people, one row each, replacing the JSON lists in `campaigns.metadata.mobile` (E-M2); the view gives the old lists for one release of dual reads |
| `engine_providers`, `engine_switch_provider(...)` | 550 (D1-12) | sellton-new-engine; the judge and an operator switch | none | writer, reader and voice provider per workspace or global, with the judge's last run; a switch needs `judge_passed` unless forced (E-R3). No keys are stored |
| `engine_actions.dedup_key` (unique since 442), `inbound_events` | 551 (D1-10) | sellton-new-engine | none | the dedup key documented (`{kind}:{play}:{person}:{step}:{version}`, E-R4); every inbound event written before parsing, `dropped` rows with their reason, pruned at 30 days by the engine (E-R1) |
| `tasks` + `snoozed_until`, `source_kind`, `source_id`, `proposed`, `prepared_kind`, `prepared_id` | 552 (D1-13) | selltonai, selltonai-modal (as before); sellton-new-engine for its own tasks | selltonai-gmail-api | six nullable columns for the engine's tasks (E-T1); nothing existing changes. Due, priority and owner reuse `due_date`, `priority` and `assigned_to_user_id`. Tasks the engine writes show in the web's task lists and counts (`source_kind IS NOT NULL` marks them) |
| `crm_undo_delete` (521's, one more keep condition) | 553 (D1-28) | selltonai-modal and selltonai, through `crm_undo_import` | sellton-new-engine (its sent rows) | an import's undo keeps a person with a row in `campaign_emails`. The engine's send log reuses the web's contact for an address and writes no `campaign_contacts` row, and `campaign_emails.contact_id` cascades, so before 553 an undo could delete the person and the engine's sent rows (GAP-1062). The person counts as `kept` |

Stage's whole schema, as one file that loads into an empty Supabase Postgres (no rows, grants as stage's), is
`operations/schema-dumps/stage-schema.sql`; how it is made and checked: `operations/schema-dumps/README.md`.
---

## Schema Contracts

The canonical core tables use the singular names `organization` and `user`. The membership join
table remains plural as `user_organizations`. Consumers must not substitute plural
`organizations` or `users` endpoints: those relations do not exist in production.

### organization

```sql
CREATE TABLE organization (
  id text PRIMARY KEY,  -- Clerk org ID
  name text NOT NULL,
  created_at timestamptz DEFAULT now(),
  updated_at timestamptz DEFAULT now()
);
```

**Written by**: selltonai-onboard (create), backoffice (update)  
**Read by**: All services  
**Constraints**: `id` must match Clerk organization ID

---

### campaigns

```sql
CREATE TABLE campaigns (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text NOT NULL REFERENCES organization(id),
  name text NOT NULL,
  status campaign_status DEFAULT 'draft',
  lead_source text CHECK (lead_source IN ('csv', 'template_csv', 'crm_list', 'manual', 'b2b_search', 'research')),
  allow_competitor_outreach boolean DEFAULT false,
  total_companies integer DEFAULT 0,
  -- ... many more fields
  created_at timestamptz DEFAULT now(),
  updated_at timestamptz DEFAULT now()
);
```

**Written by**: selltonai-modal (CRUD)  
**Read by**: selltonai (display), backoffice (oversight)  
**Critical Fields**: `status`, `lead_source`, `total_companies`, `allow_competitor_outreach` - must be kept current

Competitor exclusion is always active. `allow_competitor_outreach` remains as a deprecated compatibility column and must stay `false`; `selltonai-modal` marks detected competitor companies and skips task/email drafting.

**Status Values**: `draft`, `active`, `paused`, `discovery_completed`, `completed` (legacy final), `fully_completed`, `cancelled`

---

### companies

```sql
CREATE TABLE companies (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text NOT NULL REFERENCES organizations(id),
  name text NOT NULL,
  processing_status text DEFAULT 'scheduled' CHECK (processing_status IN ('scheduled', 'processing', 'processed', 'failed', 'blocked_by_icp', 'imported')),
  is_competitor boolean DEFAULT false,
  competitor_detection_source text,
  competitor_detection_reason text,
  competitor_detection_confidence numeric(4,3),
  crm_list_id text,  -- From CRM import
  -- ... enrichment fields (JSONB)
  created_at timestamptz DEFAULT now(),
  updated_at timestamptz DEFAULT now()
);
```

**Written by**: selltonai-modal (CRUD), selltonai-crawler (enrichment updates)  
**Read by**: selltonai (display), backoffice (oversight)  
**Unique**: `(organization_id, name)` for upsert operations

Competitor classification lives on `companies`. `is_competitor=true` is global to the organization, and campaigns must always skip those companies for outreach.

---

### contacts

```sql
CREATE TABLE contacts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text NOT NULL REFERENCES organizations(id),
  email text,
  linkedin_provider_id text,
  pipeline_stage text DEFAULT 'prospect',
  processing_status text DEFAULT 'pending',
  last_reply_sentiment text,
  last_reply_sub_intent text,
  last_reply_at timestamptz,
  automation_hold_at timestamptz,
  automation_hold_reason text,
  -- ... enrichment fields (JSONB)
  created_at timestamptz DEFAULT now(),
  updated_at timestamptz DEFAULT now()
);
```

**Written by**: selltonai-modal (CRUD)
**Read by**: selltonai (display), backoffice (oversight)
**Unique**: `(organization_id, email)` - one contact per email per org
**Cleanup status**: `phantom_pending_rediscovery` marks legacy placeholder contacts. These rows are preserved, but selltonai-modal treats them as non-real contacts for AI-Ark enrollment recovery.

`contacts.linkedin_provider_id` is the nullable LinkedIn member URN used by
`selltonai` to resolve inbound messages and relationship events to an existing
contact. The database owns the column and the partial
`(organization_id, linkedin_provider_id)` lookup index. Application writers fill
only missing values; the ordered stage manifest creates this contract before the
one-time thread backfill.

`contacts.stop_drafts` remains the outbound sequence/sender boundary and is
still honored by campaign send and claim loops. `contacts.automation_hold_at`
is the distinct hard-stop contract read by CRM next-best-action, deal nurture,
and LinkedIn reply drafting; unsubscribe and do-not-contact remain independent
canonical suppression markers. The Stage BFF writes the hold for negative
manual LinkedIn takeovers and DNC changes, while selltonai-modal writes it for
email unsubscribe requests.

Deal-card notes are written atomically to `contact_notes` (the canonical copy
and decision-context store) and to a linked `deal_activities` audit row through
the service-role-only `add_crm_deal_note` RPC. Manual stage mutations may pass
an optional reason through the five-argument `update_crm_deal` overload; the
reason is stored on `stage_change.metadata.reason` and the legacy four-argument
RPC remains supported.

---

### ai_ark_enrollment_runs

```sql
CREATE TABLE ai_ark_enrollment_runs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  enrollment_id text NOT NULL,
  campaign_id uuid NOT NULL REFERENCES campaigns(id),
  company_id uuid NOT NULL REFERENCES companies(id),
  organization_id text NOT NULL REFERENCES organizations(id),
  status text NOT NULL DEFAULT 'running',
  result_count integer NOT NULL DEFAULT 0,
  error_message text,
  run_at timestamptz DEFAULT now(),
  updated_at timestamptz DEFAULT now()
);
```

**Written by**: selltonai-modal campaign start recovery
**Read by**: backoffice/support
**Unique**: `(enrollment_id, company_id)` prevents duplicate AI-Ark searches for the same campaign/company

---

### unmatched_replies

```sql
CREATE TABLE unmatched_replies (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text NOT NULL REFERENCES organizations(id),
  email_id text,
  thread_id text,
  account_id text,
  from_email text,
  to_emails text[] DEFAULT '{}',
  raw_payload jsonb DEFAULT '{}',
  classification_snapshot jsonb DEFAULT '{}',
  resolution_status text DEFAULT 'unmatched',
  resolved_contact_id uuid REFERENCES contacts(id),
  resolved_company_id uuid REFERENCES companies(id),
  resolved_campaign_id uuid REFERENCES campaigns(id),
  received_at timestamptz DEFAULT now()
);
```

**Written by**: selltonai-modal incoming email webhook
**Read by**: backoffice/support
**Unique**: `email_id` when present, so webhook retries do not duplicate persisted orphan replies

---

### tasks

```sql
CREATE TABLE tasks (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id text NOT NULL REFERENCES organizations(id),
  task_type text NOT NULL CHECK (task_type IN ('company_verification', 'email_copy', 'call_script', 'follow_up_email')),
  status text DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'rejected', 'completed', 'cancelled')),
  company_id uuid REFERENCES companies(id),
  contact_id uuid REFERENCES contacts(id),
  campaign_id uuid REFERENCES campaigns(id),
  created_at timestamptz DEFAULT now(),
  updated_at timestamptz DEFAULT now()
);
```

**Written by**: selltonai-modal (CRUD)  
**Read by**: selltonai (task review), backoffice (oversight)  
**Critical**: Tasks created in Step 6 of company processing pipeline

---

## Row Level Security (RLS)

### Policy Pattern

Most browser-readable tables enforce organization-scoped RLS. Service-only tables
still have RLS enabled but intentionally expose no `anon`/`authenticated` policy:
all access goes through an authenticated BFF that uses the service role and applies
the resource's finer authorization rules. `deals`, `deal_activities`, and
`crm_deal_projection_failures` use this service-only pattern because CRM members
must be owner-scoped in addition to organization-scoped.

The common direct-browser policy pattern is:

```sql
-- Enable RLS
ALTER TABLE table_name ENABLE ROW LEVEL SECURITY;

-- Select policy
CREATE POLICY "Users can view data for their organization"
  ON table_name FOR SELECT
  USING (organization_id = current_setting('app.current_org_id', true));

-- Insert policy
CREATE POLICY "Users can insert data for their organization"
  ON table_name FOR INSERT
  WITH CHECK (organization_id = current_setting('app.current_org_id', true));

-- Update policy
CREATE POLICY "Users can update data for their organization"
  ON table_name FOR UPDATE
  USING (organization_id = current_setting('app.current_org_id', true));

-- Delete policy
CREATE POLICY "Users can delete data for their organization"
  ON table_name FOR DELETE
  USING (organization_id = current_setting('app.current_org_id', true));
```

**Important**: Service role key bypasses RLS. Anon key enforces RLS.

### Open security gap

`organization`, `user_organizations` and `org_seats` still have row level security off with `anon` rights. The pattern above is not what runs on these three tables, and the table at the top ("RLS? Enforced" for the anon key) does not hold for them. No migration in this repository enables RLS or creates a policy on them. Migration 530 adds only a trigger that refuses `anon` and `authenticated` changes to the access columns of `organization` (`docs/contracts/PAYMENT_LOCK_V1.md`). The rest of these three tables is open to the anon key until this is fixed.

---

## Migration Conventions

### File Location

```
supabase/migrations/
├── release_1.0.0/        # Released migrations
├── release_1.0.2/
├── release_1.0.3/
├── release_1.0.4/
├── release_1.1.1/
└── next-release/         # Unreleased migrations
    ├── 224_create_crm_tables.sql
    ├── 232_add_crm_list_id_column.sql
    └── ...
```

### Naming Convention

```
{number}_{description}.sql

Examples:
224_create_crm_tables.sql
232_add_crm_list_id_column.sql
233_add_imported_status.sql
234_add_both_record_type.sql
```

### Migration Template

```sql
-- Migration: Description
-- Date: YYYY-MM-DD
-- Description: What this migration does
-- Affected services: selltonai, selltonai-modal, etc.

-- SQL changes
ALTER TABLE table_name ADD COLUMN column_name type;

-- Add comment
COMMENT ON COLUMN table_name.column_name IS 'Description of column';

-- Add indexes
CREATE INDEX idx_table_name_column_name ON table_name(column_name);
```

---

## Index Strategy

### Performance Indexes

```sql
-- Organization-scoped queries
CREATE INDEX idx_table_name_org_id ON table_name(organization_id);

-- Status filtering
CREATE INDEX idx_table_name_status ON table_name(status);

-- Compound indexes for common queries
CREATE INDEX idx_table_name_org_status ON table_name(organization_id, status);

-- Partial indexes for specific conditions
CREATE INDEX idx_table_name_pending ON table_name(organization_id, status) 
  WHERE status = 'pending';
```

### Current Performance Indexes

| Table | Indexes | Purpose |
|-------|---------|---------|
| campaigns | org_id, status, created_at | Campaign listing |
| companies | org_id, processing_status, campaign_id | Company filtering |
| contacts | org_id, email, pipeline_stage | Contact search |
| tasks | org_id, status, campaign_id | Task management |
| email_reply_events | org_id, campaign_id, received_at | Dashboard reply conversion rollups |
| crm_raw_records | list_id, org_id, import_status | CRM import queries |

---

## JSONB Field Contracts

### contacts.professional_summary (KAN-305 A4)

Additive migration `migrations/next-release/373_contacts-professional-summary.sql`
must precede deployment of the Modal AI Ark mapper. It defaults to `{}` and holds
department, seniority, function, tenure months, `source: "ai_ark"`, `fetched_at`,
and provider snapshot `as_of`. Modal produces it; LinkedIn context consumes its
bounded professional fields. Keep it separate from LLM `analysis` and Unipile's
`linkedin_profile`. Existing API shapes, contact columns, and RLS are unchanged.

### companies.b2b_result

```typescript
{
  id?: string;
  name?: string;
  website?: string;
  linkedin_url?: string;
  employee_count?: number;
  industries?: string[];
  description?: string;
  // ... other enrichment data
}
```

### companies.icp_score

```typescript
{
  score: number;           // 0-100
  grade: string;           // A, B, C, D, F
  reasons: string[];       // Why this score
  calculated_at: string;   // ISO timestamp
}
```

### contacts.location

```typescript
{
  city?: string;
  state?: string;
  country?: string;
  raw?: string;           // Original location string
}
```

---

## Shared Enums

```sql
-- Company processing status
CREATE TYPE company_processing_status AS ENUM (
  'scheduled', 'processing', 'processed', 'failed', 'blocked_by_icp', 'imported'
);

-- Contact pipeline stage
CREATE TYPE pipeline_stage AS ENUM (
  'prospect', 'appointment_requested', 'qualified', 'proposal', 
  'negotiation', 'won', 'lost', 'not_interested'
);

-- Task type
CREATE TYPE task_type AS ENUM (
  'company_verification', 'email_copy', 'call_script', 'follow_up_email'
);

-- Task status
CREATE TYPE task_status AS ENUM (
  'pending', 'approved', 'rejected', 'completed', 'cancelled'
);
```

**Important**: Enum changes require migration and coordination with all services.

---

## Data Lifecycle

### Campaign Data

```
Created (draft) → Started (active) → Processing (cron) → Completed
                                                    ↓
                                              Tasks created
                                                    ↓
                                            Emails sent
                                                    ↓
                                          Stats aggregated
```

### Company Data

```
Scheduled → Processing → Processed (success)
                    → Failed (error)
                    → Blocked (ICP filter)
                    → Imported (from CRM)
```

### CRM Import Data

```
CSV Upload → Raw records (unknown) → Processing → Extracted
                                                ↓
                                      Companies + Contacts created
                                                ↓
                                      Relationships linked
```

Large CSV imports also write progress into `crm_import_jobs`:

```
queued → importing/raw_import → processing/classification
                                → processing/companies
                                → processing/contacts
                                → processing/relationships
                                → completed
                                → failed
```

`selltonai-modal` is the writer for `crm_import_jobs` and exposes progress to `selltonai` through `GET /lists/{list_id}/import-status`.

---

## Backup & Recovery

### Hetzner migration runner

Self-hosted stage and production PostgreSQL migrations use the explicit operator runner in
`operations/hetzner-migrations/`. Operators pass the exact ordered SQL paths from the checked-out
branch; the runner never scans by numeric prefix because migration numbers collide between branches.

```bash
./operations/hetzner-migrations/migrate.sh status stage
./operations/hetzner-migrations/migrate.sh plan stage migrations/release_1.3.0/344_email-sequence-audience-mode.sql
./operations/hetzner-migrations/migrate.sh apply stage migrations/release_1.3.0/344_email-sequence-audience-mode.sql
```

Migration identity is full repository path plus SHA-256. Applies use `supabase_admin`, take and
validate a full backup, lock per environment, transact each migration together with its private
ledger entry, and notify PostgREST after success. Production additionally requires
`--confirm-production` and refuses schema changes during active logical-replication/standby windows.
See `operations/hetzner-migrations/README.md` for the production command and safety contract.

### Automated Backups

- Supabase handles daily backups
- Point-in-time recovery available
- Retention: 7 days (Pro plan)

### Manual Backups

```bash
# Export database
pg_dump -h db.xxx.supabase.co -U postgres sellton > backup.sql

# Import database
psql -h db.xxx.supabase.co -U postgres sellton < backup.sql
```

---

## Environment Variables

```env
# All services use these
SUPABASE_URL=https://xxx.supabase.co
SUPABASE_ANON_KEY=eyJxxx         # Frontend (RLS enforced)
SUPABASE_SERVICE_ROLE_KEY=eyJxxx  # Backend (RLS bypassed)
```

---

## Testing

### Local Development

```bash
# Start local Supabase
supabase start

# Apply migrations
supabase db reset

# Generate types
supabase gen types typescript --local > src/types/database.ts
```

### Migration Testing

```bash
# Test migration locally
supabase migration up

# Rollback if needed
supabase migration down
```

---

**Last Updated**: May 20, 2026
**Maintained By**: Database team, update on schema changes  
**Purpose**: Shared database contracts for all services


### CRM call tasks (KAN-305)

Apply `375_crm-call-task-type.sql` in its own committed transaction before
`376_crm-call-task-workflows.sql`. `task_type=call` is human work with
`metadata.channel=phone`; it must never enter approve/send dispatch.

Modal calls service-role-only `create_crm_call_task(organization_id, deal_id,
contact_id, actor_user_id, due_date, note, pitch, metadata, source)` using the
`p_`-prefixed named RPC parameters. It returns the task JSON. Source defaults to
`manual`; `reply` and `deal` are automatic sources. The RPC atomically writes the
canonical contact note, its deal activity, and the task; assignee/company/campaign
come from the locked deal. Metadata channel/source/note_id/note_to_ai/pitch/phone
are canonical overrides. Empty notes, >5000-character notes, empty/>60-word
pitches, missing phone, hard contact suppressions, closed deals, unrelated contacts,
and invalid actor/owner organization membership fail the transaction. One open
call per deal is enforced both under the deal lock and by a partial unique index.
`stop_drafts` alone retains its sequence-boundary meaning and does not imply a hold.

The authenticated Next.js BFF and Modal ingress enforce owner-or-manager access
before invoking these service-role RPCs; database membership checks do not grant
manager privileges. SQLSTATE23505 means an existing open call,23514 means a
scope/safety/lifecycle violation,22023 means invalid input andP0002 means not found.

Next.js uses `snooze_crm_call_task(p_organization_id,p_task_id,p_actor_user_id)` to
move a pending task to `max(now,due_date)+1day`. Completion remains the existing
owner-authorized Tasks update. Calls allow pending/completed/cancelled/failed;
terminal calls cannot reopen or change into sendable task types. Existing generic
deal owner sync and task activity auditing apply unchanged. Deal close/delete
cancel pending calls, and FK contact/deal deletion retains cancelled history.

`call_due` extends the existing notifications CHECK without removing any installed
types. `notify_call_tasks` is an application-managed user_profiles notification
preferences JSONB key; no dedicated database column or backfill is required.

Run `bash tests/run-crm-call-contract.sh` for disposable PostgreSQL15 tests,
including repeat migration application, tenant boundaries, suppression, atomicity,
deduplication, ownership, snooze/completion/close/delete and dispatch prevention.
The bootstrap deliberately models the touched schema and loads the real existing
352 workflow functions; it is not a full deployed-schema replay.

Automatic sources additionally require `metadata.trigger.signal_id` and an explicit
`metadata.trigger.inbound_id` (JSON null when there was no inbound). Creation
rechecks organization `crm_automation_enabled`, latest inbound activity identity
(ordered by created_at then id descending), and reply/deal signal identity after
pitch generation. Deal signal IDs are stage_updated_at timestamps; reply signal IDs
are inbound deal_activity UUIDs. A second unique index includes terminal tasks so
an automatic signal cannot recreate a call after completion. Manual calls remain
repeatable after completion. Reason-only hard holds and future ooo_until values
are also rechecked before persistence.

The service-only `crm_call_scan_state` table stores each organization's last
scanned deal UUID and last scan timestamp. Modal uses resumable keyset pagination
and least-recently-scanned organization ordering so bounded passes do not starve
later deals or organizations. The organization FK cascades on deletion; the deal
cursor intentionally has no FK and survives deal deletion. RLS has no browser
policies; only service_role has SELECT/INSERT/UPDATE/DELETE privileges.

Call workflow migration376 was corrected by immutable follow-up377: the actual
stage `task_status` enum has `failed`, not `rejected` or `approved`. Apply377 after
376 before using calls. The disposable fixture now uses the exact verified stage
status enum. Older schema examples elsewhere in this document are illustrative
and are not an authority for deployed enum values.
