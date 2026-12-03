# CRM contract (K-1): tables, codes, functions, jobs and hooks

Status: DRAFT for the four lanes (DB, M, W, I). Done when merged (docs only) and M, W and I have each written "agreed" in the PR.
Owner: LANE DB. Sections 7.3, 8 and 9 carry LANE I's connector part (`NOTES_LANE_I_CRM.md` K-I.1 to K-I.7, I-4 and its six decisions, confirmed by Borce 2026-12-01) as written there; the differences are named in 9.2.
Plans of record: `PLAN_SELLTON_CRM_CORE_2026_11_30.md` (C1 to C40) and `PLAN_SELLTON_CRM_AND_CONNECTORS_A_TO_Z_2026_11_30.md` (C41 to C81), both confirmed by Borce. Where this file and a plan differ, this file says so in section 13 and the main session decides.

Every later migration of the CRM build follows this file. A change to a table, a code list or a function shape after the merge is a PR to this file first.

## 0. Facts read on stage before writing (2026-12-01)

Read through the Modal stage runner (service-role PostgREST, GETs and selects only, host `supabase-stage.sellton.ai`) and the repo at `origin/stage` 322d513.

| Fact | Value | Where |
|---|---|---|
| `deals` columns | id, organization_id, company_id, primary_contact_id, stage_contact_id, source_campaign_id, owner_user_id, name, stage (default LEAD), amount, currency (default USD), creation_source (default automatic), nurture_enabled (default true), stage_updated_at, last_activity_at, closed_at, created_at, updated_at, snoozed_until, goal | stage OpenAPI; 349:12-50, 355, 415:18-19 |
| `deals` rows on stage | 155 | stage, count |
| `deals` checks | stage in the 8 fixed values; currency in USD, EUR, GBP; creation_source in automatic, manual; closed_at set exactly when WON or LOST | 349:31-50 |
| One open deal per company | unique index `idx_deals_one_open_per_company` (organization_id, company_id) where closed_at is null | 349:53-55 |
| `deal_activities` columns | id, deal_id, organization_id, activity_type, actor (system, user), actor_user_id, contact_id, title, metadata (object), bumps_last_activity, created_at, source_event_key | stage OpenAPI; 349:75-105 |
| `deal_activities` rows on stage | 1,131 | stage, count |
| `deal_activities.activity_type` allowed | deal_created, stage_change, amount_change, owner_change, nurture_change, snooze_change, note, email_in, email_out, linkedin_in, linkedin_out, task_created, task_completed, sequence_stopped, linkedin_connected, decision, signal, aged_close, call_connected | 452:24-41 (latest definition) |
| `contact_notes` columns | id, contact_id, organization_id, user_id, content, note_type (default general), is_pinned, created_at, updated_at | stage OpenAPI |
| `contact_notes` rows on stage | 13 (note_type: deal 9, call 3, call_connected 1) | stage |
| Deal note | `add_crm_deal_note` writes a `contact_notes` row of the main person (note_type `deal`) and a `note` activity | 367:13-80, 415:34-95 |
| Optional stage reason | `update_crm_deal(uuid, text, text, jsonb, text)` writes `metadata.reason` on the stage_change row | 367:83-142 |
| `task_type` enum on stage | review_draft, meeting, company_verification, email_generation_processing, review_reply, nurture_reminder, linkedin_connect, manual_outreach, call, add_contact, company_signal | stage OpenAPI |
| `task_status` enum on stage | pending, in_progress, completed, cancelled, scheduled, failed, in_review | stage OpenAPI |
| `tasks.deal_id` | exists | stage OpenAPI |
| Task types in use (last 2,191 tasks) | company_verification 1155, review_draft 616, nurture_reminder 214, company_signal 115, review_reply 57, manual_outreach 18, linkedin_connect 10, add_contact 3, call 3 | stage |
| The cold "decide" task | task_type `nurture_reminder`, `metadata.reason = cold_decide`, `no_draft = true` | Modal `deal_nurture_service.py:253, 446-449, 1263-1275` |
| Projection of 350 | `project_contact_to_crm_deal(uuid)`, defined only in `release_1.3.0/350` (no later redefinition in the repo); triggers on `contacts.pipeline_stage` and on `company_contacts` insert. LOST branch closes the company's open deal when no other person of the company sits in LEAD to AGREEMENT; checks neither the deal's people, its play, nor its stage | 350:71-325, :182-233 |
| Deal functions exposed on stage | add_crm_deal_note, create_crm_deal, crm_deal_stage_level, deal_hold_companies, delete_crm_deal, map_contact_stage_to_deal_stage, project_contact_to_crm_deal, reconcile_crm_deals, record_crm_deal_activity_for_contact, set_crm_deal_snooze, update_crm_deal, get_sales_pipeline_analytics, debug_pipeline_stages, and the crm_list and crm call functions | stage OpenAPI `/rpc/*` |
| CRM-like tables on stage | crm_call_scan_state, crm_column_mappings, crm_deal_projection_failures, crm_import_jobs, crm_list_delete_jobs, crm_list_members, crm_lists, crm_raw_records, deal_activities, deals (no offers, pipelines, labels, close reasons, mailbox or file tables) | stage OpenAPI |
| `companies` customer columns | none | stage OpenAPI |
| `organization_settings` time and send columns | timezone, timezone_source, send_window_start, send_window_end, send_days, default_deal_amount, default_deal_currency, crm_pipeline_enabled, crm_automation_enabled | stage OpenAPI |
| `company_signals` key | `brain_signal_id bigint` | 421:136-137 |
| Top migration | 455 in `operations/hetzner-migrations/deploy-manifest.txt` (last line) at 322d513; no branch on origin holds a file 456 or above. The ledger (`sellton_migrations.applied_migrations`) is not exposed through PostgREST (PGRST106) and SSH to the stage box was not allowed from this session, so the ledger itself was NOT read | manifest:119; stage answer |
| Runner rules | one transaction per file; `CREATE INDEX CONCURRENTLY`, `VACUUM` and transaction control are refused; an applied path whose content changed fails the plan | `operations/hetzner-migrations/README.md:47-63` |
| Security pattern | `deals`, `deal_activities`: RLS on, no policies, all rights revoked from anon and authenticated, granted to service_role | 349:497-506 |

## 1. House rules for every CRM migration

1. **Numbers.** DB owns 456 to 479. I owns 480 to 499 (I writes, DB reviews and merges). Order of the blocks in section 12. A number is taken when its PR is opened; a dropped PR leaves a gap, never a reuse.
2. **Files.** `migrations/next-release/<n>_<name>.sql`, header as 452 (Migration, Date, Purpose with the plan and decision numbers, Projects, Contract, Depends, Rollback), `SET LOCAL lock_timeout = '10s'` first. Rollback in `migrations/next-release/rollback/<n>_<name>.rollback.sql`. One manifest line appended to `operations/hetzner-migrations/deploy-manifest.txt`. A contract test in `tests/<name>-contract.sql` (psql, everything inside `BEGIN; ... ROLLBACK;`).
3. **Re-runnable.** `IF NOT EXISTS`, `CREATE OR REPLACE`, constraints added in a `DO` block or with the `_next` rename pattern of 452. A merged migration file is never edited (the ledger refuses it); a fix is a new number.
4. **Security (C70).** Every new table: `ENABLE ROW LEVEL SECURITY`, no policies, `REVOKE ALL ... FROM anon, authenticated`, `GRANT ALL ... TO service_role`. Every new function: `SECURITY DEFINER`, `SET search_path = public, pg_temp`, `REVOKE ALL ... FROM PUBLIC, anon, authenticated`, `GRANT EXECUTE ... TO service_role`.
5. **Workspace.** Every table has `organization_id text not null references public.organization(id) on delete cascade`. Every function takes `p_organization_id text` first and filters every statement on it. Each function's contract test has one case where a second workspace's id returns nothing or is refused. **One named exception:** `crm_claim_jobs(p_now, p_lock_seconds, p_limit, p_kinds)` (480) spans workspaces (the dispatcher); it serialises claims with a transaction advisory lock so two dispatchers never start two jobs of one kind in one workspace.
6. **Errors.** As the existing deal functions: `22023` bad input, `P0002` not found, `23514` refused by a rule, `23505` a unique conflict. Each refusal has a stable `MESSAGE`; the app maps codes to words.
7. **Timeline.** Every change to a deal that a person should see writes one `deal_activities` row. New activity types are added with the `_next` rename pattern and listed in section 4.
8. **Big tables.** On stage `deals` has 155 rows, so plain `CREATE INDEX` in the migration is fine. Production needs a runbook for any index on `deals`, `deal_activities`, `contacts`, `companies` or `tasks` that must not lock writes (the runner refuses `CONCURRENTLY`); DB writes it with the release plan, Zoran runs it.
9. **`deals.stage` stays filled** through the whole build and always equals the meaning of `deals.pipeline_stage_id` (or WON, LOST).
10. **No em-dashes.** Customer words are never in SQL; codes only.

## 2. Codes

### 2.1 Stage meanings (fixed; the customer names stages, the code reads meanings)
| Meaning | `deals.stage` | Level | Default probability |
|---|---|---|---|
| lead | LEAD | 1 | 10 |
| meeting_requested | MEETING_REQUESTED | 2 | 20 |
| meeting_booked | MEETING_BOOKED | 3 | 30 |
| presentation | PRESENTATION | 4 | 50 |
| negotiation | NEGOTIATION | 5 | 70 |
| agreement | AGREEMENT | 6 | 90 |
| (end) won | WON | 7 | 100 |
| (end) lost | LOST | 0 | 0 |

Won and Lost are fixed end states of every pipeline and are not `pipeline_stages` rows. Several stages of one pipeline may share a meaning (a Pipedrive pipeline of 9 stages maps by order). Levels are `crm_deal_stage_level` of 350.

### 2.2 Pipeline kinds and states
- `pipelines.kind`: `new_business`, `upsell`, `renewal`.
- `pipelines.state`: `active`, `closed_to_new`, `archived` (C36, C37). Moves: active to closed_to_new and back; closed_to_new to archived (no open deal, no play pointing to it); archived to closed_to_new (restore). The default pipeline and the last active pipeline cannot leave `active` (C40).

