# CRM contract (K-1): tables, codes, functions, jobs and hooks

Status: DRAFT for the four lanes (DB, M, W, I). Done when merged (docs only) and M, W and I have each written "agreed" in the PR.
Owner: LANE DB. Section 9 (connector, canonical objects, adapter interface) is drafted by DB and owned by LANE I: I corrects it in the PR.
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
5. **Workspace.** Every table has `organization_id text not null references public.organization(id) on delete cascade`. Every function takes `p_organization_id text` first and filters every statement on it. Each function's contract test has one case where a second workspace's id returns nothing or is refused.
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
Seed: 21 rows per workspace (8 Lost and 6 Won owner codes; the system codes `reply_not_interested`, `aged_out`, `pipeline_archived` as Lost, `crm_reason` and `imported` as both) in the migration, and again by `ensure_crm_close_reasons` for a workspace made later. Built in 456 (#116).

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
- `update_crm_deal(uuid, text, text, jsonb)` and `(uuid, text, text, jsonb, text)`: same shape and grants as today. `p_changes` also accepts `close_reason_code`, `close_reason_text`, `close_competitor`. A change of `stage` to WON or LOST must carry `close_reason_code` naming an active, non-system row of that outcome in the workspace, else `23514` "A close reason is required" (C3) or `22023` "Unknown close reason". `close_reason_text` and `close_competitor` stay optional (C5: asked, free text). It sets `closed_by = owner`. A close reason given without a close is `22023`.
- Rows edited from Settings (W-5): the app writes `close_reasons` directly with the service role (create with a `custom_` code, rename, order, switch off). `code`, `outcome` and `is_system` are never changed after insert.

### 3.4 A no only closes its own deal (457, DB-2, C1, C2, C8)
`project_contact_to_crm_deal(uuid)` keeps its signature and return value; only its LOST branch changes. When a person's stage maps to LOST and the company has an open deal:

1. **Deal person** (`crm_deal_has_contact(deal, contact)`) = the deal's `primary_contact_id` or `stage_contact_id`, a person on one of our touches on the deal (`deal_activities` of type email_out, linkedin_out, note, call_connected, linkedin_connected, task_completed; the person's own inbound reply never counts), a person on one of the deal's tasks (`tasks.deal_id`), and from DB-4 on a `deal_people` row. **The deal's play** = the person has a task with `campaign_id = deal.source_campaign_id` or a `campaign_contacts` row of that play.
2. **Neither** (a no from outside the deal): the deal stays open and unchanged. One activity `reply_no`, title "{name} said no", `metadata` `{outside_deal: true, contact_id, deal_stage, contact_stage}` (`campaign_id` and `reply_excerpt` added by `crm_deal_reply_no_details`). No task.
3. **Deal person or the deal's play, deal at Meeting booked or later** (level 3 or more): the deal stays open. One activity `reply_no`, title "{name} said no: decide", `metadata` `{needs_decision: true, contact_id, deal_stage, contact_stage, deal_person}`. M-1 makes the decide task (2.7). If the person was the main person and another person of the company is active, the main person is swapped as today.
4. **Deal person or the deal's play, deal at Lead or Meeting requested**: today's rule. If another person of the company sits in LEAD to AGREEMENT, the deal stays open (main person swapped as today) and gets one `reply_no` activity `{other_person_active: true}`. Else the deal is set LOST with `closed_by = reply`, `close_reason_code = reply_not_interested`, `close_contact_id` = the person; `close_reason_text` is filled by M-1 (below).
5. CLOSED_WON on a person still maps to nothing (C8).

Activity type `reply_no` is added to the check, with an index `idx_tasks_deal_contact (deal_id, contact_id) where deal_id is not null`. The person's own stage, Do Not Contact and every other trigger are unchanged. Built in 457 (#117).