### 2.3 Close reason codes (C3, C4)
Seeded per workspace into `close_reasons` (editable, orderable, can be switched off, never deleted once used):
- Lost: `price`, `timing`, `no_budget`, `competitor` (asks the competitor's name), `no_decision`, `went_quiet`, `not_a_fit`, `other`.
- Won: `price`, `product_fit`, `relationship`, `timing`, `referral`, `other`.

System codes, written by automation only, never in the owner's list:
- `reply_not_interested` (Lost, a no by a deal person at Lead or Meeting requested, C1 and C2)
- `reply_unsubscribe` (Lost, the same rule when the person unsubscribed, their stage CLOSED_LOST; Borce 2026-12-01)
- `aged_out` (Lost, 365 days quiet, D6 of 11-24)
- `pipeline_archived` (Lost, C37)
- `crm_reason` (Lost or Won, pulled from a CRM; the remote text in `close_reason_text`)
- `imported` (Lost or Won, a CSV row with a reason that maps to no code; the file's text in `close_reason_text`)

A workspace may add its own codes (`custom_<8 hex>` made by the app, label typed by the admin).

### 2.4 `deals.closed_by`
`owner` (a member closed it by hand), `reply` (C1 and C2), `age` (D6), `pipeline_archive` (C37), `import`, `crm_sync`, `system` (any other automation; also the default for a close written by an older caller that sets nothing). NULL while open.

### 2.5 `deals.source_kind` (DB-4)
`play`, `signal`, `inbound`, `manual`, `import`, `crm_sync`. Backfill: `manual` when `creation_source = manual`; else `play` when `source_campaign_id` is set; else `play` for `automatic` (today an automatic deal always comes from a reply). `creation_source` stays as it is.

### 2.6 Deal people roles (DB-4)
`decision_maker`, `champion`, `user`, `influencer`, `blocker`, `other`.

### 2.7 Task types (checked on stage, section 0)
No new `task_type` enum value in this build (default, section 13 item 1). New tasks use the existing types with a `metadata.reason` code, the way the cold decide task does:

| Task | task_type | metadata.reason | Made by |
|---|---|---|---|
| "{name} said no: decide" (C2) | nurture_reminder | `reply_no_decide` (also `no_draft: true`, `reply_excerpt`, `contact_id`) | M-1 |
| Account check-in (C21) | nurture_reminder | `account_checkin` | M-12 |
| Upsell moment (C23) | company_signal | `upsell_moment` (also `offer_id`) | M-12 |
| Renewal follow-up on a renewal deal | nurture_reminder | as today's nurture | M-12 |
| Deal sync conflict to look at (I) | none: shown as a `crm_sync_issues` row, not a task | | I |

## 3. Phase 1 (DB-1 to DB-3, week 1)

### 3.1 `close_reasons` (456, DB-1)
| Column | Type | Rule |
|---|---|---|
| id | uuid pk default gen_random_uuid() | |
| organization_id | text not null fk organization cascade | |
| outcome | text not null | `won` or `lost` |
| code | text not null | `^[a-z][a-z0-9_]{1,40}$`; unique (organization_id, outcome, code) |
| label | text not null | 1 to 80 characters; the app's default words for seeded codes come from COPY.md, the stored label is what the admin typed or the seed's English |
| asks_competitor | boolean not null default false | true for `competitor` |
| is_system | boolean not null default false | true for the system codes; never offered in the close dialog |
| is_active | boolean not null default true | a switched-off reason is hidden in the dialog, kept on closed deals |
| sort_order | integer not null default 0 | |
| created_at, updated_at | timestamptz not null default now() | |

Index: unique (organization_id, outcome, code); (organization_id, outcome, is_active, sort_order).
Seed: 22 rows per workspace (8 Lost and 6 Won owner codes; the system codes `reply_not_interested`, `reply_unsubscribe`, `aged_out`, `pipeline_archived` as Lost, `crm_reason` and `imported` as both) in the migration, and again by `ensure_crm_close_reasons` for a workspace made later. Built in 456 (#116).

### 3.2 New columns on `deals` (456, DB-1)
| Column | Type | Rule |
|---|---|---|
| close_reason_code | text | set when closed; NULL while open |
| close_reason_id | uuid fk close_reasons on delete set null | the row picked (the code stays when the row changes) |
| close_reason_text | text | up to 2000 characters (owner's words, the reply excerpt of 500, or a remote reason) |
| close_competitor | text | up to 200 characters |
| close_contact_id | uuid fk contacts on delete set null | the person whose reply closed it (closed_by `reply`) |
| closed_by | text | section 2.4 |

Trigger `trg_crm_deal_close_fields` (BEFORE INSERT OR UPDATE): a deal that moves from WON or LOST back to an open stage gets all six cleared; a deal that moves to WON or LOST with `closed_by` NULL gets `owner` when `app.crm_actor = user`, else `system`.

The stage_change activity of a close carries `metadata.close_reason_code`, `close_reason_text`, `close_competitor`, `closed_by` next to `from` and `to`.

### 3.3 DB-1 functions
- `ensure_crm_close_reasons(p_organization_id text) returns integer`: inserts missing seeded rows, returns how many it added. Idempotent.
- `list_crm_close_reasons(p_organization_id text, p_outcome text default null, p_include_inactive boolean default false) returns setof close_reasons`: calls ensure first; owner codes only (`is_system = false`), ordered by outcome, sort_order, label.
- `update_crm_deal(uuid, text, text, jsonb)` and `(uuid, text, text, jsonb, text)`: same shape and grants as today. `p_changes` also accepts `close_reason_code`, `close_reason_text`, `close_competitor`. A change of `stage` to WON or LOST must carry `close_reason_code` naming an active, non-system row of that outcome in the workspace, else `23514` "A close reason is required" (C3) or `22023` "Unknown close reason". `close_reason_text` and `close_competitor` stay optional (C5: asked, free text). It sets `closed_by = owner`. A close reason given without a close is `22023`. Each of the three carries a `DETAIL` code for the app (23514 and 22023 are shared with other refusals): `close_reason_required`, `close_reason_unknown`, `close_reason_without_close`.
- Rows edited from Settings (W-5): the app writes `close_reasons` directly with the service role (create with a `custom_` code, rename, order, switch off). `code`, `outcome` and `is_system` are never changed after insert.

### 3.4 A no only closes its own deal (457, DB-2, C1, C2, C8)
`project_contact_to_crm_deal(uuid)` keeps its signature and return value; only its LOST branch changes. When a person's stage maps to LOST and the company has an open deal:

1. **Deal person** (`crm_deal_has_contact(deal, contact)`) = the deal's `primary_contact_id` or `stage_contact_id`, a person on one of our touches on the deal (`deal_activities` of type email_out, linkedin_out, note, call_connected, linkedin_connected, task_completed; the person's own inbound reply never counts), a person on one of the deal's tasks (`tasks.deal_id`), and from DB-4 on a `deal_people` row. **The deal's play** = the person has a task with `campaign_id = deal.source_campaign_id` or a `campaign_contacts` row of that play.
2. **Neither** (a no from outside the deal): the deal stays open and unchanged. One activity `reply_no`, title "{name} said no", `metadata` `{outside_deal: true, contact_id, deal_stage, contact_stage}` (`campaign_id` and `reply_excerpt` added by `crm_deal_reply_no_details`). No task.
3. **Deal person or the deal's play, deal at Meeting booked or later** (level 3 or more): the deal stays open. One activity `reply_no`, title "{name} said no: decide", `metadata` `{needs_decision: true, contact_id, deal_stage, contact_stage, deal_person}`. M-1 makes the decide task (2.7). If the person was the main person and another person of the company is active, the main person is swapped as today.
4. **Deal person or the deal's play, deal at Lead or Meeting requested**: today's rule. If another person of the company sits in LEAD to AGREEMENT, the deal stays open (main person swapped as today) and gets one `reply_no` activity `{other_person_active: true}`. Else the deal is set LOST with `closed_by = reply`, `close_reason_code = reply_unsubscribe` when the person's stage is CLOSED_LOST (an unsubscribe), else `reply_not_interested`, `close_contact_id` = the person; `close_reason_text` is filled by M-1 (below).
5. CLOSED_WON on a person still maps to nothing (C8).

Activity type `reply_no` is added to the check, with an index `idx_tasks_deal_contact (deal_id, contact_id) where deal_id is not null`. The person's own stage, Do Not Contact and every other trigger are unchanged. Built in 457 (#117).

- `crm_deal_reply_no_details(p_organization_id text, p_contact_id uuid, p_reply_text text, p_campaign_id uuid default null) returns jsonb`: called by M-1 after it set the person's stage. It finds this person's `reply_no` activity or reply close of the last 15 minutes in the workspace, writes the reply's first 500 characters into `close_reason_text` (a close) and into the activity's `metadata.reply_excerpt`, sets `metadata.campaign_id` when given, and returns `{deal_id, outcome: closed|decide|outside|kept_open|none, needs_decision}` so M-1 knows whether to make the decide task. Idempotent.

### 3.5 Company history (458, DB-3, C6, C7, C39)
- `crm_company_history(p_organization_id text, p_company_id uuid, p_exclude_deal_id uuid default null, p_limit integer default 3, p_years integer default 3) returns jsonb`: an array, newest close first, of up to `p_limit` (1 to 10) closed deals of the company closed within `p_years` (1 to 10), never `p_exclude_deal_id`. Each item:
  `{deal_id, name, offer (deal name until DB-4, then the offer names of its lines joined by ", "), outcome: "won"|"lost", closed_at, closed_month: "2026-11", close_reason_code, close_reason_label, close_reason_text (300), competitor, closed_by, stage_reason (the 367 free text on the close, 300), main_contact_id, main_contact_name, owner_user_id, notes: [{created_at, content (300), contact_id, is_pinned, user_id}]}`. Built in 458 (#118).
  Notes: the deal owner's last 3 `contact_notes` on the deal's people (section 3.4 item 1), written before the close plus one day, pinned first, then newest. With no owner, any member's.
- Readers: the deal writer, the deal and customer signal writers (M-2), the drawer's "Earlier deals" (W-2). No Strategist change (Borce 2026-12-01). Cold play writers never call it (C6, C10).

## 4. Activity types added in this build
| Type | Migration | Written by |
|---|---|---|
| reply_no | 457 | projection (3.4) |
| pipeline_move | 464 | DB-7 (a deal moved to another pipeline, C37) |
| lines_change, people_change, labels_change | 473 (459 and 460 did not add them) | DB-7b set functions |
| expected_close_change | 478 | `update_crm_deal` when `expected_close_date` changes: metadata `{from, to}` (dates, null when unset), not a touch |
| crm_email_in, crm_email_out | 484 | I-10, I-11 (CRM mailbox) |
| owner_email | 484 | I-11 (the owner's own email to a deal person, C55) |
| file_added | 486 | I-14 |
| sync_change | 480 to 483 | I-15 (a field changed by a CRM pull, old value kept, C63) |

## 5. Phase 2 tables (DB-4 to DB-8, weeks 2 and 3)

### 5.1 `offers` (459)
id uuid pk; organization_id; name text 1 to 200, unique (organization_id, lower(name)); description text up to 2000; price numeric(14,2) >= 0 null; currency text `^[A-Z]{3}$` null (required with price); billing text `one_off` or `recurring` default `one_off`; renewal_months integer 1 to 60, set only for recurring; is_active boolean default true; sort_order integer default 0; source text `sellton`, `import`, `crm_sync` default `sellton`; created_at, updated_at.
`offer_files`: offer_id fk cascade, organization_id, organization_file_id uuid fk organization_files cascade, kind text `document` or `material`, created_at; pk (offer_id, organization_file_id).

### 5.2 `pipelines` and `pipeline_stages` (459)
`pipelines`: id uuid pk; organization_id; name 1 to 80, unique (organization_id, lower(name)); kind (2.2) default `new_business`; state (2.2) default `active`; is_default boolean default false, unique (organization_id) where is_default; ai_context text up to 4000 null; ai_context_drafted_at timestamptz; followups_enabled boolean default true (a pulled pipeline starts false, D17); sort_order integer; source `sellton`, `import`, `crm_sync`; closed_to_new_at, archived_at timestamptz; created_by_user_id text fk user set null; created_at, updated_at. Index (organization_id, state, sort_order).
`pipeline_stages`: id uuid pk; organization_id; pipeline_id fk cascade; name 1 to 60; meaning (2.1, the six open meanings); position integer >= 0, unique (pipeline_id, position) deferrable initially deferred; probability integer 0 to 100 (default by meaning); created_at, updated_at. A stage that holds a deal cannot be deleted (fk from deals restrict).
`pipeline_offers`: pipeline_id, offer_id, organization_id; pk (pipeline_id, offer_id).
`pipeline_materials`: pipeline_id, organization_file_id, organization_id, position; pk (pipeline_id, organization_file_id) (C20).
`campaigns.deal_pipeline_id` uuid fk pipelines restrict null, `campaigns.deal_offer_id` uuid fk offers set null (C30; null on a play made before phase 2 = the default pipeline).

### 5.3 New columns on `deals` (460)
pipeline_id uuid fk pipelines restrict; pipeline_stage_id uuid fk pipeline_stages restrict (null when WON or LOST is allowed: the last open stage is kept for reports); expected_close_date date; source_kind (2.5) not null after backfill; source_signal_id bigint fk company_signals(brain_signal_id) set null; next_nurture_at timestamptz (C67); last_inbound_at, last_outbound_at timestamptz; people_engaged integer default 0; last_reply_sentiment text; overdue_tasks integer default 0 (health, 9.5).
Currency: `deals_currency_check` and `organization_settings_default_deal_currency_check` widen to `^[A-Z]{3}$`; `update_crm_deal` and `create_crm_deal` accept any three capitals.
Indexes (9.1): unique (organization_id, company_id, pipeline_id) where closed_at is null, made beside the old index; the old `idx_deals_one_open_per_company` is dropped in 462 after every reader is moved (DB-6); (organization_id, pipeline_id, pipeline_stage_id, stage_updated_at desc); (organization_id, owner_user_id, pipeline_id) where closed_at is null; (organization_id, pipeline_id, closed_at); (organization_id, expected_close_date) where closed_at is null; (next_nurture_at) where closed_at is null and nurture_enabled.

### 5.4 Deal lines, people, labels (459)
`deal_lines`: id uuid pk; organization_id; deal_id fk cascade; offer_id fk offers set null; name text 1 to 200 (offer name at the time); quantity numeric(14,3) > 0 default 1; unit_price numeric(14,2) >= 0; discount_percent numeric(5,2) 0 to 100 default 0; position integer; created_at, updated_at. Index (deal_id), (organization_id, offer_id). When a deal has lines, `deals.amount` = sum(quantity * unit_price * (1 - discount/100)) rounded to 2, kept by a trigger; with no line the amount stays typed by hand. Lines carry no currency: the deal's.
`deal_people`: deal_id fk cascade; organization_id; contact_id fk contacts cascade; role (2.6) default `other`; added_by `system`, `user`, `import`, `crm_sync`; created_at; pk (deal_id, contact_id). Index (organization_id, contact_id). The main person always has a row (kept by trigger on `deals.primary_contact_id`).
`deal_labels`: id uuid pk; organization_id; name 1 to 40, unique (organization_id, lower(name)); color text `^#[0-9a-f]{6}$` null; sort_order; is_active; source; created_at, updated_at.
`deal_label_links`: deal_id fk cascade, label_id fk cascade, organization_id, created_at; pk (deal_id, label_id); index (label_id, deal_id).

### 5.5 Customers (465, DB-8, C14, C15)
`companies`: is_customer boolean not null default false; customer_since date; customer_source text `won_deal`, `manual`, `crm_sync`, `import`, `onboarding`; customer_ended_at date. Index (organization_id) where is_customer.
`company_offers`: id uuid pk; organization_id; company_id fk cascade; offer_id fk restrict; deal_id fk deals set null; since date; renewal_date date (recurring offers: since + renewal_months); ended_at date; source as above; created_at. Unique (company_id, offer_id) where ended_at is null. Index (organization_id, renewal_date) where ended_at is null.

**As built in 465 (DB-8).** As above, plus: `customer_source` is checked by `companies_customer_source_check`; `company_offers` has `since` not null (default today), `source` default `manual`, `ended_at >= since`, indexes (organization_id, company_id), (offer_id), (deal_id); a trigger refuses a company, offer or deal of another workspace (`23514` DETAIL `company_other_workspace`, `offer_other_workspace`, `deal_other_workspace`). `crm_mark_customer_from_won_deal(p_deal_id)` (service role; the trigger `trg_crm_deal_won_customer` on a deal's insert or move to WON calls it, and the migration ran it once for every Won deal): the company becomes a customer since the close date with source `won_deal` (`import` or `crm_sync` for a deal of that `source_kind`), a company already a customer keeps its since and source, one that ended becomes a customer again from this win; one owned offer per offer on the deal's lines, a recurring offer's `renewal_date` = since + `renewal_months`; idempotent. A deal leaving Won keeps the customer.

- **479 (M-12 fix).** `crm_mark_customer_from_won_deal` (465) also moves an owned offer's `renewal_date` forward by its offer's `renewal_months` when the won deal is a renewal deal: its timeline has a `decision` row keyed `account_care_renewal:<company_offer id>:<renewal date>` (M-12). Only the company's own open row of the workspace, and only while its `renewal_date` equals the date in the key, so it moves once per term (a reopen and second win, or a repeat call, change nothing). company_offers has no `updated_at`; no deal row is written.

### 5.5b What DB-4 built beyond the lists above (459, 460; supabase#121)
- Helpers: `crm_stage_meaning(stage)`, `crm_meaning_stage(meaning)`, `crm_meaning_probability(meaning)`; `ensure_crm_default_pipeline(org) returns uuid` (the workspace's "Sales" with today's six stages, made once); `crm_pipeline_stage_for_meaning(pipeline, meaning) returns uuid` (that meaning's first stage, else the nearest earlier meaning, else the first stage).
- Trigger `trg_crm_deal_pipeline_sync` on `deals`: a deal without a pipeline gets the default; a stage written the old way picks the pipeline's stage for its meaning; a `pipeline_stage_id` written the new way sets `deals.stage`; a pipeline lacking the meaning holds the deal at its nearest earlier stage and `deals.stage` follows (house rule 9). Refusals: `23514` DETAIL `pipeline_other_workspace`, `stage_other_pipeline`.
- Trigger `trg_crm_deal_main_person`: the main person always has a `deal_people` row. `trg_crm_deal_lines_amount`: lines sum the amount. `trg_crm_deal_child_scope` on `deal_lines`, `deal_people`, `deal_label_links`: DETAIL `deal_other_workspace`, `offer_other_workspace`, `contact_other_workspace`, `label_other_workspace`.
- `update_crm_deal` accepts `expected_close_date`.
- No `crm_norm_domain` (9.2 item 1).

### 5.6 Backfill progress (461, DB-5)
`crm_backfill_progress`: organization_id pk-part, step text pk-part, started_at, done_at, counts jsonb. The backfill runs per workspace, in batches, can stop and resume, and a second run changes nothing. Built in 461 (supabase#122): `crm_backfill_core(org, batch)`, `crm_backfill_core_all(batch)`; the migration runs it once and then makes **`deals.pipeline_id` and `deals.source_kind` NOT NULL**. `prepare_crm_deal_update` keeps `updated_at` while `app.crm_keep_updated_at = on` (the backfill only).

### 5.7 DB-4 to DB-8 functions
- `create_crm_pipeline(p_organization_id, p_actor_user_id, p_name, p_kind, p_stages jsonb [{name, meaning, probability}], p_offer_ids uuid[], p_ai_context text) returns pipelines`.
- `update_crm_pipeline(p_organization_id, p_pipeline_id, p_actor_user_id, p_changes jsonb)`: name, kind, ai_context, offers, materials, sort_order, followups_enabled.
- `set_crm_pipeline_stages(p_organization_id, p_pipeline_id, p_actor_user_id, p_stages jsonb [{id?, name, meaning, probability}])`: order, rename, add; a removed stage that holds deals is refused `23514` with `DETAIL` `stage_has_deals` and `HINT` `{"count": n, "stage_id": "..."}`.
- `set_crm_pipeline_state(p_organization_id, p_pipeline_id, p_actor_user_id, p_state, p_move_plays_to uuid default null, p_open_deals text default null ('move' or 'close_lost'), p_move_deals_to uuid default null) returns jsonb` (C36, C37, C38, C40): refusals `23514` with the code in `DETAIL` (`default_pipeline`, `last_active_pipeline`, `plays_point_here`, `open_deals`) and the data in `HINT` as JSON (`{"play_ids": [...]}`, `{"count": n}`), so the app shows numbers from data, never by parsing text. Moves map by meaning, a missing meaning to the nearest earlier stage, with a `pipeline_move` row on each deal.
- **Rule for every CRM refusal from here on:** `DETAIL` = a stable code, `HINT` = JSON with the numbers and ids the screen needs.
- The pipeline context draft (W-4, C18, C61) is written by LANE M in Modal, `crm_core.draft_pipeline_context(organization_id, pipeline_id)`, called through an app route LANE W owns; it writes `pipelines.ai_context` and `pipelines.ai_context_drafted_at` with the service role. No SQL function beyond the two columns.
- `set_crm_default_pipeline(p_organization_id, p_pipeline_id, p_actor_user_id)`.
- **As built in 464 (DB-7).** `create_crm_pipeline` and `update_crm_pipeline` and `set_crm_default_pipeline` return the `pipelines` row; `set_crm_pipeline_stages` returns the stages in order (`[{id, name, meaning, position, probability}]`); `set_crm_pipeline_state` returns `{pipeline_id, state, previous_state, plays_moved, deals_moved, deals_closed}`. Codes beyond the four above, all with the same DETAIL and HINT rule: `stage_has_deals` counts every deal in the stage, open or closed; `state_move_not_allowed` `{from, to}` (active to archived and archived to active); `move_target_not_active` `{pipeline_id}` (the plays' or deals' target is missing, not active, or the pipeline itself); `move_conflicts` `{deal_ids, count}` (a company already has an open deal in the target, 460's index); `pipeline_archived` (an archived pipeline is read only); `pipeline_not_active` `{pipeline_id, state}` (a default, a new deal, a moved deal or a play pointed at a pipeline that is not active). Bad input is `22023` with `stages_invalid` `{index, field}`, `kind_invalid`, `changes_unsupported` `{fields}` and the like; not found is `P0002` `pipeline_not_found`. A duplicate name is 459's unique index (`23505`, the app reads its own words). Live plays are `draft`, `active`, `paused`, `discovery_completed` (as 400); finished plays keep pointing at a closed or archived pipeline. Triggers: `trg_crm_deal_pipeline_open` (no open deal inserted into or moved into a pipeline that is not active, except `source_kind` import or crm_sync) and `trg_crm_campaign_deal_pipeline` (a play points only at an active pipeline of its own workspace).
- `crm_open_deals_for_contact(p_organization_id, p_contact_id) returns table (deal_id, pipeline_id, stage, owner_user_id, via text)`: through `deal_people`, then the person's companies (reply routing, plan 4.3; under 50 ms at 100,000 deals).
- `crm_route_deal(p_organization_id, p_contact_id, p_campaign_id uuid default null) returns uuid`: plan 4.3 order: the deal whose people include the person; else the deal of the play's pipeline; else the latest activity.
- `deal_hold_companies` (452) gains `p_pipeline_id uuid default null` (C12, C38): held from the same pipeline as today; from another pipeline only for open deals at negotiation or agreement, the people of open deals, and a Lost deal within 90 days. With `p_pipeline_id` null it answers exactly as today.
- `set_crm_deal_lines`, `set_crm_deal_people`, `set_crm_deal_labels(p_organization_id, p_deal_id, p_actor_user_id, p_rows jsonb)`: replace the set, write one activity each.
- **As built in 473 (DB-7b).** `update_crm_deal` (both signatures) takes `pipeline_stage_id`: any stage of the deal's own pipeline; refusals `23514` `stage_other_pipeline` HINT `{pipeline_id, stage_id}` (another pipeline, another workspace, unknown), `22023` `stage_and_pipeline_stage` (both keys), `22023` `pipeline_stage_invalid` (not a uuid string). deals.stage follows the stage's meaning; a closed deal moved to a stage reopens there. The move's `stage_change` row carries `from_stage_id`, `to_stage_id`; a move between two stages of one meaning writes no row and stamps `stage_updated_at`. The five-argument reason may come with `pipeline_stage_id` (stored when deals.stage changes, as before). `crm_board_columns(p_organization_id, p_pipeline_id, p_owner_user_id default null, p_campaign_id default null, p_search default null, p_status default 'all') returns table (column_key text, deal_count integer, currency text, amount_sum numeric)`: `column_key` = `pipeline_stage_id` of an open deal, `WON` or `LOST`; a column with no deal has no row; status `all`, `open`, `closed` (by closed_at), else `22023` `status_invalid`; search on deals.name, case-insensitive, `%` and `_` literal; `P0002` `pipeline_not_found`. The set functions return JSON: lines `{deal_id, changed, amount, currency, lines: [{id, offer_id, name, quantity, unit_price, discount_percent, position}]}` (up to 100; an offer gives its name, and its price in the deal's currency; `id` and `position` read back are ignored; one `amount_change` row per set); people `{deal_id, changed, people: [{contact_id, role, added_by, is_main}]}` (up to 50; the main person always stays); labels `{deal_id, changed, labels: [{label_id, name, color, is_active}]}` (up to 20; a switched-off label stays but is not added: `23514` `label_inactive`). Shared refusals: `22023` `<lines|people|labels>_invalid` HINT `{index, field}` or `{field: rows|count}`, `23514` `offer_other_workspace`, `contact_other_workspace`, `label_other_workspace` HINT `{index}`, `actor_other_workspace`, `P0002` `deal_not_found`. An unchanged set writes nothing (`changed` false).
- `set_crm_company_customer(p_organization_id, p_company_id, p_actor_user_id, p_is_customer boolean, p_source text)`; a Won deal sets it by trigger (C14) and adds `company_offers` rows for the deal's lines.
- `crm_scope_excludes_customers(p_organization_id, p_campaign_id, p_company_ids uuid[]) returns uuid[]`: customers out of a play whose pipeline kind is `new_business` (C15).
- **As built in 465 (DB-8).** `set_crm_company_customer(..., p_source text default 'manual') returns jsonb` `{company_id, is_customer, customer_since, customer_source, customer_ended_at, changed}`; sources by hand or connector: `manual`, `onboarding`, `crm_sync`, `import` (`won_deal` only by the trigger); on: since today; off: `customer_ended_at` today, owned offers kept; the same value again changes nothing. Refusals: `22023` `input_missing`, `source_invalid`; `23514` `actor_other_workspace`; `P0002` `company_not_found`. `crm_scope_excludes_customers(p_organization_id, p_campaign_id, p_company_ids uuid[] default null)`: the customers among the ids (all customers when null) when the play's pipeline (`deal_pipeline_id`, else the default) is `new_business`, else an empty array; `P0002` `campaign_not_found`.
- **As built in 462 and 463 (DB-6).** The old index `idx_deals_one_open_per_company` is dropped in 462; `idx_deals_one_open_per_company_pipeline` (460) is the rule.
  - `crm_contact_play(p_organization_id, p_contact_id, p_campaign_id uuid default null) returns table (campaign_id, pipeline_id)`: the given play; else the play of the person's newest task; else the one play of the person's journeys (`campaign_contacts`); else 350's rule (the company's one play). `pipeline_id` = `campaigns.deal_pipeline_id`, or the default pipeline for a play made before phase 2. No row when nothing is known, or when the person's plays send to several pipelines and no task says which is newest.
  - `crm_open_deals_for_contact` takes `p_campaign_id uuid default null` too and returns `(deal_id, pipeline_id, stage, owner_user_id, via, company_id, last_activity_at)`, `via` = `person` (`crm_deal_has_contact`) or `company`, in routing order: deal person first, then the play's pipeline, then the latest activity. `crm_route_deal` is its first row.
  - Readers moved in 462 (same signatures unless named): `project_contact_to_crm_deal` (the company's open deal is routed; a positive stage of a person in a play uses or opens the deal of the play's pipeline unless the person is already a person of an open deal; a play pipeline that is not active gives the default pipeline; with two open deals only a person of the deal keeps it open on a no at Lead or Meeting requested); `record_crm_deal_activity_for_contact` (routed; `p_metadata.campaign_id` steers); `crm_deal_reconciliation_readiness` (duplicates per company and pipeline; stage and main person against the company's best open deal); `create_crm_deal` gains a last argument `p_pipeline_id uuid default null` (the ten-argument form is dropped; a second open deal in the pipeline is `23505` DETAIL `open_deal_in_pipeline` HINT `{deal_id, pipeline_id}`; another workspace's pipeline is `P0002` `pipeline_not_found`).
  - `deal_hold_companies(p_organization_id, p_company_ids, p_now, p_pipeline_id uuid default null)` (463; the three-argument form is dropped) adds the columns `pipeline_id`, `company_held boolean`, `hold_reason`, `held_contact_ids uuid[]`. `hold_reason`: `open_deal` and `closed_deal` (365 days) from the same pipeline, `late_stage` (open at Negotiation or Agreement, any pipeline), `lost_recently` (Lost within 90 days, any pipeline), `deal_people` (an open deal of another pipeline at an earlier stage: `company_held` false, only `held_contact_ids` are held: deal people, main and stage person). Without a pipeline every pipeline counts as the same, as today. A deal closed by age frees at once; a closed deal of an archived pipeline holds only as `lost_recently` (C38). Another workspace's pipeline is `P0002` `pipeline_not_found`.
  - `crm_company_open_deal_owners(p_organization_id, p_company_ids uuid[]) returns table (company_id, owner_user_id, deal_id, deal_ids uuid[])`: one row per company and owner of its open deals (a signal reaches each owner once, plan 4.3); `deal_id` = that owner's deal with the latest activity.
  - The signals scope (`signal_scope_companies`, 441) needs no change: it reads "the company has a deal" as a UNION of company ids.

## 6. Phase 3 tables (DB-9 to DB-12, weeks 3 to 6)

### 6.1 `pipeline_nurture_prefs` (471, DB-12, section 6 of the A to Z plan, C57 to C61)
One row per pipeline, made with the pipeline; a missing row reads as the defaults.
| Column | Type and default |
|---|---|
| pipeline_id | uuid pk fk pipelines cascade |
| organization_id | text |
| early_days | integer 1 to 365, default 14 |
| slow_from_cycle | integer 1 to 50, default 4 |
| later_days | integer 1 to 365, default 28 |
| max_touches | integer null (no cap, C57) |
| cold_days | integer 7 to 1095, default 180 |
| close_days | integer 30 to 1825, default 365, > cold_days |
| send_days | smallint[] ISO weekdays, default {1,2,3,4,5} |
| send_start, send_end | time, default 09:00 and 17:00, start < end |
| timezone_mode | text `owner` or `workspace`, default `owner` (C58) |
| email_enabled, linkedin_enabled, calls_enabled | boolean, default true, true, false (C59) |
| channel_order | text `alternate`, `email_first`, `linkedin_first`, default `alternate` |
| sender_mode | text `deal_owner` or `named_user`, default `deal_owner`; sender_user_id text fk user, required with named_user |
| tone | text `brand`, `direct`, `warm`, `consultative`, default `brand`; tone_words text up to 300 |
| formality | text `auto`, `formal`, `informal`, default `auto` |
| language_mode | text `play` or `fixed`, default `play`; language text (ISO 639-1) required with fixed |
| never_words | text[] up to 30 items, each 1 to 60 characters (C60) |
| never_topics | text[] up to 10 items, each 1 to 200 characters |
| updated_by_user_id, created_at, updated_at | |

`pipeline_quiet_periods`: id, organization_id, pipeline_id fk cascade, starts_on date, ends_on date >= starts_on, label text up to 80. Index (pipeline_id, ends_on).
`pipeline_account_care` (C21 to C23): pipeline_id pk, organization_id, checkin_days integer default 90, renewal_lead_days integer default 60, upsell_rule_enabled boolean default true, updated_at.
`organization_settings.crm_hide_*`: none; hidden lesson lines live on their row (6.4).

### 6.2 `next_nurture_at` and its claim (466, DB-9)
- `deals.next_nurture_at` is set by Modal at every touch from the pipeline's prefs (M-7); NULL = not due by time (cold, snoozed, closed, follow-ups off).
- `crm_due_nurture_workspaces(p_now timestamptz, p_limit integer) returns table (organization_id, due_count)`: through the partial index; the dispatcher queues one `followup_pass` job per workspace.
- `claim_crm_due_deals(p_organization_id, p_now, p_limit) returns setof uuid`: `FOR UPDATE SKIP LOCKED`, pushes each claimed deal's `next_nurture_at` 15 minutes on so a crash retries.
- **As built in 466 (DB-9).** Due = open, `nurture_enabled`, `next_nurture_at <= p_now`, not snoozed at `p_now` (`snoozed_until` null or passed), and the pipeline's `followups_enabled`. `crm_due_nurture_workspaces(p_now default now(), p_limit default 500)` returns `(organization_id, due_count, oldest_due_at)`, oldest due first, limit 1 to 5000; it spans workspaces (a second named exception to house rule 5, next to `crm_claim_jobs`: the dispatcher only). `claim_crm_due_deals(p_organization_id, p_now default now(), p_limit default 50)`, limit 1 to 500, oldest due first; the claim keeps `updated_at` (it sets 461's `app.crm_keep_updated_at` for its own update and puts it back). Bad input is `22023` `input_invalid`. The plan goes through `idx_deals_next_nurture_due` (460); no new index.

- **The writes (475, for M-7).** Modal never writes `next_nurture_at` through PostgREST (that moves `updated_at`, which I-12's undo reads as "touched"). `set_crm_deal_next_nurture(p_organization_id, p_items jsonb) returns integer`: items `[{deal_id, next_nurture_at (ISO time or null)}]`, 1 to 500, each deal once, the key `next_nurture_at` always present (null clears); only open deals of the workspace are written (another workspace's id, a closed or unknown deal: nothing), the same value again is not counted; returns the rows written. `seed_crm_next_nurture(p_organization_id, p_now, p_limit default 500) returns integer`: open, `nurture_enabled`, `next_nurture_at` null deals get `p_now`, oldest first, `FOR UPDATE SKIP LOCKED`; call until 0. Both keep `updated_at` (461's switch, the caller's value put back), write no timeline row, service role only. Refusals: `22023` `items_invalid` HINT `{index, field}` (`deal_id`, `next_nurture_at`, `item`) or `{field: items | organization_id}`; `22023` `input_invalid` for the seed (workspace, `p_now`, limit 1 to 500).

### 6.3 Deal records and health (467, 468, DB-10, C31, C32)
`deal_records`: deal_id pk fk deals cascade; organization_id; pipeline_id; company_id; outcome `won` or `lost`; closed_at; closed_by; close_reason_code; close_reason_text; competitor; amount; currency; lines jsonb [{offer_id, name, quantity, unit_price, discount_percent}]; cycle_days integer; stage_path jsonb [{meaning, stage_id, entered_at, days}]; people jsonb [{contact_id, name, role}]; source_kind; source_campaign_id; last_replies jsonb [{class, sentiment, at}] up to 3; owner_user_id; notes jsonb (as 3.5); files jsonb [{name, kind, sent_on}]; summary text up to 1200; summary_model text; summary_at timestamptz; created_at. Index (organization_id, pipeline_id, closed_at desc). Written once at close by `write_crm_deal_record(p_organization_id, p_deal_id)` (facts in SQL); the summary is filled later by the `deal_record_summary` job (M). A reopened and closed again deal overwrites its record.
`pipeline_stage_stats`: pipeline_stage_id pk; organization_id; pipeline_id; median_days numeric(8,1); sample_size integer; refreshed_at.
- `crm_deal_health(p_organization_id, p_deal_ids uuid[]) returns table (deal_id, state text 'on_track'|'slowing'|'at_risk', facts jsonb)`: arithmetic on the deal row and `pipeline_stage_stats` only (C32); the thresholds are in section 13 item 6.
- **As built in 467 (DB-10).** `deal_records` as above (`company_id` without a foreign key, `pipeline_id` ON DELETE SET NULL). Two triggers on `deals` write it: after insert of a closed deal, and after an update that closes, reopens, or changes a close fact of a closed deal (stage, reason code and text, competitor, amount, currency, owner, pipeline). A reopen deletes the record (reports never count an open deal as closed); every write overwrites and clears the summary. A write of a deal whose `source_kind` is not `import` or `crm_sync` queues one `deal_record_summary` job (`crm_enqueue_job`, payload `{deal_id}`, dedupe key `deal_record_summary:<deal_id>`). The migration writes the record of every closed deal that exists (no job). Facts: `lines` from `deal_lines` by position; `cycle_days` = whole days from `created_at` to `closed_at`; `stage_path` = `crm_deal_stage_path(deal_id)`: the `deal_created` stage, then each `stage_change` `to`, in time order, Won and Lost left out, `days` to the next change (1 decimal), `stage_id` the deal's pipeline's stage of that meaning; `people` from `deal_people` (main person first; the main person is added with role `main` only if `deal_people` lacks them); `last_replies` the last 3 of `email_in`, `linkedin_in`, `crm_email_in`, `reply_no` up to a day after the close, `class` = `metadata.sub_intent`, else `metadata.classification`; `notes` as 458 (the owner's last 3 on the deal's people, plus `deal_people`); `files` from `deal_files`. Functions: `write_crm_deal_record(p_organization_id, p_deal_id)` (`P0002` `deal_not_found`, `23514` `deal_open`), `set_crm_deal_record_summary(p_organization_id, p_deal_id, p_summary, p_model)` for M-10 (`22023` `summary_invalid` 1 to 1200, `P0002` `record_not_found`).
- **As built in 468 (DB-10).** `pipeline_stage_stats` as above. `refresh_crm_stage_stats(p_organization_id, p_pipeline_id, p_now default now(), p_days default 365) returns integer`: one row per stage of the pipeline, median of the stage path visits of records closed in the last `p_days` (`22023` `input_invalid`, `P0002` `pipeline_not_found`). `crm_deal_health(p_organization_id, p_deal_ids uuid[], p_now default now())`: up to 500 ids, one row per open deal of the workspace; a median counts only with a sample of 5 or more. `facts`: `days_in_stage` (from `stage_updated_at`), `stage_median_days`, `stage_sample_size`, `days_since_two_way`, `two_way_from` (`reply` from `last_inbound_at`, else `created` from the deal's `created_at`), `days_since_outbound`, `last_reply_sentiment` (lower case), `overdue_tasks`, `people_engaged`, `reasons` (codes `stage_over_2x_median`, `no_two_way_30_days`, `last_reply_negative`, `stage_over_median`, `no_two_way_14_days`, `overdue_tasks`; at-risk codes first). Since 476 SQL writes `last_inbound_at`, `last_outbound_at`, `people_engaged` and `last_reply_sentiment` (below); Modal writes `overdue_tasks` (M-7 cron).
- **As built in 476 (health writes, for M-10).** 349's AFTER INSERT trigger function on `deal_activities`, `bump_crm_deal_last_activity`, writes the health columns in its one UPDATE of the deal (one deal write per activity). Inbound = `email_in`, `linkedin_in`, `crm_email_in`: `last_inbound_at` moves forward to the activity's `created_at`; `last_reply_sentiment` = lower-case trimmed `metadata.sentiment` of the newest inbound activity (NULL when it carries none; an older reply arriving late changes nothing); `people_engaged` = distinct `contact_id` of the deal's inbound activities. Outbound = `email_out`, `linkedin_out`, `crm_email_out`, `owner_email`: `last_outbound_at` moves forward. `reply_no` is not inbound (it is the projection's note beside the reply's own row). The key `metadata.sentiment` is what Modal's reply handlers write (webhook_router.py email_in; reply_handler_service.py `_record_inbound_deal_touch`); on stage 2026-12-02 every email_in (29) and linkedin_in (60) row carries it, values POSITIVE, VERY_POSITIVE, NEUTRAL, NEGATIVE. A bumping activity moves `updated_at` as 349 always did (a touch, also for I-12's undo); a non-bumping inbound or outbound row keeps it with 461's `app.crm_keep_updated_at`, set for the one UPDATE and put back to its earlier value. A failed health write is a WARNING and never blocks the insert; 349's own `last_activity_at` write then runs as before. The migration backfills every deal with such activities with the switch on (`updated_at` kept). M-10 reads the columns; it does not write them.

### 6.4 Reports, rollups, lessons (469, 470, DB-11, C35, C69)
`pipeline_daily_stats`: organization_id, pipeline_id, day date, stage_key text (a stage id, or `won`, `lost`, `total`), currency text; open_count, open_value, entered, left, won_count, won_value, lost_count, lost_value; pk (pipeline_id, day, stage_key, currency).
`pipeline_lessons`: id uuid pk; organization_id; pipeline_id uuid null (null = the workspace summary); built_at; closed_deals integer; organization_file_id uuid null (the knowledge base document, own category); last_closed_at timestamptz (skip when nothing closed since). Unique (organization_id, pipeline_id) nulls not distinct.
`pipeline_lesson_lines`: id uuid pk; organization_id; lesson_id fk cascade; position; line text; deal_count integer >= 3; deal_ids uuid[]; hidden boolean default false; hidden_by_user_id; hidden_at (C34: a hidden line is read by no writer).
Functions (each `(p_organization_id, p_pipeline_id, p_from date, p_to date, ...) returns jsonb`): `crm_deal_report(p_organization_id, p_deal_id)`, `crm_pipeline_report(...)` (open value by stage live, history from the rollup and `deal_records`, by owner, source and offer, stuck deals, owner activity), `crm_workspace_cards(p_organization_id)`, `refresh_crm_pipeline_stats(p_organization_id, p_pipeline_id, p_day)`.
- **As built in 469 (DB-11).** Tables as above (`pipeline_daily_stats` column `left` is quoted in SQL; `pipeline_lesson_lines` adds `created_at`; line text 1 to 500; `deal_count = cardinality(deal_ids) >= 3`; unique (lesson_id, position)). `refresh_crm_pipeline_stats(p_organization_id, p_pipeline_id, p_day default yesterday UTC) returns integer`: deletes and rewrites one UTC day of one pipeline. Stage rows: open count and value (the open deals at the refresh, by `pipeline_stage_id`), entered (`deal_created` at that stage, `stage_change` to it, `pipeline_move` into it), left (`stage_change` from it, `pipeline_move` out). `won` and `lost` rows from `deal_records` closed that day. `total` rows: the open numbers, entered = deals created in or moved into the pipeline, left = moved out, won and lost. A deal with no amount counts with value 0; a record with no currency counts as USD. Lessons: `save_crm_pipeline_lessons(p_organization_id, p_pipeline_id or NULL for the workspace summary, p_closed_deals, p_last_closed_at, p_organization_file_id, p_lines [{line, deal_ids}])` replaces the lines (at most 30), each with 3 or more closed deals of the pipeline (or workspace) that have a record; a line whose trimmed text, any case, was hidden stays hidden (who and when kept). Refusals `22023` `lines_invalid`, `line_too_few_deals`, `deal_not_in_scope` (HINT `index`); `P0002` `workspace_not_found`, `pipeline_not_found`, `file_not_found`. `set_crm_lesson_line_hidden(p_organization_id, p_line_id, p_actor_user_id, p_hidden)` (`P0002` `line_not_found`). `crm_pipeline_lessons(p_organization_id, p_pipeline_ids uuid[], p_include_summary default true, p_include_hidden default false) returns jsonb`: writers use the defaults and never see a hidden line (C34); the Knowledge Brain passes `p_include_hidden` true. `crm_lessons_due(p_organization_id, p_now)`: pipelines not archived whose weekday (`crm_pipeline_lessons_isodow(id)`, from the md5 of the id, 1 Monday to 7 Sunday) is today's UTC weekday, with 10 or more records and a close after the last build's `last_closed_at` (C33, C69).
- **As built in 470 (DB-11).** `crm_deal_report(p_organization_id, p_deal_id)`: stage path with each stage's median (sample 5 or more), touches (emails out = `email_out`, `crm_email_out`, `owner_email`; calls = `call_connected`; meetings = tasks of type `meeting` not cancelled; emails in, LinkedIn in and out), replies by sentiment (lower case), people engaged and total, tasks done, open, overdue and cancelled, signals (count and the last 10), the last 20 value and expected close changes, health (open) or the record (closed); `P0002` `deal_not_found`. `crm_pipeline_report(p_organization_id, p_pipeline_id, p_from, p_to)` (UTC days, both included, up to 3 years; `22023` `input_invalid`, `P0002` `pipeline_not_found`): `open` live (by stage with weighted value by the stage's probability, forecast by expected close month, stuck deals over the median, up to 50 listed); `history` from `deal_records` closed in the period (won, lost, win rate, average won cycle, won value per currency, loss and win reasons with labels, competitors case-insensitive, by owner, source and offer, stage conversion from the stage paths); `trend` the rollup's `total` rows; `owners` (open deals, tasks done in the period by `completed_at`, else `updated_at`, tasks overdue now); `untouched` (up to 50 open deals by `last_activity_at`). `crm_workspace_cards(p_organization_id)`: one card per active pipeline; open numbers from the latest rollup day (`open_as_of`), live while a pipeline has no rollup yet; win rate this quarter from `deal_records`; stuck and overdue tasks live.

- **500 (DB-13).** `crm_pipeline_report` runs with `jit = off` (a function setting): at 100,000 deals its estimates passed the JIT thresholds and compilation took 2.2 s of a 2.25 s report. Its stuck-deals join also matches `pipeline_stage_stats.pipeline_id`, so the stats are read by index, not scanned. Same answer. The report of the 20,000-deal workspace then runs in about 0.1 s.
- **478 (W-9 fix).** `crm_deal_report.expected_close_changes` now has rows: `update_crm_deal` writes one `expected_close_change` per change of `expected_close_date` (section 4). `value_changes` needed no change: it reads `amount_change` rows, which 349's audit writes with `from_currency` and `to_currency`, also for a line sum (the `currency` key at 473's `lines_change` row is on a row the report does not read).

### 6.5 Limits per workspace (C68)
Shape agreed by the main session 2026-12-02 (lane M builds against it); replaces the earlier one-table-per-day text, which did not fit three of the five kinds.
- **As built in 477.** `crm_usage_counters`: organization_id (fk organization, cascade), kind text (`followup_draft`, `record_summary`, `export_hour`), window_start timestamptz, count integer >= 0, updated_at; pk (organization_id, kind, window_start); index (window_start). `window_start` = the UTC day's 00:00 for `followup_draft` and `record_summary`, the UTC hour's start for `export_hour` (`crm_usage_window(p_kind, p_at)`, whatever the session time zone). Service role only: RLS on, no policy, no grant to anon or authenticated (table and functions).
- `bump_crm_usage(p_organization_id, p_kind, p_limit, p_at default now()) returns boolean`: one `INSERT ... ON CONFLICT DO UPDATE SET count = count + 1 WHERE count < p_limit`; true = counted (go on), false = the limit is reached and nothing was counted (stop the job with a visible line, plan 9.4). Concurrent callers never pass the limit (the conflict update takes the row lock). `p_limit` 0 or less is always false and writes no row; a higher limit lets the same window go on. Call it once per model call, before the call; nothing is given back if the call then fails.
- `crm_usage_counts(p_organization_id, p_at default now()) returns jsonb` `{followup_draft, record_summary, export_hour}`: the counts of the windows `p_at` falls in, 0 when there is no row (for the visible line).
- `purge_crm_usage_counters(p_now default now(), p_days default 30) returns integer`: deletes windows that started more than `p_days` before `p_now`; M calls it in its nightly job.
- Bad input: `22023` DETAIL `input_invalid`, HINT `{"field": ...}` (an unknown kind, also `lessons_build` and `import_running`, is `p_kind`); an unknown workspace is `23503`.
- **Not counters** (they read their own tables): lessons, 1 per pipeline per week = 469's `crm_lessons_due` (each pipeline has one weekday, and it is skipped when nothing closed since the last build); running imports, 3 = `crm_imports` rows of the workspace with status `waiting` or `running` (483, index `idx_crm_imports_org_running`), read before a new import starts.
- Limits are code constants in Modal: 200 follow-up drafts a day, 500 record summaries a day, 5 exports an hour, 3 running imports, 1 lessons build per pipeline per week.

### 6.6 Pipeline modes and the needs-attention list (513, lane C, F2 and F3 of the fold-in plan)
- **`pipelines.mode`**: `monitor` (health and reports), `suggest` (plus the list below), `engage` (plus a draft when a person asks), `nurture` (plus scheduled follow-ups and signal drafts). `followups_enabled` is exactly `mode = 'nurture'`, kept by `trg_crm_pipeline_mode` and a check: a reader of `followups_enabled` needs no change; the old switch still works (on = `nurture`; off = `engage`, for `source` `import` or `crm_sync` back to `monitor`). `followups_enabled` has no default any more: a new row that says nothing is `nurture`, imported `monitor`; one that says it is stored as told (off and imported = `monitor`, off = `engage`, on = `nurture`). A mode and a switch that contradict each other in one write are refused: `23514` `mode_followups_conflict` `{mode, followups_enabled}`. The backfill changed no `followups_enabled`. `mode_set_at`, `mode_set_by_user_id`: NULL until a person chose.
- **The deal's own switch** (`nurture_enabled`) is never written by a mode: a reader asks for both. Off stays off.
- **`set_crm_pipeline_mode(p_organization_id, p_pipeline_id, p_actor_user_id, p_mode) returns pipelines`**: `22023` `mode_invalid`; `23514` `person_required`, `pipeline_archived`; `P0002` `pipeline_not_found`. Touches no deal.
- **The first days after follow-ups go on** (whichever way): `crm_followup_starts` gets one unfinished row for the pipeline, and while it is unfinished 466's two functions answer nothing for that pipeline. `crm_run_followup_starts(p_limit default 1000, p_now default now()) returns jsonb {pipeline_id, looked_at, written, skipped_locked, finished, waiting}` does one batch of the oldest start: every open deal with its own switch on gets `next_nurture_at` no earlier than `early_days` after the start, the quietest first, 20 a day (more only when that would take over 60 days); a later time stays; `updated_at` stays. It locks its deals by id and never waits for one: a batch that met a locked deal is done again. Modal's dispatcher calls it every two minutes. Follow-ups off again removes the row. Nothing runs it: the pipeline drafts nothing.
- **The list** (view `crm_attention_deals`, service role only): reasons in this order `health_at_risk` (468's rules), `close_date_passed`, `no_reply` (we wrote, nobody answered for `early_days`), `no_activity` (`later_days`), `no_main_person`, `goal_empty` (no goal and no play; only `engage` and `nurture`). Not: `monitor`, archived, snoozed, set aside.
  - `crm_pipeline_attention(p_organization_id, p_pipeline_id, p_user_id, p_owner_user_id default null, p_reason default null, p_after_activity default null, p_after_id default null, p_limit default 25) returns table (deal_id, name, company_id, company_name, owner_user_id, stage, pipeline_stage_id, amount, currency, last_activity_at, reasons, facts)`: quietest first, keyset on (`last_activity_at`, `deal_id`) through `idx_deals_open_quiet`; `p_owner_user_id` = only that owner's deals. 100,000 open deals: 55 ms a page when 1 in 1,000 is listed.
  - `crm_attention_counts(p_organization_id, p_user_id, p_owner_user_id default null, p_pipeline_id default null) returns table (pipeline_id, mode, deal_count, more)`: counted to 1,000, `more` = there are more; no row on `monitor`. 195 ms at 100,000 open deals.
  - `dismiss_crm_attention(p_organization_id, p_deal_id, p_user_id, p_only_own default true, p_undo default false) returns timestamptz`: one person, seven days (`crm_attention_dismissals`); only an explicit `false` (an admin) reaches another owner's deal.

### 5.9 Move one deal to another pipeline (512, lane C, F4 of the fold-in plan)
- `move_crm_deal_to_pipeline(p_organization_id, p_deal_id, p_actor_user_id, p_from_pipeline_id, p_to_pipeline_id, p_to_stage_id default null, p_only_own default true, p_now default now()) returns jsonb` `{deal_id, from_pipeline_id, to_pipeline_id, from_stage_id, to_stage_id, from_stage, to_stage, next_nurture_at, drafts_marked, drafts_to_rewrite, pushes_queued}`. A person only: `p_actor_user_id` is a member, or `23514` `person_required`; `p_only_own` (a member who sees only their deals) hides another owner's deal as `P0002` `deal_not_found`.
- Stage: the chosen one, else 459's stage for the deal's meaning. Everything else of the deal stays. One `pipeline_move` row (`reason` `moved_by_hand`, `from_stage`, `to_stage` besides 464's four keys), actor `user`, not a touch; a change of meaning also writes 349's `stage_change` row, as a board move does.
- `next_nurture_at` = last activity + the target's `early_days`, at least a day ahead; NULL when the target's follow-ups or the deal's own switch are off. Health is read, never stored: it counts from the new stage time and the target's statistics.
- Drafts waiting on the deal (`nurture_reminder`, `manual_outreach`, `linkedin_connect`, `review_reply` with `source` `deal_nurture`) get `metadata.stale_reason` `pipeline_moved`, `stale_at`, `stale_rewrite` (boolean), `moved_draft_text`, `moved_from_pipeline_id`. The app refuses to send `moved_draft_text`; Modal rewrites the rows with `stale_rewrite` true.
- Refusals: `22023` `input_missing`; `P0002` `pipeline_not_found`, `deal_not_found`; `23514` `person_required`, `deal_closed`, `deal_moved_already` `{pipeline_id}`, `same_pipeline`, `pipeline_not_active` `{pipeline_id, state}`, `stage_other_pipeline`, `open_deal_in_pipeline` `{deal_id, pipeline_id}`, `target_not_linked` and `stage_not_linked` `{provider, display_name, ...}` (a linked deal moves only inside its connection), `create_on_its_way` `{display_name}`.
- A linked deal gets one `crm_outbox_add` row (fields `pipeline_id`, `pipeline_stage_id`) in the same transaction, so the app adds none. Locks: target pipeline `FOR SHARE`, then the deal `FOR UPDATE`.

### 5.8 Quiet company link (472, supabase#120)
`sync_crm_deal_from_company_contact` (350's trigger on `company_contacts`) returns without projecting while the transaction set `app.crm_link_quiet = on`. `crm_link_company_contacts` (482) sets it: an import link never opens a deal (C44).

## 7. Files, mailbox and import tables (I lane SQL, 484 to 486; contract here)

### 7.1 Deal files (486, I-14, C47 to C49)
`deal_files` (486, supabase PR for I-14): id uuid pk; organization_id; deal_id fk cascade; file_name (255); mime_type; size_bytes (1 to 20,971,520); storage_path unique, always `deal-files/<organization_id>/<deal_id>/...` in the bucket `organization-files`; kind `proposal`, `contract`, `notes`, `other`; sent_on date; added_by_user_id; text_status `waiting`, `read`, `failed`; text_error (code, 300); pages_count; chunks_count; read_at; created_at; updated_at. At most 20 per deal (trigger `trg_crm_deal_file_limit`, the deal row locked, 23514 DETAIL `deal_files_limit` HINT {limit, count}). **Changed from the first text of this section:** there is no `organization_file_id` and no `organization_files` row, because 24 Modal files and 20 app files read `organization_files` (the knowledge base list, the Strategist's document reads in `gtm_strategy.py` and `gtm_strategy_run.py`, sharing, analysis to the vector service); a proposal there would reach them. The file never enters `organization_files`, `campaign_files` or the vector service.
`deal_file_chunks`: id bigint identity pk; organization_id; deal_id; deal_file_id fk cascade; position integer, unique per file; content text up to 4000 (Modal cuts about 700); search tsvector generated from content ('simple' config). Index (deal_id), gin (search).
- `crm_add_deal_file(p_organization_id, p_deal_id, p_file_name, p_mime_type, p_size_bytes, p_storage_path, p_kind default 'other', p_sent_on default null, p_added_by_user_id default null) returns setof deal_files`: one `file_added` timeline row and the `deal_file_read` job (dedupe `deal_file_read:<file_id>`), one transaction. Refusals: P0002 deal not found (or another workspace's), 22023 `bad_kind`, 23514 `file_too_large`, `deal_closed`, `deal_files_limit`, a storage path outside the deal's folder (check violation).
- `crm_update_deal_file(p_organization_id, p_deal_id, p_file_id, p_kind, p_sent_on, p_clear_sent_on default false)` and `crm_remove_deal_file(p_organization_id, p_deal_id, p_file_id) returns text` (the storage path, for the app to delete): an open deal only (23514 `deal_closed`); a closed deal's files stay, read only.
- `crm_finish_deal_file_read(p_organization_id, p_file_id, p_chunks text[], p_pages_count default null, p_error default null)`: Modal replaces the file's chunks and sets `read`; an error code, or no text (`no_text`), sets `failed`.
- `crm_deal_file_excerpts(p_organization_id, p_deal_id, p_query text default null, p_limit integer default 3) returns table (deal_file_id, file_name, kind, sent_on, chunk_position, excerpt, matched)`: excerpts of 700 characters, this deal only, files with text `read`; any word of 3 or more letters in the query counts; matches first by rank, else the newest file (sent on, then added) from its first chunk; limit 1 to 10.

### 7.2 CRM mailbox (484, I-10, I-11, C50 to C56, C75 to C81)
Built by lane I (supabase PR for I-10). Tables (RLS on, service_role only):
`crm_mailboxes`: id uuid pk; organization_id; user_id text fk user cascade; provider `GOOGLE`, `OUTLOOK`, `MAIL`; unipile_account_id text unique; address; status `active`, `needs_reconnect`, `disconnected` (disconnected_at set exactly when disconnected); connected_at; status_reason; last_error; created_at, updated_at. Unique (organization_id, user_id) where status <> 'disconnected'.
`crm_mailbox_messages`: id uuid pk; organization_id; mailbox_id fk cascade; deal_id, contact_id, task_id fk set null; direction `out` or `in`; kind `deal_email` (sent by Sellton), `own_email` (the owner's own, C55), `reply` (in); send_status `sending`, `sent`, `failed` (deal_email only); unipile_email_id; provider_id; tracking_id; internet_message_id; in_reply_to_message_id; reply_to_unipile_email_id; to_address; from_address; subject; occurred_at; last_error; created_at, updated_at. Unique task_id for deal_email (one send per task); unique (mailbox_id, tracking_id); unique (mailbox_id, unipile_email_id); index (organization_id, internet_message_id), (mailbox_id, provider_id), (deal_id, created_at desc). No thread id column (C75).
`crm_mailbox_outbox`: id uuid pk; organization_id; mailbox_id; task_id fk cascade; deal_id; status `waiting`, `sending`, `sent`, `cancelled`, `failed`; wait_reason `outside_hours`, `daily_cap`, `rate_limited`; send_after; attempts; locked_until; last_error; queued_by_user_id; sent_at; created_at, updated_at. One open (waiting or sending) row per task. The email text stays on its task.
`crm_mailbox_events`: id bigint identity; organization_id and mailbox_id (not null: stored only for a known mailbox); email_id; event `mail_received` or `mail_sent`; payload jsonb (required while waiting or running, cleared once handled); status `waiting`, `running`, `done`, `failed`; result; attempts; locked_until; received_at; processed_at. Unique (email_id, event) (C77). An email that matches no deal is deleted (C54).
`crm_mailbox_owner_notices` (organization_id, user_id) pk, notified_at: the one bell and email of C53. `crm_mailbox_release`: one row, released_at = the first run of 484.
Activity types `crm_email_out`, `crm_email_in`, `owner_email` (section 4).
Functions (service_role):
- `crm_mailbox_reserve_send(org, mailbox, task, deal, contact, to, subject, since, cap default 50) returns (outcome, message_id, sent_today)`: outcome `reserved`, `already_sent`, `cap_reached`, `mailbox_not_active`. Reserves the send BEFORE the Unipile call; sent and in-flight emails since `since` count in the cap (C56, C81); a retry keeps the same row (Idempotency-Key = task id).
- `crm_mailbox_record_sent(org, message, tracking_id, provider_id, reply_to_email_id, sent_at) returns boolean`; `crm_mailbox_release_send(org, message, error) returns boolean` (a failed send stops counting).
- `crm_mailbox_queue(org, mailbox, task, deal, wait_reason, send_after, user) returns uuid`; `crm_mailbox_claim_outbox(limit, lock_seconds) returns setof crm_mailbox_outbox` (due rows, SKIP LOCKED, a stale `sending` row taken back, each claim an attempt); `crm_mailbox_finish_outbox(id, locked_until, outcome sent|wait|cancelled|failed, send_after, wait_reason, error) returns boolean` (holder only).
- `crm_mailbox_store_event(account_id, email_id, event, payload) returns text`: `stored`, `duplicate`, `unknown_mailbox` (nothing stored), `ignored_event`.
- `crm_mailbox_grace_until(org) returns timestamptz`: released_at + 30 days for a workspace created before the release, else NULL (C53).

Differences from the text DB wrote here before the build: grace is per workspace from `crm_mailbox_release` (no `grace_until` column on the mailbox); `owner_out` is direction `out` with kind `own_email`; no `excerpt` column (the subject and first 500 characters go on the deal activity row); internet_message_id is indexed, not unique (one Message-ID can reach two owners' mailboxes in one workspace); tracking_id is unique per mailbox; the outbox allows a new row for a task once the old one ended; events keep no unknown mailbox and no 14-day purge (the payload is cleared when handled, an unmatched email deleted, the handled row stays as the dedupe key); `crm_mailbox_daily_count` is `crm_mailbox_reserve_send` (count and reserve in one locked step).

**487 (I-11, inbound; C54, C55, C76, C77):** `crm_mailbox_events.not_before` (a retry waits until then). Functions (service role only):
- `crm_mailbox_claim_events(mailbox, limit default 20, lock_seconds default 300) returns setof crm_mailbox_events`: one mailbox's due events (waiting past not_before, or an expired lock), SKIP LOCKED, each claim an attempt; an expired event at 5 attempts is ended failed instead. `crm_mailbox_finish_event(id, locked_until, outcome done|dropped|retry|failed, result, retry_after) returns boolean`: holder only; done and failed clear the payload; dropped deletes the row (C54); a retry at 5 attempts is failed.
- `crm_mailbox_fill_sent(mailbox, tracking_id, provider_id, unipile_email_id, internet_message_id) returns uuid`: the mail_sent of a Sellton send fills its deal_email row (tracking id, else provider id; a set value kept); NULL when none.
- `crm_mailbox_find_deal_person(mailbox, address) returns (deal_id, contact_id, via)`: at most one row; the workspace's people with the address (as given or lower case), routed by 462's `crm_open_deals_for_contact`, only open deals the mailbox's user owns, a person match before a company match; never the mailbox's own address.
- `crm_mailbox_log_own_email(mailbox, deal, contact, unipile_email_id, provider_id, internet_message_id, in_reply_to, to, subject, preview, occurred_at) returns uuid`: one `own_email` row and one `owner_email` activity (actor user = the mailbox's user, title the subject, metadata subject and preview of 500 characters, bumps last_activity_at, key `crm_mailbox:own:<row>`); NULL and nothing written unless the deal is open, owned by the mailbox's user, and in its workspace; a repeat returns the first row.
- `crm_mailbox_record_reply(mailbox, deal, contact, unipile_email_id, provider_id, internet_message_id, in_reply_to, from, subject, occurred_at) returns uuid`: one `reply` row; no activity (the reply path writes `email_in` as for a play reply).
- `crm_mailbox_queue_event_jobs() returns integer`: one `webhook_process` job per mailbox with due events, payload `{source: crm_mailbox, workspace_id, mailbox_id}`, dedupe `webhook_process:mailbox:<mailbox_id>`.
- pg_cron: `sellton-crm-mailbox-events` every minute (the sweep) and `sellton-crm-mailbox-outbox` every 5 minutes (POST `/api/crm-mailbox/outbox/run`, key from `sellton_internal.cron_config`).

### 7.3 Import and export (483, I-12, I-13, C42 to C46)
`crm_imports` (483, supabase#119): `id`, `organization_id`, `kind` (`import`, `export`), `object` (`company`, `person`, `deal`), `status` (`waiting`, `running`, `done`, `failed`, `undone`), `file_path`, `file_name`, `mapping` jsonb (CSV column to Sellton field), `value_map` jsonb (C43), `options` jsonb (C44: `start_follow_ups`, `signals`; an export's filters), `counts` jsonb, `run_id` (the `crm_sync_runs` row the undo reads), `job_id` (the `crm_jobs` row), `result_path` (the skipped-rows file or the export file), `error_code`, `undo_until`, `undone_at`, `created_by`, `created_at`, `updated_at`, `finished_at`. Check: only an import has an undo window. Indexes (organization_id, created_at desc) and (organization_id) where waiting or running (C45: 3 running imports). Not `crm_import_jobs`: that table needs a list, and the list import stays as it is (C42).
- A CSV import runs through a `csv` row of `crm_connections` (one per workspace, made on the first import by `crm_ensure_csv_connection`, decision 1) and the staging and links of section 9.
- **Undo** (decision 2): `crm_external_ids.created_run_id` of the import's run marks what the import created. There is **no** import column on `companies`, `contacts` or `deals`.
- **485 (I-12)** adds two functions, service role only:
  - `crm_import_deals(p_organization_id, p_import_id, p_rows)` -> one row per input `(key, deal_id, created, skip_reason, existing_deal_id)`; at most 1000 rows; the import must be the workspace's, `object` `deal` and `running` (else P0002 `import_not_found`, 22023 `import_not_running`). Each row in its own subtransaction. Deals are quiet (C44): `source_kind` `import`, `creation_source` `manual`, `nurture_enabled` = `options.start_follow_ups` (default false), no deal-created bell (`app.crm_suppress_notifications`), `closed_by` `import`. One open deal per company per pipeline: a second is skipped `open_deal_in_pipeline` with `existing_deal_id`. Owner: a member, else the importing user when a member, else none. Main person: the first of the row's people linked to the company. Skip reasons: `company_not_found`, `pipeline_not_found`, `stage_not_in_pipeline`, `open_deal_in_pipeline`, `bad_status`, `bad_currency`, `bad_amount`, `refused:<sqlstate>:<detail>`.
  - `crm_undo_import(p_organization_id, p_import_id, p_limit default 2000)` -> `{deals, contacts, companies, kept, done}`. Only an import with `status` `done`, `finished_at` set and `now() <= undo_until` (22023 `not_an_import`, `import_not_done`, `undo_window_closed`). Deletes what `created_run_id` marks and nothing touched since `finished_at`: a deal, contact or company whose `updated_at` is later is kept, so are a contact in a play or on a deal, and a company that still has a deal, a contact or a play; a row a foreign key holds is kept. A deleted record's link goes; a kept one loses its mark. The import ends `undone` with `counts.undo` on the call that finds nothing left.

## 8. The job queue (480, I-4, C67)
`crm_jobs` (480, supabase#119): `id`, `organization_id`, `kind`, `payload` jsonb, `status` (`waiting`, `running`, `done`, `failed`), `run_after`, `attempts` (failures and lock take-backs), `max_attempts` (default 3), `locked_until`, `dedupe_key` (1 to 300 characters), `error_code`, `error_text` (300), `result` jsonb (a chained job's progress between calls), `created_at`, `updated_at`, `started_at`, `finished_at`. Kind check: the 8 I kinds of 9.K-I.5 (`sync_run`, `sync_push`, `webhook_process`, `csv_import`, `csv_export`, `deal_file_read`, `mailbox_send`, `purge`) and the 4 M kinds (`followup_pass`, `deal_record_summary`, `lessons`, `account_care`): one queue (decision 6). Indexes: (run_after) where waiting; (locked_until) where running; unique (dedupe_key) where waiting or running; (organization_id, kind, status).
- `crm_enqueue_job(p_organization_id, p_kind, p_payload, p_dedupe_key, p_run_after default null) returns setof crm_jobs`: one waiting or running job per dedupe key; a second enqueue returns the first; a key held by another workspace is `23505`.
- `crm_claim_jobs(p_now, p_lock_seconds, p_limit, p_kinds default null) returns setof crm_jobs`: due waiting jobs and running jobs past their lock, `FOR UPDATE SKIP LOCKED`, never two running jobs of one kind in one workspace; spans workspaces (the named exception to house rule 5) under a transaction advisory lock. A take-back counts one attempt (error_code `lock_expired`) and comes before a waiting job of the same workspace and kind; a running job past its lock whose take-back would reach `max_attempts` is set `failed` with `lock_expired` instead (supabase#119 after the DB review). **507:** a fifth argument `p_max_per_org` (null = 2; no default, so the two forms never clash): a workspace has at most that many jobs running at once, whatever their kinds; the call without it is limited to 2. Within a workspace the oldest come first. The oldest due job of every workspace and kind is looked at, so old jobs of one kind hide nobody's.
- `crm_finish_job(p_organization_id, p_job_id, p_status, p_locked_until, p_result, p_error_code, p_error_text, p_run_after, p_count_attempt) returns setof crm_jobs`: only a `running` job whose `locked_until` equals the claim's (the lock token), else `P0002`, so a late worker changes nothing; `waiting` again (with `p_run_after`), `done` or `failed`; `p_count_attempt` is false for budget and burst waits, so they are not attempts.
- **Time per worker call: 240 s, then requeue** (decision 5); the claim lock is 600 s.
- The M kinds and their payloads (for lane M): `followup_pass` `{workspace_id, due_before}` dedupe `followup_pass:<workspace_id>`; `deal_record_summary` `{workspace_id, deal_id}` dedupe `deal_record_summary:<deal_id>`; `lessons` `{workspace_id, pipeline_id}` dedupe `lessons:<pipeline_id>`; `account_care` `{workspace_id, pipeline_id}` dedupe `account_care:<pipeline_id>`.
- Not a job: the nightly refresh of `pipeline_daily_stats` and `pipeline_stage_stats` (DB-11) is a direct call of `refresh_crm_pipeline_stats` from M's cron.
- The I kinds and payloads are those of 9.K-I.5.

## 9. Connector layer (LANE I's part, confirmed by Borce 2026-12-01)

### 9.0 Which tables and functions now (480 to 483, supabase#119)
Files 480 to 483 hold only the queue, staging and the CSV import for now (Pipedrive waits). They depend only on what stage has (`organization`, 273's `contacts.linkedin_url_canonical`, its unique indexes and `sellton.normalize_linkedin_url`, 421's `companies.domain`), not on 456 to 471.

| File | Tables | Functions |
|---|---|---|
| 480 | `crm_jobs` (section 8) | `crm_enqueue_job`, `crm_claim_jobs`, `crm_finish_job` |
| 481 | `crm_connections` (`provider` `csv`, `pipedrive`, `hubspot`; `status` `active`, `needs_reconnect`, `disconnected`; `paused`; `auth_type` `none`, `api_token`, `oauth`; `secret_ciphertext` and `refresh_token_ciphertext` (`v1:` AES-256-GCM, key `CRM_CREDENTIALS_KEY`, the 404 pattern, empty until Pipedrive, decision 3, never on a `csv` row); `secret_expires_at`, `remote_account_id`, `settings`, `created_by`, `last_error`, `disconnected_at`; unique (organization_id, provider) while not disconnected), `crm_sync_runs` (`mode` `first_import`, `poll`, `reconcile`; `objects` text array of 9.K-I.2 keys; `status` `running`, `done`, `failed`; `counts`), `crm_sync_cursors` (pk (connection_id, object); `cursor`, `since_watermark`, `object_done`, `run_id`) | `crm_ensure_csv_connection(p_organization_id) returns setof crm_connections` |
| 482 | `crm_sync_records`, `crm_external_ids`, `crm_sync_issues` (columns in 9.K-I.6; `object` a check of the 12 keys on all three) | `crm_stage_page(p_organization_id, p_connection_id, p_run_id, p_object, p_rows, p_cursor, p_since_watermark, p_object_done) returns jsonb {staged}` (a page of at most 1000 rows and its cursor in one transaction; a run of another workspace is `P0002`); `crm_match_companies(p_organization_id, p_domains, p_linkedin, p_names)` (domain through 421's `companies.domain` and its index; LinkedIn and normalised name); `crm_match_contacts(p_organization_id, p_emails, p_linkedin, p_names_at_companies jsonb [{name_norm, company_id}])`; the resolver's writes, one call per page, core tables written only through them: `crm_insert_companies(p_organization_id, p_rows)` and `crm_insert_contacts(p_organization_id, p_rows)` returning `(key, id, created)` (a unique hit returns the existing row with created false), `crm_update_companies` and `crm_update_contacts` (`{updated}`; never a rename: a contact's `name` is never written, its `firstname` and `lastname` only fill an empty field; `do_not_contact` only ever set), `crm_link_company_contacts(p_organization_id, p_pairs)` (`{linked}`; sets `app.crm_link_quiet` to `on` for its own insert and puts it back, so with DB's 472 an import link opens no deal). Outputs of the match functions as in `store.py`'s docstring (Modal #694). |
| 483 | `crm_imports` (7.3) | none |

Pipedrive: `crm_user_pairs`, `crm_field_maps`, `crm_api_budget` in 501 (section 9.4); `crm_sync_outbox`, `crm_webhook_events`, `crm_sync_audit` in 502 (section 9.5).

Sections 9.K-I.1 to 9.K-I.7 below are LANE I's text from `NOTES_LANE_I_CRM.md`, unchanged.

### 9.K-I.1 Principles

1. The engine knows no vendor. An adapter knows no Sellton table. They meet only in the canonical records below.
2. Every canonical record carries `remote_id` (string, as the remote gives it) and `remote_updated_at` (UTC, ISO 8601). Sellton ids never travel into an adapter; the engine maps through `crm_external_ids`.
3. Every field that holds a reference to another object holds the other object's `remote_id`, never a Sellton id (`company_remote_id`, `owner_remote_id`, ...).
4. Emails are stored lower case and stripped; domains with no scheme, no `www.`, no path (the house `normalize_domain` of `brain_signals_client.py:41`); LinkedIn URLs lower case with no query and no trailing slash. The adapter normalises; the engine trusts it and hashes.
5. A field the remote does not have is `None`, never a guess. A remote field with no canonical place goes in `extra` (dict of remote key to value), which the field map may map later (C43: unknown values are mapped, never created silently).
6. `raw_hash`: sha256 of the canonical record's mapped fields in a fixed key order, without `remote_updated_at`, `extra` and `raw_hash` itself. The echo guard and "a second run changes nothing" compare it.
7. Money is `amount` as a decimal string plus `currency` (ISO 4217, three letters, any code, DB-4). Never a float.
8. Times are UTC ISO 8601 strings; a date without a time is `YYYY-MM-DD`.

### 9.K-I.2 Canonical objects

All are dataclasses in `crm_connect/canonical.py` with `remote_id`, `remote_updated_at`, `extra: dict`, `raw_hash`, `deleted: bool` (the remote says deleted or merged away) and `merged_into_remote_id: str | None`, plus:

| Object (`object` key) | Fields |
|---|---|
| `user` | `email`, `name`, `active` (bool), `is_admin` (bool or None) |
| `company` | `name`, `domain` (or None: half the sandbox has none), `website`, `linkedin_url`, `phone`, `address` (one line), `country`, `owner_remote_id`, `label_remote_ids` (list), `private` (bool: visible to the owner only) |
| `person` | `first_name`, `last_name`, `name`, `emails` (list of `{value, primary}`), `phones` (list of `{value, primary}`), `job_title`, `linkedin_url`, `company_remote_id`, `owner_remote_id`, `label_remote_ids`, `do_not_contact` (bool or None: the remote's own flag, adapter-defined field, D34), `private` |
| `pipeline` | `name`, `order` (int), `active` (bool) |
| `stage` | `pipeline_remote_id`, `name`, `order` (int), `probability` (int or None) |
| `offer` (a Pipedrive product) | `name`, `code`, `prices` (list of `{amount, currency}`), `active` |
| `deal` | `title`, `status` (`open`, `won`, `lost`), `pipeline_remote_id`, `stage_remote_id`, `amount`, `currency`, `probability`, `expected_close_date`, `won_at`, `lost_at`, `close_reason_text` (the remote's free text, mapped to a close reason code by the field map), `company_remote_id` (or None, D14), `person_remote_ids` (main first), `owner_remote_id`, `label_remote_ids`, `archived` (bool), `private`, `created_at` |
| `deal_line` | `deal_remote_id`, `offer_remote_id`, `name`, `quantity` (decimal string), `unit_amount`, `currency`, `discount` (decimal string or None) |
| `note` | `body_html`, `body_text` (the adapter strips the HTML), `deal_remote_id`, `company_remote_id`, `person_remote_id`, `author_remote_id`, `created_at`, `pinned` (bool) |
| `activity` | `kind` (the remote type key; the field map turns it into a Sellton task type), `subject`, `body_text`, `due_date`, `due_time`, `duration_minutes`, `done` (bool), `done_at`, `deal_remote_id`, `company_remote_id`, `person_remote_ids`, `owner_remote_id` |
| `label` | `name`, `color`, `applies_to` (`deal`, `company`, `person`) |
| `close_reason` | `text`, `applies_to` (`lost` or `won`) |

`deal_line`, `label` and `close_reason` may have no remote id of their own (Pipedrive lost reasons are free text unless the company switched the list on): then the adapter builds `remote_id` as `"<kind>:" + sha1(text)[:16]`, stable across runs.

### 9.K-I.3 Pages, cursors, metadata

```python
@dataclass
class Page:
    object: str                       # a key of K-I.2
    records: list                     # canonical records
    next_cursor: str | None           # opaque to the engine; None at the end
    since_watermark: str | None       # the highest remote_updated_at seen, for the next changed-since pull
    units_spent: int                  # the adapter's own count from its cost table
    rate: "RateState"

@dataclass
class RateState:
    day_budget: int | None            # units per day, when the remote says or the connection settings know
    day_remaining: int | None         # when the remote says
    burst_remaining: int | None
    burst_reset_seconds: float | None
    headers_seen: dict                # header name to value, rate headers only, for the facts and crm_api_budget

@dataclass
class Metadata:
    pipelines: list; stages: list; labels: list; close_reasons: list; offers: list
    fields: dict                      # object -> list of {remote_key, name, type, options: [{id, label}]}
    activity_kinds: list              # [{key, name, active}]
```

The engine stores `next_cursor` and `since_watermark` in `crm_sync_cursors` after the page's rows are written to `crm_sync_records`, in one transaction, so a forced stop resumes on the next page (I-5 done-when).

### 9.K-I.4 The adapter interface

One folder per CRM under `crm_connect/adapters/<provider>/`, one class registered under its provider key (`pipedrive`, `hubspot`, `csv`):

```python
class Adapter(Protocol):
    provider: str
    def capabilities(self) -> Capabilities: ...
    def check_auth(self) -> AuthCheck: ...                  # remote account id, the token's user, is_admin, api_domain
    def list_users(self) -> list[User]: ...
    def read_metadata(self) -> Metadata: ...
    def pull_page(self, object: str, cursor: str | None, since: str | None) -> Page: ...
    def get(self, object: str, remote_ids: list[str]) -> list: ...          # at most capabilities.max_get_ids
    def push(self, object: str, operation: str, record, remote_id: str | None) -> PushResult: ...
    def register_webhooks(self, url: str, basic_user: str, basic_password: str) -> list[str]: ...
    def delete_webhooks(self, webhook_ids: list[str]) -> None: ...
    def parse_webhook(self, headers: dict, body: bytes) -> list[WebhookEvent]: ...   # no call to the remote; anything it cannot read raises (9.8)
    def deal_lines(self, deal_remote_ids: list[str]) -> list: ...           # with webhooks and deal_line pulled
    def list_ids(self, object: str, cursor: str | None) -> IdPage: ...      # reconciliation (D24)
    def cost(self, method: str, path: str) -> int: ...
    def read_rate_headers(self, headers: dict) -> RateState: ...
```

```python
@dataclass
class Capabilities:
    objects_pull: set[str]; objects_push: set[str]
    webhooks: bool; deleted_list: set[str]          # objects whose deletions can be listed (Pipedrive: deal only)
    bulk_push: bool; max_page: int; max_get_ids: int
    auth_types: set[str]                            # "api_token", "oauth"

@dataclass
class AuthCheck:
    ok: bool; remote_account_id: str | None; user_remote_id: str | None
    is_admin: bool | None; api_domain: str | None; reason: str | None   # reason codes: invalid_token, not_admin, forbidden, unreachable

@dataclass
class PushResult:
    remote_id: str; remote_updated_at: str | None; raw_hash: str; units_spent: int

@dataclass
class WebhookEvent:
    event_id: str                    # dedupe key in crm_webhook_events
    object: str; action: str         # "create", "change", "delete"
    remote_id: str; record: object | None
    merged_into_remote_id: str | None; merged_from_remote_id: str | None
    change_source: str | None        # "api" from our own push: a hint only
    occurred_at: str | None          # 9.8: without it the engine reads the record
    remote_account_id: str | None    # an event of another account is dropped
    lines_changed: bool              # on a deal: its lines changed
```

`operation` in `push` is `create`, `update`, `delete_mark` (Sellton never deletes across the line, D23; an adapter may answer `NotSupported`). Errors the engine knows: `AuthFailed`, `BudgetExhausted(resume_at)`, `RateLimited(retry_after)`, `RemoteRejected(status, reason)`, `NotSupported`, `TransportFailed`. The adapter retries only burst 429s and transport faults inside one call (at most 3); everything else goes back to the engine, which owns the job retry (outbox: 3 times with back-off, then an issue).

The CSV adapter (`provider = "csv"`): `pull_page` over an uploaded file's rows (cursor = row offset), `capabilities().objects_push` empty, `cost` 0, `read_rate_headers` returns an empty `RateState`, the webhook methods raise `NotSupported`.

### 9.K-I.5 Connector job kinds (in `crm_jobs`, section 9.3)

Every payload carries `workspace_id`; `dedupe_key` is unique among waiting and running jobs. One workspace never runs two jobs of the same kind at once.

| Kind | Payload | Dedupe key | Who queues it |
|---|---|---|---|
| `sync_run` | `connection_id`, `mode` (`first_import`, `poll`, `reconcile`), `objects` (list, in order), `run_id` (a `crm_sync_runs` row) | `sync_run:<connection_id>` | the connect screen (first import), the hourly poll, the weekly reconcile, a resume after `BudgetExhausted` with `run_after = resume_at` |
| `sync_push` | `connection_id`, `outbox_ids` (at most 100) | `sync_push:<connection_id>` | the outbox writer when a waiting row exists and no push job waits |
| `webhook_process` | `source` (`crm_connect` or `crm_mailbox`), `connection_id` (9.8) | `webhook_process:<connection_id>` | the store function after a delivery, and the minute sweep (506) |
| `csv_import` | `import_id`, `file_id`, `object` (`company`, `person`, `deal`), `mapping_id`, `dry_run` (bool) | `csv_import:<import_id>` | the import screen |
| `csv_export` | `export_id`, `object`, `filters` (dict), `requested_by` (user id) | `csv_export:<export_id>` | the export button |
| `deal_file_read` | `deal_id`, `file_id` | `deal_file_read:<file_id>` | the upload route |
| `mailbox_send` | `task_id`, `mailbox_id` | `mailbox_send:<task_id>` | the send branch out of hours (C76) |
| `purge` | `older_than` per table (section 9.8) | `purge:<workspace_id>` | the nightly dispatcher |

A job ends `done`, `failed` (with `error_code` and `error_text`, 300 characters), or `waiting` again with a later `run_after` (budget, burst). `attempts` counts only real failures, not budget waits.

### 9.K-I.6 What the engine writes per object (the DB lane's column list should hold these)

- `crm_external_ids`: `organization_id`, `connection_id`, `object` (K-I.2 key), `sellton_id`, `remote_id`, `field_hash` (= `raw_hash`), `last_pulled_at`, `last_pushed_at`, `remote_deleted_at`, `merged_into_remote_id`, `tombstoned_at` (D23: never recreated), `created_run_id` (decision 2: the run that created the Sellton record; undo reads it). Unique (connection, object, remote id); index (workspace, object, sellton id) (plan 9.1).
- `crm_sync_records`: `id` (bigint identity, the resolve order), `organization_id`, `connection_id`, `run_id`, `object`, `remote_id`, `email_norm`, `domain_norm`, `linkedin_norm`, `raw_hash`, `payload` (jsonb, the canonical record; cut to keys and hash once resolved, 9.8), `resolved_at`, `outcome` (`created`, `matched`, `updated`, `unchanged`, `skipped`), `skip_reason`. Index (run_id, object, id) where `resolved_at IS NULL`.
- `crm_sync_cursors`: `connection_id`, `object`, `cursor` (null once the object is pulled to its end), `since_watermark`, `object_done`, `run_id` (the run that pulled it to its end: a call that ran out of time right after the last page does not start the object again). Unique (connection_id, object).
- `crm_sync_runs`: `id`, `organization_id`, `connection_id`, `mode`, `objects` (text array), `status` (`running`, `done`, `failed`), `counts` (jsonb: object to {read, created, matched, updated, unchanged, skipped, issues}), `started_at`, `finished_at`.
- `crm_sync_issues`: `organization_id`, `connection_id`, `run_id`, `object`, `remote_id`, `kind` (`skipped`, `duplicate_in_source`, `name_collision`, `rename_not_applied`, `email_change_not_applied`, `company_not_found`), `reason` (300 characters), `sellton_id`, `created_at`.
- `crm_jobs.result` (jsonb) carries a chained job's progress between calls (the sync run's `run_id`, `done_objects`, `counts`).
- The SQL functions and their exact inputs and outputs are in `sellton_api/services/crm_connect/store.py`'s docstring (branch `feat/crm-i-engine-resolver`): `crm_enqueue_job`, `crm_claim_jobs`, `crm_finish_job`, `crm_stage_page`, `crm_match_companies`, `crm_match_contacts`, `crm_insert_companies`, `crm_insert_contacts`, `crm_update_companies`, `crm_update_contacts`, `crm_link_company_contacts`.
- `crm_api_budget`: `connection_id`, `day` (the remote's day), `units_spent`, `remote_day_budget`, `remote_day_remaining`, `headers_seen` (jsonb), `stopped_at`. Stop rule D25: stop at half the day's budget spent by Sellton or at 25% remaining, whichever first. (The seed script of section 8 stops at 80%: it is a test tool on a sandbox, not a customer's account.)
- `crm_connections.settings` (jsonb) holds `day_budget_override` (int or null) for a remote that sends no budget header, and the adapter's own keys (Pipedrive: `api_domain`, `marker_field_keys`).

Note (DB): `tombstoned_at` above is not in 482 (9.2 item 2: it comes with the push); the engine reads it only if present.

### 9.K-I.7 Open between DB and I

1. Whether `deal_line`, `label` and `close_reason` get rows in `crm_external_ids` (my default: yes, with the synthetic ids of K-I.2).
2. Whether `crm_sync_records.payload` is cut at resolve time or by the purge job (my default: by the purge job, so an issue can still show the record for 14 days).
3. The `object` key list is a check constraint or free text (my default: a check constraint with the 12 keys).

---

### 9.1 DB's answers to 9.K-I.7
1. `deal_line`, `label` and `close_reason` get rows in `crm_external_ids` with the synthetic ids of 9.K-I.2: agreed.
2. `crm_sync_records.payload` is cut by the purge job (14 days), not at resolve: agreed.
3. `object` is a check constraint with the 12 keys of 9.K-I.2, on `crm_external_ids`, `crm_sync_records`, `crm_sync_cursors` and `crm_sync_runs`: agreed.

### 9.2 Differences between this contract and LANE I's text, named
1. **The company domain** (decision 4). `companies.domain` already exists: a STORED generated column from `website` (host, no scheme, no `www.`, lower case, trailing dot cut, NULL when the host has no dot) with the index `idx_companies_domain_organization (domain, organization_id) WHERE domain IS NOT NULL` (`next-release/421_brain-signals-tables.sql:36-58`; on stage, read 2026-12-01). The resolver matches on it; **no new index on `companies`** and nothing needs CONCURRENTLY. LANE I made Python's `normalize_domain` the exact twin of 421's expression, so 482 compares `companies.domain` with domains Python already normalised and **`crm_norm_domain` is not built** (dropped from 459). LinkedIn uses `sellton.normalize_linkedin_url` (273). If the main session still wants an expression index on `companies`, it is a runbook outside the migration runner (the runner refuses CONCURRENTLY, `operations/hetzner-migrations/README.md:47-50`), run by Zoran on stage and production.
2. `crm_external_ids` has no `sellton_deleted_at` (the tombstone of D23) in LANE I's list; it comes with the push (Pipedrive), not now.
3. The job function names and signatures are LANE I's (section 8); the DB draft's `enqueue_crm_job`, `claim_crm_jobs`, `finish_crm_job` and the status `cancelled` are dropped.
4. `crm_exports` and `crm_import_created` of the DB draft are dropped for `crm_imports` (483) and the undo through `crm_external_ids`.

### 9.3 The D33 guard in SQL (474)
Sellton's automation never changes the stage, the owner or the main person of a deal linked to Pipedrive or HubSpot, and a reply never closes it (Pipedrive plan D33, kept by the A to Z plan 7.4; Modal's half is `crm_core/sync_guard.py`, selltonai-modal #706).
- `crm_deal_is_synced(p_organization_id, p_deal_id) returns boolean`: a `crm_external_ids` row with `object = 'deal'`, `sellton_id` = the deal, `remote_deleted_at` null, on a `crm_connections` row of provider `pipedrive` or `hubspot` whose status is not `disconnected`. CSV imports are never linked.
- `crm_sync_guard_record(deal, change, contact_id, title) returns boolean`: one `deal_activities` row, type `decision`, metadata `{reason: crm_sync_guard, change}`, `source_event_key` `crm_sync_guard:<change>:<deal id>` (Modal's key, so a change is recorded once whichever side meets it first); on its first write one task for the deal owner (`nurture_reminder`, pending, title "Check in your CRM: <deal>", metadata `{source, reason, change, no_draft: true, deal_id}`). Changes: Modal `aged_close`, `main_contact`, `owner`; SQL `reply_close`, `stage`, `main_contact`, `owner`. Words proposed (COPY.md through lane W): `crm_sync_guard_title(change, name)`.
- `project_contact_to_crm_deal` (474 on 462's body): on a linked deal a no does not replace the main person and does not close the deal (a `reply_no` row with `crm_synced: true` stays, so 457's details answer `kept_open`); a positive contact stage does not move the stage and does not fill an empty owner. A company with no open deal still gets a new one.
- **504 (2026-12-02):** the owner's name in the projection is `public."user".email`, else "someone" (474 read `first_name` and `last_name`, which stage does not have, so the projection failed for a linked deal with no owner). `crm_aged_open_deals(p_organization_ids text[], p_cutoff, p_limit 200 (at most 1000), p_pipeline_id, p_linked)` is the nightly close's list: `p_linked` false, the deals not linked, so linked deals never take its limit; true, the linked ones without the `aged_close` row yet (they get the row and no task, never the close). Spans workspaces like the Modal read it replaces (service role only). Modal asks `crm_external_ids` again per deal and treats a failed read as "cannot tell": nothing is changed and nothing recorded.

### 9.4 Pipedrive: users, owners, maps, connection, issues, budget (501, lane P2, PR A)
Lane P2's G1 to G9 and G20 and lane P1's S1 to S6, accepted by the main session 2026-12-02. Service role only, RLS on, no policies; every function takes the workspace and refuses another workspace's connection with `P0002` (DETAIL `connection_not_found`). Refusals carry the code in DETAIL.

- **`crm_user_pairs`** (S1): `id`, `organization_id`, `connection_id`, `remote_user_id`, `name`, `email`, `remote_active`, `remote_is_admin`, `sellton_user_id` (fk "user", set null), `proposed_by` (`email`, `hand`), `confirmed_by`, `confirmed_at`, `use_for_push`, `last_seen_at`, `created_at`, `updated_at`. Unique (connection_id, remote_user_id); unique (connection_id, sellton_user_id) where `use_for_push` (D30); check `use_for_push` only with a member and `confirmed_at`. States: neither = not decided; member without `confirmed_at` = proposed; both = paired; `confirmed_at` without member = "no Sellton member" (U1). Modal (P1) writes the remote facts and the email proposals with a table upsert on (connection_id, remote_user_id) and never overwrites `sellton_user_id`, `confirmed_*` or `use_for_push` of a confirmed row. Members are read through the service role (no policy for members, the house rule).
- **`crm_set_user_pair(org, conn, remote_user_id, sellton_user_id or NULL, actor) returns crm_user_pairs`**: the admin's pair (`proposed_by` `hand`, confirmed now); a member's first pair on the connection becomes its push owner; a member pair is applied at once (`crm_apply_owner_pair`). Refusals: `23514` `member_not_in_workspace`, `P0002` `remote_user_not_found`. **`crm_confirm_proposed_pairs(org, conn, actor) returns integer`**: every proposal whose member is still in the workspace.
- **`crm_external_ids`** gains `remote_owner_id` (S2, U1, U10), `owner_frozen_at` (S2, D32), `tombstoned_at` (D23), `archived_remote_at`; index (connection_id, remote_owner_id) where not null. The main remote id of a Sellton record for pushes is its link with the lowest `id` that is not `remote_deleted_at` (no column).
- **Tombstones** (D23): AFTER DELETE statement triggers on `companies`, `contacts`, `deals` stamp `tombstoned_at` on the record's links of a `pipedrive` or `hubspot` connection; csv links are 485's undo's; a failure is a WARNING.
- **Owners through the resolver** (S3, D31): `crm_insert_companies` takes `assigned_to_user_id`; `crm_update_companies` and `crm_update_contacts` write `assigned_to_user_id` only where the record's is empty; a user who is not a member is ignored (`crm_member_or_null`). 482's behaviour is otherwise unchanged (482's connector suite passes on 501). `crm_insert_contacts` is unchanged.
- **`crm_apply_owner_pair(org, conn, remote_user_id, sellton_user_id) returns jsonb {companies, contacts, deals}`** (S4, U10): links of the connection with that `remote_owner_id`, `owner_frozen_at` and `tombstoned_at` null; companies and contacts with an empty owner, deals (open and closed) with an empty `owner_user_id`; quiet (`app.crm_suppress_notifications`). Refusal `23514` `member_not_in_workspace`. **`crm_clear_owner_pair(org, conn, sellton_user_id)`** (S5, U5): records linked to the connection owned by that user get an empty owner.
- **`crm_field_maps`**: `organization_id`, `connection_id`, `object` (9.K-I.2 key), `map_kind` (`field`, `customer_label`, `do_not_contact`, `linkedin_field`, `activity_kind`, `close_reason`, `label`), `remote_key`, `remote_value`, `sellton_key`, `direction` (`pull`, `push`, `both`), `wins` (`remote`, `sellton`), `created_by`. Unique (connection, object, kind, remote key, remote value). `crm_set_field_maps(org, conn, map_kind, rows, actor) returns integer` replaces one kind whole. Stages are links (D12), not maps. Rows per kind: customer_label {object company, remote_key = the label field key, remote_value = option id}; do_not_contact {object person, remote_key = field key, remote_value = option id or null, direction push}; linkedin_field {object person or company, remote_key}; close_reason {object close_reason, remote_key = the lost reason's remote id, sellton_key = close reason id or null for other}; label {object label, remote_key = remote label id, sellton_key = deal label id or null to create}.
- **Connection** (D37, D38): `crm_connect(org, provider pipedrive or hubspot, remote_account_id, auth_type, settings, actor) returns crm_connections`: the open row of the same account is reused (settings merged); another account refused `55000` `other_account_connected`; the newest disconnected row of the same account is reopened (its links come back); else a new row. `crm_set_connection_secret(org, conn, ciphertext, expires_at)` (481's format; associated data `<organization_id>:<connection id>:<provider>`; the app seals). `crm_set_connection_settings(org, conn, patch) returns jsonb`: only the admin keys `pull_filter_remote_id`, `pull_pipeline_remote_ids` (empty = all), `push_pipeline_id`, `watch_signals` (D18); a NULL removes the key; any other key `22023` `unknown_setting`. Engine keys in `settings`: `api_domain`, `remote_company_name`, `remote_user_id`, `remote_user_is_admin`, `day_budget_override`, `webhook_ids`, `disconnected_by`. `crm_set_connection_paused(org, conn, paused)`. `crm_disconnect(org, conn, actor)`: status `disconnected`, waiting jobs whose `payload.connection_id` is the connection end `failed` with `error_code` `disconnected`, the secret kept; `crm_clear_connection_secret(org, conn)` once the webhooks are deleted (refused `55000` `connection_open` before a disconnect). `crm_set_remote_metadata(org, conn, metadata)` writes `remote_metadata` (G20: `{filters, fields {company, person, deal}, company_label_options, lost_reasons, deal_labels, activity_kinds}`, each option `{id, name}`, each field `{key, name, type, options}`) and `metadata_read_at`.
- **Job kind `sync_metadata`** (payload `connection_id`; dedupe `sync_metadata:<connection_id>`): users and the remote's metadata read at connect and daily, so the maps screen and the user pairs are ready before the first import. Queued by the connect route.
- **`crm_sync_issues`**: kinds add `owner_not_paired` (S6, once per remote user per run), `owner_differs`, `member_removed` (S6), `push_failed`, `remote_deleted`, `merged`, `reconcile_stopped`, `conflict`, `not_admin`, `value_unmapped`, `field_missing`; column `resolved_at`. `crm_sync_issue_counts(org, conn) returns (kind, issues)` and `crm_sync_issue_page(org, conn, kind, before_id, limit at most 200)` read unresolved rows only.
- **`crm_api_budget`** (pk connection_id, day): `units_spent`, `remote_day_budget`, `remote_day_remaining`, `headers_seen`, `stopped_at`. `crm_budget_spend(org, conn, day, units, remote_budget, remote_remaining, headers) returns (units_spent, day_budget, day_remaining, stop)`: D25, stop at half the day's budget or at 25% remaining; the budget is the remote's, else `settings.day_budget_override`; with neither, no stop on Sellton's own count; a stopped day stays stopped. **507:** it is told again at every call, so a raised budget opens a stopped day (a late answer that says more is left does not: the least counts), and a trigger on `crm_connections` wakes what waits for it (`crm_wake_for_budget`: jobs with `waiting_for` budget, the pushes put back with them, webhook events of code `budget`); two more arguments, `stop_spent_share` and `stop_remaining_share` (the adapter's, `capabilities().budget`; null stops nothing); the call without them keeps the half and the quarter.

### 9.5 Pipedrive: outbox, webhooks, audit, reconcile, record links, purge (502, lane P2, PR B)
Lane P2's G10, G12 to G15, G17 and G18 (main session 2026-12-02), on top of 501. Service role only, RLS on, no policies; every function takes the workspace and refuses another workspace's connection with `P0002`, except `crm_webhook_connection` (below).

- **`crm_sync_outbox`**: `id`, `organization_id`, `connection_id`, `object`, `sellton_id`, `operation` (`create`, `update`, `delete_mark`), `fields` (text array; empty = compare the whole hash), `status` (`waiting`, `in_flight`, `done`, `failed`), `attempts`, `run_after`, `in_flight_until`, `remote_id`, `pushed_hash`, `error_code`, `error_text`, `created_at`, `updated_at`, `finished_at`. One `waiting` row per (connection, object, record): a later change folds its fields in, `create` and `delete_mark` win over `update`.
- **`crm_outbox_add(org, conn, rows [{object, sellton_id, operation, fields}]) returns jsonb {added, dropped, job_queued}`**: a disconnected or csv connection and a tombstoned record take nothing (dropped); a paused connection keeps rows for later; queues one `sync_push` job (dedupe `sync_push:<connection_id>`). The push job, before it ends, claims again and finishes `waiting` with a later `run_after` while rows wait, so a row added during its last claim is not left behind.
- **`crm_outbox_claim(org, conn, limit at most 100)`**: due `waiting` rows, oldest first, set `in_flight` for 5 minutes (the echo guard's "write in flight" mark); nothing while paused or not active; a stale `in_flight` row comes back (or folds into a newer waiting row of the record).
- **`crm_outbox_finish(org, conn, rows [{id, ok, remote_id, pushed_hash, error_code, error_text, retry_after_seconds}]) returns jsonb {done, retried, failed, folded}`**: ok = `done` and the link's `field_hash` = `pushed_hash`, `last_pushed_at` = now (a create makes the link); not ok = back-off 1, 5, 30 minutes (or the remote's retry_after); the fourth failure is `failed` with one `push_failed` issue.
- **`crm_outbox_sweep(org, conn, limit)`**: the safety net, run by the hourly poll: linked deals, companies and contacts changed more than a minute after their last pull or push get an `update` row; deals made in Sellton in the push pipeline (`settings.push_pipeline_id`), not `source_kind` `crm_sync`, made after the connection, not linked and not already in the outbox get a `create` row (D21). It catches what a caller missed; it is not the plan.
- **`crm_echo_check(org, conn, object, rows [{remote_id, raw_hash}]) returns (remote_id, echo, in_flight)`**: echo when the link's `field_hash` equals the incoming hash or a push of the record is in flight. The webhook and poll paths drop echoes.
- **Callers of `crm_outbox_add` (G11: no trigger on hot tables).** Each calls it after its own write succeeds, only when the workspace has an open `pipedrive` connection, one call per request or batch:

| Change (Pipedrive plan) | Where it is written today | Who adds the call | Row |
|---|---|---|---|
| A person creates a deal (D21) | app `src/app/api/deals/route.ts` (`create_crm_deal`), `src/app/api/contacts/[id]/tasks/route.ts` (`create_crm_deal`) | lane P2 (app) | deal `create`, when its pipeline is the push pipeline |
| A reply creates a deal (D21, "both creation sources") | 350's projection (`project_contact_to_crm_deal`), run when Modal's reply handler moves the contact's stage | lane P1 (Modal), after the reply handler's write | deal `create` |
| A person edits a deal: stage, value, owner, won or lost, close date, lines, people, labels (D21, U7) | app `src/app/api/deals/[id]/route.ts` (`update_crm_deal`), `src/app/api/deals/board/route.ts`, `src/app/api/deals/[id]/crm/route.ts` (473's set functions) | lane P2 (app) | deal `update` with the changed fields; `owner` only when the new owner is paired, else an `owner_differs` issue and `owner_frozen_at` (U7, D32) |
| A person writes a note on a linked deal, contact or company (D22) | app `src/app/api/deals/[id]/activities/route.ts` (`add_crm_deal_note`) and the contact and company note routes | lane P2 (app) | note `create` |
| A person edits a linked contact or company | the app's contact and company edit routes | lane P2 (app) | person or company `update` |
| Do Not Contact or unsubscribe set (D34, when a DNC map exists) | Modal's reply classifier (unsubscribe), the app's Do Not Contact action, the unsubscribe link | lane P1 (Modal) and lane P2 (app), each for its own write | person `update`, fields `do_not_contact` |
| A task of D20 made, done or cancelled on a linked deal (call, manual_outreach, add_contact; a nurture draft as "Follow-up draft to review") | Modal's nurture and task writers; the app's task routes | lane P1 (Modal), lane P2 (app) | activity `create` or `update` (I-15 scope) |
| "Send to Pipedrive" on a contact, company or list (D21) | new app action (I-15) | lane P2 (app) | person or company `create` |

  Missed calls are caught by `crm_outbox_sweep` within the hour (records with `updated_at`: deals, companies, contacts; notes and tasks are not swept).
- **Webhooks.** `crm_connections.webhook_user` and `webhook_secret_hash` (sha256 hex of the basic-auth password; never stored in clear, 506 keeps it sealed, 9.8); `crm_set_webhook_credentials(org, conn, user, password_sha256, webhook_ids)` (also `settings.webhook_ids`). The receiver's address carries the connection id; **`crm_webhook_connection(conn, user, password_sha256) returns (organization_id, provider, status)`** is the one connector function without a workspace (like `crm_claim_jobs`) and answers only when user and hash match. **`crm_webhook_events`**: `event_id` unique per connection (a duplicate is ignored), `object`, `action` (`create`, `change`, `delete`, `merge`), `remote_id`, `merged_into_remote_id`, `change_source`, `payload`, `occurred_at`, `received_at`, `claimed_until`, `processed_at`, `outcome` (`applied`, `echo`, `ignored`, `failed`), `error_code`. `crm_store_webhook_events(org, conn, rows at most 500) returns {stored, dropped, job_queued}` (a disconnected connection's events are dropped; queues `webhook_process`); `crm_claim_webhook_events(org, conn, limit at most 500)` (held 5 minutes); `crm_finish_webhook_events(org, conn, rows [{id, outcome, error_code}])`.
- **`crm_sync_audit`** (C64): `run_id`, `object`, `sellton_id`, `remote_id`, `field`, `before_value`, `after_value` (500 characters), `direction` (`pull`, `push`), `created_at`. `crm_audit_write(org, conn, run_id, rows)` (a run of another connection `P0002`); `crm_sync_history(org, object, sellton_id, limit at most 200)` with the provider, newest first.
- **`crm_sync_runs.mode`** adds `push` and `webhook`.
- **`crm_reconcile_finish(org, conn, run, object, max_ratio default 0.02) returns {linked, missing, marked, stopped}`** (D24): the reconcile run stages `list_ids` pages in `crm_sync_records` (payload NULL); links made before the run, not deleted and not tombstoned, that the run did not see are missing; at or under the ratio they get `remote_deleted_at` and one `remote_deleted` issue each; over it nothing is marked and one `reconcile_stopped` issue (`missing=<n> linked=<m>`).
- **`crm_record_links(org, object, sellton_ids at most 500)`**: per link of an open pipedrive or hubspot connection: provider, remote id, `remote_owner_id` and its name (`crm_user_pairs`), `owner_paired`, `owner_frozen_at`, `remote_deleted_at`, `archived_remote_at` (the app's chips: "Owner in Pipedrive: Anna K.", "Deleted in Pipedrive").
- **`purge_crm_sync(org, now, batch) returns jsonb`** (9.8), run by the workspace's `purge` job: webhook events after 14 days, finished outbox rows after 30, audit after 90, staging payloads cut after 14, staging rows of a connection disconnected 30 days ago, budget rows after 90.
- **Owner pair stamps (moved to 502, main session 2026-12-02).** `crm_apply_owner_pair` and `crm_clear_owner_pair` stamp `last_pulled_at` on the links they change, so `crm_outbox_sweep` never pushes an owner fill back. They were written into 501's file after 501 was applied on stage, so they live at the end of 502 as replacements (501's versions are at the end of 502's rollback).

### 9.6 Connectors: the pull (503, lane P2, PR C)
Lane P1's S7 to S12 and its ask `crm_sync_company_customers`; the callers are selltonai-modal#719 (`crm_connect/resolver_sync.py`). Service role only. At most 500 rows a call (`22023` `bad_rows`), an unknown workspace `P0002` `workspace_not_found`. Each row in its own subtransaction, one answer row per `key`; a row the database refuses answers `skip_reason` `refused:<sqlstate>:<detail>`. Quiet (353's switch, put back at the end). No function writes `crm_sync_outbox`; the links of what changed get `last_pulled_at`, so `crm_outbox_sweep` leaves them alone.

- Vendor neutral (binding rule, Borce 2026-12-02): no vendor name in a function. `crm_provider_display_name(provider)` gives the word a customer reads (503: initcap; 505: `crm_providers.display_name`).
- **Key presence (every `crm_sync_*` function, every connector).** A field is written only when the row carries its key. On a record that exists: key absent = Sellton's value stays; key with null = emptied where the column allows, else (a NOT NULL column: names, currencies of a deal, `status`, `is_active`, a stage's place) left as it is; a value = written. A row sent in full is the normal case. On a create an absent key takes the default below, and these keys are needed: pipeline `name` (`no_name`); stage `pipeline_id` (`pipeline_not_found`), `name`, `position`, `meaning` (`refused:23...`); offer `name`, deal label `name` (`refused:23502`); deal `key`, `company_id` (`company_not_found`), `pipeline_id` (`pipeline_not_found`). Defaults: pipeline `active` true, `sort_order` 0; stage `probability` by its meaning; offer `price` and `currency` none, `is_active` true; label `color` none; deal `status` `open`, `name` the company's, `currency` the workspace's (else USD), the rest empty. Two rules stay above it:
  - Status, stage, pipeline, company: a null `company_id` or `pipeline_id` means "not resolved" and skips the row; a null `pipeline_stage_id` keeps the stage of the same pipeline; a null `closed_at` never opens a deal; people are only added (null = none to add).
  - The close reason of a deal that stays closed the same way is replaced only by a reason the row has (a null is the echo of Sellton's own close); on a change of outcome the old reason goes and the row's keys are what there is.
- **`crm_sync_pipelines(org, rows [{key, name, sort_order, active}], connection_id default null) returns (key, pipeline_id, created, name_used, skip_reason)`**: remote pipelines without a link; `source` `crm_sync`, `kind` `new_business`, follow-ups off (D17), `closed_to_new` when not active. The workspace's default pipeline is made first; a taken name gets " (<provider>)", then " (<provider> 2)", by the display name of the connection's provider; the caller passes the connection (without it: the workspace's one open connection that signs in, else " (2)"). An empty pipeline of the sync with the name and no link (a pull that stopped before its links) is taken again. Skip: `no_name`.
- **`crm_sync_pipeline_stages(org, rows [{key, pipeline_id, stage_id, name, position, meaning, probability}]) returns (key, stage_id, created, skip_reason)`**: a linked stage takes name and position, each when its key is there, and keeps meaning and probability (D12). Stages not in the rows stay; when positions meet, the pipeline's stages are numbered again in order, the rows' stages first. Skip: `pipeline_not_found`, `stage_other_pipeline`.
- **`crm_sync_offers(org, rows [{key, offer_id, name, price, currency, is_active}]) returns (key, offer_id, created, skip_reason)`**: by name, else new with `source` `crm_sync` (one found by its name is not written); linked: price, currency and active, each when its key is there, never the name. A price needs a currency: a row that would leave a price without one is refused (`refused:23514`), a lone null `currency` is left out. Skip: `offer_not_found`.
- **`crm_sync_deal_labels(org, rows [{key, name, color}]) returns (key, label_id, created, skip_reason)`**: by name, else new.
- **`crm_sync_deals(org, conn, run, rows) returns (key, deal_id, created, updated, skip_reason, existing_deal_id)`**. Row: `key` (the remote id), `deal_id` (null = create), `company_id`, `contact_ids` (main first), `pipeline_id`, `pipeline_stage_id`, `status` (`open`, `won`, `lost`), `name`, `amount`, `currency`, `owner_user_id`, `write_owner`, `expected_close_date`, `created_at`, `closed_at`, `close_reason_code`, `close_reason_text`, `label_ids`. Create: `source_kind` and `closed_by` `crm_sync`, follow-ups off, and the link with `created_run_id` (a pull that stopped before its own link write updates the deal the next time). Update: the remote wins on what it sends (D6, key presence above); the amount only without lines; an absent or null `status` keeps the deal's, so a short row never reopens a closed deal; people added, none removed; labels replaced when `label_ids` is a list, emptied by null; the owner only with `write_owner` and the key `owner_user_id`, an unpaired or foreign owner empties it (D26, U6); a deal already closed keeps its closer, and its reason unless the row has one; its `closed_at` moves only when the remote's differs by more than an hour. The D33 guard (474) is for Sellton's automation and does not see these writes. Skip: `company_not_found`, `pipeline_not_found`, `stage_not_in_pipeline`, `bad_status`, `bad_currency`, `bad_amount`, `deal_not_found`, `deal_not_linked`, `tombstoned`, `open_deal_in_pipeline` (with `existing_deal_id`). A row's `deal_id` is checked: `tombstoned` when the link of its `key` (or this connection's only link of the deal) is tombstoned; `deal_not_linked` when its `key` is linked to another deal, or when the deal is linked only to other connections (a CSV import is one). A deal linked to none is updated; the caller writes the link.
- **`crm_sync_deal_lines(org, rows [{deal_id, lines [{offer_id, name, quantity, unit_price, discount_percent, position}]}]) returns (deal_id, lines, skip_reason)`**: the lines become the given set (an equal set is left alone; no key `lines` leaves them, null or `[]` empties them; a line's absent keys take a new line's defaults: the offer's name, quantity 1, price and discount 0), the amount their sum, no `lines_change` row; a won deal of a customer gets the owned offers (465), each once per deal, so an ended one does not come back; a closed deal's record (467) is written again with the lines. Skip: `deal_not_found`, `bad_lines`.
- **`crm_sync_company_customers(org, company_ids at most 1000) returns integer`** (D8): customers with `customer_source` `crm_sync`; a customer, and a company whose customer status a person ended, stay as they are.
- Named: a pulled change of `expected_close_date` writes no `expected_close_change` row (478 writes it in `update_crm_deal` only), so the deal report's list has only Sellton's own changes. A deal made in Sellton and moved in the remote to a pipeline that is closed to new deals is refused by 464's guard (`refused:23514:pipeline_not_active`) and listed.

### 9.7 The provider registry (505, lane P2)
Binding rule (Borce 2026-12-02): one normalization layer, connectors on top; no vendor list in a SQL function.

- **`crm_providers`**: `provider` (pk, `^[a-z][a-z0-9_]{1,40}$`), `display_name` (the word a customer reads), `is_crm` (a system of record Sellton syncs with; csv is not), `created_at`. Seeded csv, pipedrive, hubspot. RLS on, no policies, service role only. `crm_connections.provider` references it (481's CHECK is gone). A new connector adds one row in a migration.
- **`crm_provider_is_crm(provider) returns boolean`** (false when unknown) and **`crm_provider_display_name(provider) returns text`**.
- `crm_deal_is_synced` (474), `crm_tombstone_links` (501's trigger function), `crm_connect` (501), `crm_outbox_sweep` and `crm_record_links` (502) and `crm_aged_open_deals` (504) read it; nothing else in them changed.
- The words 'csv' that stay: 481's `crm_ensure_csv_connection` and its secret check, and `csv` as "takes no secret, is not disconnected, takes no outbox row" in `crm_set_connection_secret`, `crm_disconnect` (501) and `crm_outbox_add` (502).

### 9.8 Webhooks, the generic path (506, lane P1)
F-k, I-16 (approved by Borce 2026-12-02). Vendor neutral: the receiver stores a delivery as it came, the engine reads it through the connection's adapter. Service role only; another workspace's connection is `P0002`.

- **The inbox (502's `crm_webhook_events`)**: `raw` (text, at most 256 KB = 262144 bytes, checked), `headers` (jsonb, an allow-list), `attempts`; `object`, `action` and `remote_id` are null only on a delivery nobody has read (`event_id` `raw:<uuid>`); outcome `parsed` (its events are stored). The cap: a delivery carries one record or a list of ids; 256 KB holds a record of 400 fields of 640 bytes, and a claim of 100 deliveries at the cap is 25 MB in one worker. A larger body is stored without its text, ended `ignored`, `raw_too_large`; the poll reads the change.
- **Headers**: `content-type`, `user-agent`, `date`, `x-request-id`, `x-correlation-id`, and the connector's own names in `crm_providers.webhook_headers` (lower case, at most 10; a credential name is refused by a check). Names lower-cased, values cut to 300 characters. `authorization`, `proxy-authorization`, `cookie`, `set-cookie`, `x-api-key` and `x-api-token` can be in neither (two checks). `crm_webhook_safe_headers(provider, headers)` does it.
- **`crm_store_webhook_events(org, conn, rows)`** takes 502's rows and rows `{raw, headers}` in one call; two equal bodies are two deliveries (a body may hold no id: the adapter's event ids are the dedupe key, stored by the engine as `evt:<id>`). The queued job's payload is `{source: crm_connect, connection_id, workspace_id}`; a job that cannot be queued (`job_queued` false) never takes the delivery with it, the minute sweep queues it.
- **`crm_claim_webhook_events`** counts `attempts` and ends an event that was given out ten times (`failed`, its last `error_code`, else `too_many_attempts`); from the fifth on it is given out alone, after the others, so one that kills its worker does not end the rest of its claim. **`crm_finish_webhook_events`** also takes outcome `retry` with `retry_after_seconds` (1 to 86400, 60 without) and `count` (false gives the attempt back), and clears `raw` and `headers` of everything but a `failed` delivery.
- **`crm_webhook_queue_jobs()`** (pg_cron `sellton-crm-webhook-events`, every minute): one `webhook_process` job per active, unpaused connection with events that are due. It is what wakes a retry, a pause that ended, and what arrived while a job was at its end.
- **`crm_stage_records(org, conn, run, object, rows at most 1000) returns integer`**: staging for a run of mode `webhook`; unlike `crm_stage_page` it moves no cursor and no watermark.
- **`crm_set_links_deleted(org, conn, run, object, remote_ids, deleted) returns integer`** (D23): true sets `remote_deleted_at` and writes one `remote_deleted` issue per link, once (null is refused, 22023); false takes the mark and the `field_hash` away (the next read writes the record), never of a link that was merged away. Nothing in Sellton changes.
- **`crm_move_link(org, conn, run, object, from, into) returns text`**: the record of `into` when that is linked, else the record of `from`, whose link is copied to `into` without a hash. The link of `from` keeps its own Sellton record, with `merged_into_remote_id` and `remote_deleted_at`: a Sellton record whose only link is merged away is never made again in the remote (the sweep and the push leave every record alone that has any link) and stays under D33 (`crm_deal_is_synced` and `crm_aged_open_deals` count a merged link). Both linked to different records: one `merged` issue (`merged_into=<id>`) names the Sellton record that is left without a live link; it is not deleted and not merged in Sellton. **This changes one sentence of D23** ("A merge points both remote ids at the surviving Sellton record"): it now holds only when the two ids meet one Sellton record or the survivor was not linked. Merges of merges: a survivor that was merged on is followed to its end, what was merged into `from` before is pointed there, the opposite of a merge that was told before answers `already`. An opt-out of any contact of a merged person (`do_not_contact`, `unsubscribed_at`) is set on all of them through **`crm_opt_out_notes`**. **Only an opt-out is shared, never that one was taken off**: who clears a contact clears that contact, and nothing sets it there again but a new opt-out. A note is written by the trigger `trg_crm_note_opt_out` on `contacts` (only when a flag is set, only for a merged contact; it reads links and writes the note, never another contact, and no fault of it reaches the write) and at the end of a merge: what either side holds goes to the other side (`targets`), and one `check` note a contact is read a minute later, for an opt-out that was written while the two were joined. The group is every contact joined by merged links, over all connections of the workspace (`crm_opt_out_group`). `crm_carry_opt_outs` (pg_cron `sellton-crm-opt-out-notes`, every minute, `SELECT`, a function: the migration runner takes no transaction control) carries them in their order, each in a block of its own, at most 100 notes and about 0.4 seconds a call, one call at a time; what is left waits for the next minute (a note that the time ended in goes on where it ended, without a back-off). A contact that was set is locked until the call ends: a person's own write of it waits at most about half a second, and is never a deadlock's victim. A lock is waited for at most a tenth of a second, and once one was not had, 5 ms for each of the others of the call. The end of a merge carries its own notes under the same bounds; a note the contact no longer agrees with is `superseded`; what is locked or refused waits for that contact alone (30 seconds to an hour, never given up, listed as `skipped`, `opt_out_not_shared` the fifth time). A contact the group reaches only through a disconnected connection is left out and remembered (`missed`); when the connection comes back the note is opened again. The 506 rollback carries the open notes before it drops the table. Done notes are kept 30 days (with `missed` a year). Answers `moved`, `joined`, `already`, `not_linked`, `tombstoned`.
- **`crm_external_ids.remote_read_at`**: when the record was asked from the remote for the last pull that wrote it, a second early (a remote may count in whole seconds), earlier by the adapter's `since_overlap_seconds`; null = not known. The engine writes it with the link. 503's functions and 502's owner pair writes do not touch it (they read nothing from the remote) and are unchanged; `last_pulled_at` keeps its meaning (the sweep's). The push's conflict check takes the earlier of the two; a staged record read before its link's `remote_read_at` is `unchanged`, `older_read`.
- **The password**: `crm_connections.webhook_secret_ciphertext`, sealed (`v1:`, checked; associated data `<org>:<conn>:<provider>:webhook`), `crm_set_webhook_secret(org, conn, ciphertext)`; `crm_clear_connection_secret` (501) empties it, and a disconnected connection takes none. `crm_set_webhook_url(org, conn, url)` keeps the receiver's address in `settings.webhook_url` before the first webhook is made, so webhooks whose ids were never stored are found at the remote by it. The receiver checks `webhook_secret_hash` (502) and never needs it; only the engine opens it, to make a webhook again.
- **Retention**: `raw` and `headers` go when the delivery is read; of one that could not be read after 3 days (`purge_crm_sync`, answer key `raw_cut`); the row after 14 days (502), one nobody has read (a paused connection) after 30. `purge_crm_ended(org, now, batch)` and `purge_crm_ended_all(batch, seconds)` (pg_cron `sellton-crm-purge-ended`, every 5 minutes from 03:03 to 03:58 UTC, batches of 1,000 rows of each table a workspace in turn for at most 5 seconds): `crm_jobs` done or failed 30 days ago (not one a `crm_imports` row names), and `crm_sync_runs` of mode `webhook` that ended 30 days ago with their resolved `crm_sync_records` (a run with an unresolved row, or one an audit row names, stays; so does a row that is newer than a skipped row of its record), of the skips of one state of a record all but the newest after a day, and `crm_create_attempts` (507) older than that whose record is linked or whose connection ended 30 days ago. Nothing waiting or running and no audit row is deleted. `purge_crm_sync` (502) itself is still called by nobody. A parsed event's `payload` may hold the record the event carried; it goes with the row.

**What the engine does with an event** (selltonai-modal `crm_connect/webhooks.py`). Job `webhook_process`, dispatched by `source` (`crm_mailbox` is I-11's; none with a `connection_id` is `crm_connect`). Nothing changes for a connection that is not active, paused, not of this workspace, or not imported yet; an event of another remote account ends `ignored`, `foreign_account`. Per record only the newest event counts; the record is read with `adapter.get` unless the event carries it and it is surely newer than `remote_read_at` and `last_pushed_at`, so order and duplicates do not matter and the result is the poll's. What a push of ours may still be writing waits a minute, five times. `ignored` codes: `foreign_account`, `left_to_poll` (pipelines, stages, labels, a deal that names one Sellton does not know, every object a saved filter may narrow), `object_not_pulled`, `not_chosen`, `not_linked`, `not_found`, `read_since`, `superseded`, `webhooks_not_supported`, `raw_too_large`. It writes through the `crm_sync_*` functions only, adds nothing to the outbox and starts no automation (D33).

**Setup**: `webhook_process` with `{source: crm_connect, connection_id, action: register, url, force?}` or `action: unregister`, dedupe `webhook_setup:<connection_id>`. Register makes and seals the password, stores user and hash, and only then asks the adapter. Nothing queues one before the receiver exists.

### 9.9 The rest of the universal layer (507, lane P1)
F-c, F-d, F-e (approved by Borce 2026-12-02). Vendor neutral; service role only; another workspace's connection is `P0002`. No change to 501 to 506 except the two functions named in 8 and 9.4.

- **Won and lost as stages (F-c), no SQL.** `Stage.outcome` (`open`, `won`, `lost`) and `Capabilities.closes_by_stage`. A closing stage makes no Sellton stage (staged row `skipped`, `closing_stage`); `crm_connections.remote_metadata.closing_stages` = `{pipeline remote id: {won: stage id or null, lost: [stage ids]}}`, written by `sync_metadata` (absent when the remote has none). The adapter says `status` on the deal itself; a pulled closed deal keeps Sellton's last open stage. A pushed closed deal carries `Deal.closing_stage_remote_id` (the won stage, the first lost stage by order); none known: a create is refused `closing_stage_not_known`, an update leaves the status out and lists `value_unmapped`.
- **Associations as their own calls (F-d).** `crm_external_ids.pending_associations` (jsonb, `[[object, remote id], ...]`, 1 to 10, null when none): written in the same upsert as the link of a created record, emptied when made. `Capabilities.associations_separate`, `Adapter.associate(object, remote_id, [(object, remote_id)])`, idempotent. What fails stays; the outbox row ends `association_pending` and is tried again; a try that finds the link of a `create` only associates.
- **The renewal of an OAuth token (F-e).** Only for `auth_type = 'oauth'`.
  - `crm_connections.refresh_locked_until`; `crm_token_lease(org, conn, seconds 1 to 600) returns timestamptz`: the lease, or null while another holds it or the connection is not active. `crm_token_release(org, conn, lease) returns boolean`.
  - `crm_set_connection_tokens(org, conn, secret_ciphertext, refresh_token_ciphertext, secret_expires_at, settings, lease, seen_sha256 = null) returns boolean`. With a lease (the engine): false and nothing changed when the lease is no longer the caller's; a null refresh token keeps the one there is. With a null lease (the app's connect route, after `crm_connect(..., 'oauth', ...)`): both tokens required, the connection is `active`, a renewal under way loses its lease. `settings` are the adapter's own keys; an admin's keys are never changed.
  - `crm_set_needs_reconnect(org, conn, reason, seen_sha256, lease = null) returns boolean`: `needs_reconnect` and `last_error`, only while the stored access token is the one the caller used (sha256 hex of the sealed text).
  - Sealing: 481's format and key; associated data `<org>:<conn>:<provider>` for the access token, `<org>:<conn>:<provider>:refresh` for the refresh token.
  - `registry.register(provider, factory, refresh=...)`; `refresh(refresh_token, settings) -> Tokens(access, refresh, expires_at, settings)` raises `AuthFailed` only when the refresh token itself is refused. Renewed lazily within 5 minutes of the end, and once when the remote refuses the token; no cron. A static token never takes a lease.

### 9.10 Faults of two independent reviews (506 and 507 in place, 2026-12-02)
- **`crm_update_contacts`** writes row by row and answers `{updated, refused: [{id, columns, reason}]}`: a taken email or LinkedIn address (273's indexes) is left out (`taken`), the rest of the row is written; a row that cannot be written keeps its Do Not Contact (reason `...:opt_out` when that could not be written either; the call goes on). A taken value is tried once more after the last row, so the order of the rows does not matter. The engine lists both and reads a refused record again later.
- **Opt-outs**: `crm_external_ids.opt_out_pushed_at` (person links; the engine writes it when the remote was seen to hold the opt-out, and takes it away when a pull reads the record without it). `crm_outbox_sweep` queues every opted-out linked person without it, first, whenever a Do Not Contact field is mapped; leaves a record out whose push failed after its last change (an opt-out is tried again after a day); at most `p_limit` (1,000) rows in all, half of them opt-outs; one whose push ended `done` in the last day, with neither the contact nor the link written since, waits the day. `crm_set_field_maps` empties the stamps only when the field or the option changed. A Do Not Contact map of a field with options needs its option (`crm_set_field_maps`: 22023, `option_required`; the engine ends a sync that has such a map).
- **`crm_outbox_finish`** stamps `last_pushed_at` on every live link of the record, and takes `count: false` (a wait, no attempt).
- **Creates**: `crm_create_attempts` with `crm_create_started(org, conn, object, sellton_id) returns timestamptz` (the start of an earlier create whose end is not known, else null and noted) and `crm_create_ended(...)`. The adapter's `find_existing(object, record, attempted_at)` answers one certain hit, null (surely not there), or raises `NotCertain`: then the row fails `create_not_certain` and is listed, never made twice.
- **Skipped records**: `crm_skipped_to_retry(org, conn, object, limit)`; a poll or reconcile reads them again by id (`crm_sync_records.skip_tries`, 506: it outlives the payload and counts for one state of the record, its hash; back-off to a day, 30 tries; a line whose payload was cut is not asked for; answers `raw_hash` too). The newest skip of a record decides (5,000 records of 30 tries: under a second). A newer row ends a skip, but for one that says nothing about it: payload `opt_out_only`, `older_read`, or an unchanged person whose company is waited for. `lines_not_sure`: lines an answer left out are only taken away when the deal, asked alone, leaves them out too. A person whose company is not there yet is `company_pending`.
- **OAuth**: `crm_set_connection_tokens(..., lease, seen_sha256)`: a late owner stores while the stored token is the one it renewed; `webhook_ids`, `webhook_url`, `day_budget_override` and `disconnected_by` are never an adapter's settings. `crm_set_needs_reconnect(..., lease)` also marks an API token connection, never while another's lease is live. `crm_set_connection_secret` takes the refresh token away. A connector's refresh call ends within 20 seconds (the lease is 60).
- **The Do Not Contact map and the pull**: the watermark of the people carries the map (`#scope:<choice>.<map>`); a changed field or option reads every person once and writes only opt-outs (staged with `opt_out_only`). A text field without a mapped value takes `1, true, yes, y` for a yes; a value that is neither yes nor no is listed (`skipped`, `do_not_contact_unclear: ...`) and changes nothing.
- **Private records (D39, not decided)**: a company, person or deal (with its lines) the remote marks private is not pulled unless `settings.pull_private_records` is true and its owner is paired; listed `skipped`, `private_not_pulled: ...` (one per object with the number, one per linked record that became private, which stays as it is). An issue may stand for many records: `<key>: <count> ...`.
- **Jobs**: `crm_enqueue_job` tries again when the open job of its key ends in between; `mailbox_send` neither waits behind nor counts to a workspace's limit.

### 9.11 Remembered opt-outs (508, 2026-12-03; narrowed the same day)
- **Nothing on `contacts`**: no trigger, index, column or lock. The app's and the jobs' own writes of contacts are as they were.
- **`crm_opt_out_addresses`** (one row an address and a record that says it; `source` the provider, `at`) and **`crm_opt_out_records`** (which record outside says it, under which Do Not Contact `map`, a signature; `taken`): keyed hashes with a random secret of the workspace (`crm_opt_out_secrets`, no grant to any role; a database admin and a backup hold both). An address goes with its last record. A secret that is gone while something is remembered ends the call (`crm_opt_out_secret_missing`, listed); `crm_opt_out_erase_workspace` starts anew. No plain address. The same address whatever its case or tag (`name+tag@`), for opt-outs only.
- **`crm_take_opt_outs(org, connection, people [{record, contact_id, first_met, emails}], withdrawn [record], check [email], map) returns {set, refused [{id, reason}], shared [{person, address}], listed}`**: one call a page, before a contact is made. Fed only by what a connector or a CSV import reads from outside (private, filtered, deleted and tombstoned people too), never by Sellton's own flags. `check`: the addresses the connector or the import is about to make a contact with, or give one; a remembered one makes it Do Not Contact; asked once more after the write. Where the function is not there (the CSV import before 508) nothing is remembered and the file's own Do Not Contact is written.
- **Taken once**: a person who takes the flag off in Sellton is overruled only by a NEW opt-out: the record was read without it in between, another record says it, a file is imported again (with another row), the record meets a contact for the first time, or another Do Not Contact map (a corrected option) says it: the clear was of what the old one said. A record is only withdrawn under the map it was said with last (or when one of the two is not known); what was taken stays taken, and what could not be written under another map is new again the next time. A contact's flag is never taken off (D34). Another field that changes there is none (Borce's open decision (b); this is the default). Nothing in Sellton says when a flag was taken off a contact (`updated_at` moves with every write, and no activity is written), and nothing needs to.
- **Still not checked, by design**: a contact Sellton makes itself: made or given an address by hand, by a play, a list, the app's own imports or enrichment, a signal, a reply or an event registration; a Do Not Contact or an unsubscribe set in Sellton is not remembered past the contact.
- **Erasure**: `crm_opt_out_erase_address(org, email)` (a record outside that still says it is remembered again at its next change), `crm_opt_out_erase_workspace(org)`. Retention: as long as the workspace, unless erased.
- **Once a minute** `crm_carry_opt_outs` calls `crm_look_for_opt_outs(until)` (at most 200 notes, 0.1 seconds): notes whose `missed` contacts are in reach again (instead of a trigger on `crm_connections`). `crm_carry_opt_out_note`: a contact deleted within the minute is carried from its note (`left_at`); one that had the flag when it was left out, or got it since (`reached`, or a note of its own) and was cleared by hand, is left alone; more than 500 in one person is listed (`opt_out_group_too_large`).
- **`crm_outbox_sweep`**: a deal whose push ended `create_not_certain` is queued again when its person or its company was linked after that. `exists_there` waits uncounted for a poll, asks after 15 minutes and then once an hour, at most a day.
- **Admin settings** (`crm_connection_admin_keys`): `pull_private_records`, `mostly_private_ok` too. A first import ends `visibility_unknown` (nothing read) or `mostly_private` (more than 80 percent of at least 20 records of an object private): the job's `error_code`, a failed run, an open issue. While it is unknown the connection's `last_error` says so (`visibility_unknown: ...`) and one issue of object `connection`; a poll or a reconcile goes on with labels, pipelines, stages, offers and the sweep, leaves companies, people, deals and lines untouched and asks again in an hour (`waiting_for`); the webhooks wait.

## 10. Hooks between lanes (plan 10.1)
| Hook | From | To | Shape |
|---|---|---|---|
| Close with a reason | W-1 | DB-1 | `update_crm_deal` with `close_reason_code`, `close_reason_text`, `close_competitor` |
| Reason list | W-1, W-5 | DB-1 | `list_crm_close_reasons`; Settings writes `close_reasons` rows |
| A no and its decide task | M-1 | DB-2 | set the person's stage as today, then `crm_deal_reply_no_details`; make the task of 2.7 when `needs_decision` |
| Company history | M-2, W-2 | DB-3 | `crm_company_history` |
| Aged close reason | M (deal_nurture_repository close_deal_aged) | DB-1 | its update also sets `closed_by = age`, `close_reason_code = aged_out` (until then the trigger writes `system`) |
| Open-deal readers | M-3, W-3 | DB-6 | `crm_route_deal`, `crm_open_deals_for_contact`, `deal_hold_companies(..., p_pipeline_id)` |
| Next follow-up time | M-7 | DB-9 | Modal writes `deals.next_nurture_at`; the dispatcher reads `crm_due_nurture_workspaces` |
| Preferences | M-8, M-9, W-10 | DB-12 | `pipeline_nurture_prefs`, `pipeline_quiet_periods`, `pipeline_account_care` rows |
| Health and records | M-10, W-11 | DB-10 | `crm_deal_health`, `deal_records` |
| Reports | W-9 | DB-11 | the report functions |
| `review-email/route.ts` | I only | | the CRM mailbox branch |
| `modal_sellton_api.py` | M only | | I hands M its cron and route lines |
| Deal drawer Files tab | W shell, I panel | | `deal_files`, `crm_deal_file_excerpts` |
| Deal writer files block | M-13 | I-14 | `load_deal_file_excerpts(deal)` in Python, over `crm_deal_file_excerpts` |
| COPY.md | every lane | W resolves | own block per lane, marked proposed |

## 11. Not in the database
Customer words (COPY.md), the model prompts (template files), secrets (server env, set by Zoran or Borce), the Unipile and Pipedrive calls (Modal and app code).

## 12. Migration numbers
| Number | Task | Content |
|---|---|---|
| 456 | DB-1 | close_reasons, close columns on deals, update_crm_deal close rule, ensure and list functions |
| 457 | DB-2 | reply_no activity type, projection LOST branch, crm_deal_reply_no_details |
| 458 | DB-3 | crm_company_history |
| 459 | DB-4 | offers, offer_files, pipelines, pipeline_stages, pipeline_offers, pipeline_materials, deal_lines, deal_people, deal_labels, deal_label_links, campaigns columns |
| 460 | DB-4 | deals columns, currency widened, new indexes |
| 461 | DB-5 | backfill function and crm_backfill_progress |
| 462, 463 | DB-6 | open deal per pipeline (old index dropped), routing, holds per pipeline, signals scope |
| 464 | DB-7 | pipeline functions |
| 465 | DB-8 | customers |
| 466 | DB-9 | next_nurture_at due query and claim |
| 467, 468 | DB-10 | deal_records, pipeline_stage_stats, health |
| 469, 470 | DB-11 | rollups, report functions, lessons tables |
| 471 | DB-12 | preferences, quiet periods, account care |
| 472 | review of #119 | quiet company link (supabase#120) |
| 473 | DB-7b | board writes: `update_crm_deal` pipeline_stage_id, `crm_board_columns`, the three set functions |
| 474 | D33 | sync guard in SQL (9.3) |
| 475 | for M-7 | `set_crm_deal_next_nurture`, `seed_crm_next_nurture` (6.2) |
| 476 | for M-10 | health writes in 349's bump trigger and their backfill (6.3) |
| 477 | C68 | `crm_usage_counters`, `crm_usage_window`, `bump_crm_usage`, `crm_usage_counts`, `purge_crm_usage_counters` (6.5) |
| 478 | W-9 fix | `expected_close_change` type and its row from `update_crm_deal` (4, 6.4) |
| 479 | M-12 fix | a won renewal deal moves its owned offer's `renewal_date` one term (5.5) |
| 500 | DB-13 | `crm_pipeline_report` with `SET jit = off` and its stuck-deals join narrowed to the pipeline (6.4) |
| 501 | P2 (I-7, I-9) | `crm_user_pairs`, owner columns and tombstones on `crm_external_ids`, owners through the resolver, `crm_field_maps`, connect and disconnect, issue kinds, `crm_api_budget`, job kind `sync_metadata` (9.4) |
| 502, 503 | P2 | 502 outbox, webhook events, audit, reconcile, record links, purge; 503 the pull writes of I-8 |
| 504 | DB (D33 fixes) | the projection's owner name, `crm_aged_open_deals` (9.3) |
| 505 | P2 | `crm_providers` (9.7) |
| 506 | P1 | the generic webhook path, `remote_read_at` (9.8) |
| 507 | P1 | pending associations, OAuth token lease, budget shares, the fair claim (9.9, 8, 9.4) |
| 508 | P1 | remembered opt-outs, the minute's look, the sweep after create_not_certain (9.11) |
| 509 to 519 | spare (DB) | lane DB's range from 2026-12-02 (main session); 480 to 499 stay lane I's |
| 512 | lane C, C1 | `move_crm_deal_to_pipeline`, `crm_open_deal_links`, `crm_linked_to_connection` (5.9) |
| 513 | lane C, C2 and C3 | `pipelines.mode`, the follow-up start, the needs-attention list (6.6) |
| 480 to 483 | I-4 | 480 crm_jobs; 481 crm_connections, crm_sync_runs, crm_sync_cursors; 482 crm_sync_records, crm_external_ids, crm_sync_issues and the stage, match and write functions; 483 crm_imports (supabase#119). They depend only on what stage has, so they merge whenever DB has reviewed them; their manifest lines go after DB's own (456 to 458) at merge |
| 484 | I-10 | CRM mailbox |
| 485 | I-12 | `crm_import_deals`, `crm_undo_import` (7.3) |
| 486 | I-14 | deal files |
| 487 to 499 | spare (I) | |

Merge order per phase: supabase (DB, then I), Modal (M, then I), app (W, then I).

## 13. Defaults DB took that the plans do not state (each needs an "agreed" or a change)
1. **No new task_type enum value** (2.7): the decide, check-in and upsell tasks use existing types with `metadata.reason`, as the cold decide task does, so `task_stats_counts_v2` and the Tasks tabs need no change.
2. **DB-1 refuses a hand close without a reason at once** (C3). From the merge of 456 until W-1 is on stage, the app's drawer and board close (PATCH `/api/deals/[id]` with stage WON or LOST, `src/app/api/deals/[id]/route.ts:275-286`) is answered 500 by the route. Default: 456 and W-1 merge into stage the same hour, 456 first.
3. **"Deal person" in phase 1** (3.4 item 1) is read from the deal's main and stage person, its activities and its tasks, because `deal_people` comes in DB-4. **"The deal's play"** is read from tasks and `campaign_contacts` of `source_campaign_id`, because the projection does not know which play a reply came from (it runs on a `contacts.pipeline_stage` change).
4. **Today's guard stays** inside C1: a no from a deal person at Lead or Meeting requested still keeps the deal open when another person of the company is active (350's rule), so C1 only narrows what closes.
5. **The reply text** reaches the close through `crm_deal_reply_no_details`, called by M-1 after the stage write, because the projection has no reply text.
6. **Health thresholds** (C32) for DB-10, to be agreed with M: at_risk = days in stage over 2 times the stage median (sample 5 or more), or no two-way touch in 30 days, or the last reply negative; slowing = over the median, or no two-way touch in 14 days, or an overdue task; else on_track.
7. **Company history notes** follow C39 ("the owner's"): the deal owner's notes; any member's only when the deal has no owner.
8. **System close reasons** are rows of `close_reasons` (`is_system = true`), so a report reads one table for every code.
9. **Archiving moves or closes only open deals**; a closed deal stays in the archived pipeline with its stage, reasons and notes (C37). A stage meaning edited in `set_crm_pipeline_stages` carries the open deals of that stage to the new `deals.stage` with a `stage_change` row each (house rule 9).
10. **An imported or synced deal may enter a closed pipeline** (`source_kind` import or crm_sync), so a CRM pull never fails on a pipeline closed in Sellton; Pipedrive revision 3 decides whether such a pull goes to Issues instead.
11. **The account care stop of an archived upsell or renewal pipeline** (core plan 4.8: open check-in tasks cancelled with "Pipeline archived") is built with its tasks in DB-12, not in 464.
12. **Who may call the pipeline functions** is the app's check (W-4: workspace admins); the functions take the actor for the timeline only, like `update_crm_deal`.
13. **The play of a person** (DB-6) is read from data (`crm_contact_play`), because the projection runs on a stage change and does not know which play a reply came from. Modal (M-4) passes the play where it knows it (`crm_route_deal`, `record_crm_deal_activity_for_contact` with `metadata.campaign_id`).
14. **A positive reply opens a deal in the play's pipeline** when the company's open deals are in other pipelines and the person is not a person of one of them (plan 4.4); plan 4.3 step 1 (the person's own deal) wins over the play.
15. **A play whose pipeline is closed to new deals or archived** sends a positive reply's new deal to the default pipeline (core plan 4.8 says no new deal enters it; it does not say where the deal goes).
16. **350's "another active person keeps the deal open"** counts only the deal's own people once the company has two open deals; with one open deal it is unchanged.
17. **C38 without a pipeline:** `deal_hold_companies` without `p_pipeline_id` also ends the 365-day hold of a closed deal of an archived pipeline (only Lost within 90 days holds). Before any archive the rows are 452's.
18. **Tests of 462 onward** run in `tests/run-crm-pipelines-contract.sh`; `tests/run-crm-core-contract.sh` applies 456 to 466 in manifest order. The three lines of the core suites that pinned the state before 462 (`crm-core-model-contract.sql` case 4 and case 9, `crm-pipeline-functions-contract.sql` the `DROP INDEX` before case 7) were changed with Borce's OK on 2026-12-01.
19. **A customer switched off by hand keeps its owned offers** (`company_offers` rows stay open); the company page shows them only while it is a customer. Ending an offer is a later screen.
20. **465 marks every company with a Won deal a customer** at the migration (C14 "in every workspace"), since its first Won close; on stage 15 companies in 3 workspaces (15 Won deals, read 2026-12-01).
21. **The due query also reads the snooze and the pipeline's follow-up switch**, so a deal Modal forgot to clear is still not drafted while snoozed or in a pipeline with follow-ups off (C67 says Modal sets NULL for those; this is a second guard).

25. **A reopened deal loses its record** until it closes again (contract 6.3 says the second close overwrites; the delete on reopen keeps reports from counting an open deal as closed).
26. **An imported or synced closed deal** gets its record (reports and lessons read it) but no summary job, so a 30,000-deal import does not queue 30,000 model calls; M-10 may summarise old records in its own pass.
27. **The stage path** is read from the timeline (`deal_created`, `stage_change`), and its `stage_id` is the deal's pipeline's stage of that meaning at the close (the timeline keeps stage names, not stage ids).
28. **A two-way touch** is the last inbound reply (`last_inbound_at`); a deal with none counts from its creation (`two_way_from` `created`).

29. **The rollup's open numbers are the snapshot at the refresh**, so M runs the nightly refresh right after midnight UTC for the day that ended; a past day refreshed later shows the open deals at that later time. Days are UTC days everywhere in 469 and 470.
30. **A rebuilt lesson line keeps its hidden mark** when its trimmed text matches a hidden line (any case); a line reworded by the model shows again until hidden once more.
31. **Each pipeline's lesson weekday** comes from its id (md5); archived pipelines are never due; the workspace summary has no day of its own (M builds it after the day's pipelines).
32. **Not in DB-11:** "customers past their check-in" in the owner activity (reads M-12's check-in tasks; added with M-12), and `crm_usage_counters` and `bump_crm_usage` of 6.5 (no task of plan 10.4 names them; built in 477 on the main session's word, 2026-12-02).
33. **A board move between two stages of one meaning writes no timeline row** (473): reports and the stage path (467, 469) read meanings, so a same-meaning `stage_change` row would count a move into and out of the same stage; the move stamps `stage_updated_at`. Change: a row of its own type if the timeline must show it.
34. **The set functions replace the whole set** (lines are written anew, ids change); people keep `added_by`; the main person stays even when left out (change it through `update_crm_deal`).
35. **The newest reply decides the sentiment** (476): a newer reply with no `metadata.sentiment` sets `last_reply_sentiment` to NULL, so an old "negative" never keeps a deal at risk after a later reply; a reply that arrives late with an older `created_at` changes neither the time nor the sentiment.
36. **`people_engaged` counts every person who replied on the deal** (476: distinct `contact_id` of its inbound activities), deal person or not; a reply with no contact counts no one.
37. **A bumping activity still counts as a touch** (476, main session 2026-12-02): the health write rides 349's bump UPDATE, which moves `updated_at`; only non-bumping rows keep it.
38. **Limits count before the model call and never give back** (477): a failed draft still used its count; the 30-day purge keeps the table small. Lessons and running imports have no counter (6.5).