- `crm_deal_reply_no_details(p_organization_id text, p_contact_id uuid, p_reply_text text, p_campaign_id uuid default null) returns jsonb`: called by M-1 after it set the person's stage. It finds this person's `reply_no` activity or reply close of the last 15 minutes in the workspace, writes the reply's first 500 characters into `close_reason_text` (a close) and into the activity's `metadata.reply_excerpt`, sets `metadata.campaign_id` when given, and returns `{deal_id, outcome: closed|decide|outside|kept_open|none, needs_decision}` so M-1 knows whether to make the decide task. Idempotent.

### 3.5 Company history (458, DB-3, C6, C7, C39)
- `crm_company_history(p_organization_id text, p_company_id uuid, p_exclude_deal_id uuid default null, p_limit integer default 3, p_years integer default 3) returns jsonb`: an array, newest close first, of up to `p_limit` (1 to 10) closed deals of the company closed within `p_years` (1 to 10), never `p_exclude_deal_id`. Each item:
  `{deal_id, name, offer (deal name until DB-4, then the offer names of its lines joined by ", "), outcome: "won"|"lost", closed_at, closed_month: "2026-11", close_reason_code, close_reason_label, close_reason_text (300), competitor, closed_by, stage_reason (the 367 free text on the close, 300), main_contact_id, main_contact_name, owner_user_id, notes: [{created_at, content (300), contact_id, is_pinned, user_id}]}`. Built in 458 (#118).
  Notes: the deal owner's last 3 `contact_notes` on the deal's people (section 3.4 item 1), written before the close plus one day, pinned first, then newest. With no owner, any member's.
- Readers: the deal writer, the deal and customer signal writers, the Strategist's company read (M-2), the drawer's "Earlier deals" (W-2). Cold play writers never call it (C6, C10).

## 4. Activity types added in this build
| Type | Migration | Written by |
|---|---|---|
| reply_no | 457 | projection (3.4) |
| pipeline_move | 459 or 460 | DB-7 (a deal moved to another pipeline, C37) |
| lines_change, people_change, labels_change, expected_close_change | 459 or 460 | DB-4 functions |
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
pipeline_id uuid fk pipelines restrict; pipeline_stage_id uuid fk pipeline_stages restrict (null when WON or LOST is allowed: the last open stage is kept for reports); expected_close_date date; source_kind (2.5) not null after backfill; source_signal_id bigint fk company_signals(brain_signal_id) set null; import_run_id uuid (C45 undo, the `crm_sync_runs` id); next_nurture_at timestamptz (C67); last_inbound_at, last_outbound_at timestamptz; people_engaged integer default 0; last_reply_sentiment text; overdue_tasks integer default 0 (health, 9.5).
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

### 5.6 Backfill progress (461, DB-5)
`crm_backfill_progress`: organization_id pk-part, step text pk-part, started_at, done_at, counts jsonb. The backfill runs per workspace, in batches, can stop and resume, and a second run changes nothing.

### 5.7 DB-4 to DB-8 functions
- `create_crm_pipeline(p_organization_id, p_actor_user_id, p_name, p_kind, p_stages jsonb [{name, meaning, probability}], p_offer_ids uuid[], p_ai_context text) returns pipelines`.
- `update_crm_pipeline(p_organization_id, p_pipeline_id, p_actor_user_id, p_changes jsonb)`: name, kind, ai_context, offers, materials, sort_order, followups_enabled.
- `set_crm_pipeline_stages(p_organization_id, p_pipeline_id, p_actor_user_id, p_stages jsonb [{id?, name, meaning, probability}])`: order, rename, add; a removed stage that holds deals is refused `23514` with the count.
- `set_crm_pipeline_state(p_organization_id, p_pipeline_id, p_actor_user_id, p_state, p_move_plays_to uuid default null, p_open_deals text default null ('move' or 'close_lost'), p_move_deals_to uuid default null) returns jsonb` (C36, C37, C38, C40): refusals `23514` with a code in `DETAIL`: `default_pipeline`, `last_active_pipeline`, `plays_point_here` (with the play ids), `open_deals` (with the count). Moves map by meaning, a missing meaning to the nearest earlier stage, with a `pipeline_move` row on each deal.
- `set_crm_default_pipeline(p_organization_id, p_pipeline_id, p_actor_user_id)`.
- `crm_open_deals_for_contact(p_organization_id, p_contact_id) returns table (deal_id, pipeline_id, stage, owner_user_id, via text)`: through `deal_people`, then the person's companies (reply routing, plan 4.3; under 50 ms at 100,000 deals).
- `crm_route_deal(p_organization_id, p_contact_id, p_campaign_id uuid default null) returns uuid`: plan 4.3 order: the deal whose people include the person; else the deal of the play's pipeline; else the latest activity.
- `deal_hold_companies` (452) gains `p_pipeline_id uuid default null` (C12, C38): held from the same pipeline as today; from another pipeline only for open deals at negotiation or agreement, the people of open deals, and a Lost deal within 90 days. With `p_pipeline_id` null it answers exactly as today.
- `set_crm_deal_lines`, `set_crm_deal_people`, `set_crm_deal_labels(p_organization_id, p_deal_id, p_actor_user_id, p_rows jsonb)`: replace the set, write one activity each.
- `set_crm_company_customer(p_organization_id, p_company_id, p_actor_user_id, p_is_customer boolean, p_source text)`; a Won deal sets it by trigger (C14) and adds `company_offers` rows for the deal's lines.
- `crm_scope_excludes_customers(p_organization_id, p_campaign_id, p_company_ids uuid[]) returns uuid[]`: customers out of a play whose pipeline kind is `new_business` (C15).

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

### 6.3 Deal records and health (467, 468, DB-10, C31, C32)
`deal_records`: deal_id pk fk deals cascade; organization_id; pipeline_id; company_id; outcome `won` or `lost`; closed_at; closed_by; close_reason_code; close_reason_text; competitor; amount; currency; lines jsonb [{offer_id, name, quantity, unit_price, discount_percent}]; cycle_days integer; stage_path jsonb [{meaning, stage_id, entered_at, days}]; people jsonb [{contact_id, name, role}]; source_kind; source_campaign_id; last_replies jsonb [{class, sentiment, at}] up to 3; owner_user_id; notes jsonb (as 3.5); files jsonb [{name, kind, sent_on}]; summary text up to 1200; summary_model text; summary_at timestamptz; created_at. Index (organization_id, pipeline_id, closed_at desc). Written once at close by `write_crm_deal_record(p_organization_id, p_deal_id)` (facts in SQL); the summary is filled later by the `deal_record_summary` job (M). A reopened and closed again deal overwrites its record.
`pipeline_stage_stats`: pipeline_stage_id pk; organization_id; pipeline_id; median_days numeric(8,1); sample_size integer; refreshed_at.
- `crm_deal_health(p_organization_id, p_deal_ids uuid[]) returns table (deal_id, state text 'on_track'|'slowing'|'at_risk', facts jsonb)`: arithmetic on the deal row and `pipeline_stage_stats` only (C32); the thresholds are in section 13 item 6.

### 6.4 Reports, rollups, lessons (469, 470, DB-11, C35, C69)
`pipeline_daily_stats`: organization_id, pipeline_id, day date, stage_key text (a stage id, or `won`, `lost`, `total`), currency text; open_count, open_value, entered, left, won_count, won_value, lost_count, lost_value; pk (pipeline_id, day, stage_key, currency).
`pipeline_lessons`: id uuid pk; organization_id; pipeline_id uuid null (null = the workspace summary); built_at; closed_deals integer; organization_file_id uuid null (the knowledge base document, own category); last_closed_at timestamptz (skip when nothing closed since). Unique (organization_id, pipeline_id) nulls not distinct.
`pipeline_lesson_lines`: id uuid pk; organization_id; lesson_id fk cascade; position; line text; deal_count integer >= 3; deal_ids uuid[]; hidden boolean default false; hidden_by_user_id; hidden_at (C34: a hidden line is read by no writer).
Functions (each `(p_organization_id, p_pipeline_id, p_from date, p_to date, ...) returns jsonb`): `crm_deal_report(p_organization_id, p_deal_id)`, `crm_pipeline_report(...)` (open value by stage live, history from the rollup and `deal_records`, by owner, source and offer, stuck deals, owner activity), `crm_workspace_cards(p_organization_id)`, `refresh_crm_pipeline_stats(p_organization_id, p_pipeline_id, p_day)`.

### 6.5 Limits per workspace (C68)
`crm_usage_counters`: organization_id, day date, kind text (`followup_draft`, `record_summary`, `lessons_build`, `import_running`, `export_hour`), count integer; pk (organization_id, day, kind). Limits are code constants in Modal: 200, 500, 1 per pipeline per week, 3, 5 an hour. `bump_crm_usage(p_organization_id, p_kind, p_limit) returns boolean` (false = over the limit, nothing counted).

## 7. Files, mailbox and import tables (I lane SQL, 484 to 486; contract here)

### 7.1 Deal files (486, I-14, C47 to C49)
`deal_files`: id uuid pk; organization_id; deal_id fk cascade; organization_file_id uuid fk organization_files restrict; kind `proposal`, `contract`, `notes`, `other`; sent_on date; added_by_user_id; text_status `waiting`, `read`, `failed`; created_at. Unique (deal_id, organization_file_id). At most 20 per deal (checked by trigger). The file never enters `campaign_files` or the vector service.
`deal_file_chunks`: id bigint identity pk; organization_id; deal_id; deal_file_id fk cascade; position integer; content text up to 4000; search tsvector generated from content ('simple' config). Index (deal_id), gin (search).
- `crm_deal_file_excerpts(p_organization_id, p_deal_id, p_query text, p_limit integer default 3) returns table (file_name, kind, sent_on, excerpt)`: excerpts of 700 characters, this deal only.

### 7.2 CRM mailbox (484, I-10, I-11, C50 to C56, C75 to C81)
`crm_mailboxes`: id uuid pk; organization_id; user_id text fk user cascade; provider `GOOGLE`, `OUTLOOK`, `MAIL`; unipile_account_id text unique; address text; status `active`, `needs_reconnect`, `disconnected`; connected_at; last_error text; grace_until timestamptz (C53: release time + 30 days for workspaces made before the release); created_at, updated_at. Unique (organization_id, user_id) where status <> 'disconnected'.
`crm_mailbox_messages`: id uuid pk; organization_id; mailbox_id fk; deal_id fk set null; contact_id fk set null; task_id uuid null; direction `out`, `in`, `owner_out`; unipile_email_id text; provider_id text; tracking_id text; internet_message_id text; in_reply_to_message_id text; subject text; excerpt text up to 500; sent_at timestamptz; created_at. Unique (organization_id, internet_message_id) where not null; unique (tracking_id) where not null; index (deal_id, sent_at desc), (organization_id, provider_id). No thread id column (C75).
`crm_mailbox_outbox`: id uuid pk; organization_id; mailbox_id; task_id uuid unique; deal_id; send_after timestamptz; status `waiting`, `sending`, `sent`, `cancelled`, `failed`; attempts; last_error; created_at, sent_at. Partial index (send_after) where status = 'waiting'.
`crm_mailbox_events`: id bigint identity; organization_id null (filled at match); unipile_account_id; unipile_email_id; event `mail_received` or `mail_sent`; payload jsonb (cut to the keys once matched); received_at; processed_at; outcome `matched`, `dropped`, `error`. Unique (unipile_email_id, event) (C77). Partial index (received_at) where processed_at is null. Purged after 14 days.
- `crm_mailbox_daily_count(p_organization_id, p_mailbox_id, p_day date) returns integer` (C56, at most 50).

### 7.3 Import and export (485, I-12, I-13, C42 to C46)
An import is a `crm_sync_runs` row with provider `csv` (9.2). Rows it made are listed in `crm_import_created`: run_id fk crm_sync_runs cascade; organization_id; object `company`, `person`, `deal`; sellton_id uuid; created_at; pk (run_id, object, sellton_id). Undo (7 days) deletes a listed row only when its `updated_at` is not later than `created_at` plus 1 minute and nothing references it that the import did not make.
`crm_exports`: id uuid pk; organization_id; user_id; object `companies`, `people`, `deals`; filters jsonb; status `waiting`, `running`, `ready`, `failed`, `expired`; row_count; storage_path text; expires_at; created_at, finished_at.
The list import (`crm_import_jobs`, `crm_raw_records`) is untouched (C42).

## 8. The job queue (480 to 483, I-4, C67)
`crm_jobs`: id uuid pk; organization_id; kind (below); payload jsonb object; status `waiting`, `running`, `done`, `failed`, `cancelled`; run_after timestamptz default now(); attempts integer default 0; max_attempts integer default 5; locked_until timestamptz; locked_by text; dedupe_key text; last_error text up to 2000; created_at; finished_at. Unique (organization_id, kind, dedupe_key) where status in ('waiting','running') and dedupe_key is not null. Partial index (run_after) where status = 'waiting'. Purged: done after 7 days, failed after 30.
- `enqueue_crm_job(p_organization_id, p_kind, p_payload, p_run_after, p_dedupe_key) returns uuid` (an existing waiting job with the key is returned, not doubled).
- `claim_crm_jobs(p_worker text, p_kinds text[], p_limit integer, p_lock_seconds integer) returns setof crm_jobs`: `FOR UPDATE SKIP LOCKED`; never a second running job of the same (workspace, kind).
- `finish_crm_job(p_job_id, p_worker, p_status, p_error text, p_retry_after timestamptz) returns void`: a retry puts it back to waiting with backoff until max_attempts, then failed.

| Kind | Payload | Producer | Worker |
|---|---|---|---|
| followup_pass | {due_before} | dispatcher (crm_due_nurture_workspaces) | M |
| deal_record_summary | {deal_id} | trigger on close (write_crm_deal_record) | M |
| lessons_build | {pipeline_id} | weekly, spread by pipeline id | M |
| account_care | {pipeline_id} | daily | M |
| stats_refresh | {pipeline_id, day} | nightly, pipelines with a change | DB function, run by M's cron |
| csv_import | {run_id, storage_path, mapping} | app import route | I |
| csv_export | {export_id} | app export route | I |
| deal_file_read | {deal_file_id} | app files route | I |
| sync_run | {connection_id, object, mode: initial|poll|reconcile} | I dispatcher | I |
| sync_push | {connection_id} | outbox | I |
| webhook_process | {source: crm|mailbox, event_ids} | webhook routes | I |
| mailbox_send | {outbox_id} | outbox at send_after | I |
| purge | {table} | nightly | DB function |

## 9. Connector layer (drafted by DB; owned by LANE I, who corrects it in the PR)

### 9.1 Canonical objects (the adapter returns these; the engine writes Sellton rows)
| Object | Fields |
|---|---|
| user | remote_id, email, name, active, is_admin |
| company | remote_id, name, domain, website, linkedin_url, owner_remote_id, is_customer, label_names[], updated_at, deleted |
| person | remote_id, company_remote_id, first_name, last_name, emails[], phones[], linkedin_url, title, owner_remote_id, do_not_contact, updated_at, deleted |
| pipeline | remote_id, name, position, active |
| stage | remote_id, pipeline_remote_id, name, position, probability |
| offer | remote_id, name, price, currency, billing, active |
| deal | remote_id, title, company_remote_id, person_remote_ids[], pipeline_remote_id, stage_remote_id, status open|won|lost, amount, currency, owner_remote_id, expected_close_date, close_reason_text, label_names[], created_at, closed_at, updated_at, deleted |
| deal_line | remote_id, deal_remote_id, offer_remote_id, quantity, unit_price, discount_percent |
| note | remote_id, parent (deal|person|company) and its remote_id, content, author_remote_id, created_at |
| activity | remote_id, type, subject, due_at, done, parent and its remote_id, owner_remote_id |
| label | remote_id, name, color |
| close_reason | remote_id, outcome, text |

### 9.2 Engine tables (480 to 483)
`crm_connections` (id, organization_id, provider `pipedrive`, `hubspot`, `csv`; auth_type `token` or `oauth`; secret_sealed bytea (the 404 pattern, key `CRM_CREDENTIALS_KEY`, never selected by the app); remote_account_id; api_domain; status `active`, `paused`, `error`, `disconnected`; settings jsonb; connected_by_user_id; created_at, updated_at; unique (organization_id, provider) where status <> 'disconnected'),
`crm_user_pairs` (connection_id, remote_user_id, user_id null, state `proposed`, `confirmed`, `unpaired`, `deactivated`; pk (connection_id, remote_user_id)),
`crm_external_ids` (connection_id, organization_id, object, sellton_id uuid, remote_id text, field_hash text, last_pulled_at, last_pushed_at, remote_deleted_at, sellton_deleted_at; unique (connection_id, object, remote_id), index (organization_id, object, sellton_id)),
`crm_field_maps` (connection_id, object, sellton_field, remote_field, direction `pull`, `push`, `both`, wins `remote` or `sellton`; pk (connection_id, object, sellton_field)),
`crm_sync_cursors` (connection_id, object, cursor text, changed_since timestamptz; pk (connection_id, object)),
`crm_sync_runs` (id, organization_id, connection_id, mode `initial`, `poll`, `reconcile`, `csv_import`; status; counts jsonb; started_at, finished_at, error),
`crm_sync_records` (id bigint, run_id, connection_id, object, remote_id, email_lower, domain, linkedin_url, payload jsonb, hash, resolved_at, outcome; index (connection_id, object, remote_id), (connection_id, email_lower), (connection_id, domain)),
`crm_sync_outbox` (id, organization_id, connection_id, object, sellton_id, operation `create`, `update`, `delete`, fields jsonb, status, attempts, run_after, last_error; partial index on waiting by run_after),
`crm_webhook_events` (id bigint, connection_id, remote_event_id unique per connection, payload, received_at, processed_at; partial index unprocessed),
`crm_api_budget` (connection_id, day, units_spent, remote_remaining; pk (connection_id, day)),
`crm_sync_issues` (id, organization_id, connection_id, run_id, kind, object, remote_id, sellton_id, detail jsonb, resolved_at),
`crm_sync_audit` (id bigint, organization_id, connection_id, run_id, object, sellton_id, field, before jsonb, after jsonb, direction, at; index (organization_id, object, sellton_id, at desc); purged after 90 days, C64).

### 9.3 Adapter interface (plan 7.3)
One folder per provider under `services/crm_connect/adapters/`, one class:
`capabilities() -> dict`, `check_auth() -> dict`, `list_users() -> list[user]`, `read_metadata() -> {pipelines, stages, fields, labels, offers, close_reasons}`, `pull_page(object, cursor, since) -> (records, next_cursor)`, `get(object, ids) -> records`, `push(object, operation, record) -> remote_id`, `register_webhooks()`, `delete_webhooks()`, `parse_webhook(request) -> events` (own signature check), `list_ids(object) -> iterator[remote_id]`, `cost(call) -> units`, `read_rate_headers(response) -> {remaining, reset_at}`.
CSV: `pull_page` over the stored file only.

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
| 472 to 479 | spare | fixes |
| 480 to 483 | I-4 | connector engine tables and crm_jobs with its functions |
| 484 | I-10 | CRM mailbox |
| 485 | I-12 | import created rows, exports |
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
