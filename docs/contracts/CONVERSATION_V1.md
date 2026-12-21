<!-- Copy of sellton-planning lanes/CONTRACT_CONVERSATION_V1.md (D1-4). The planning repo is the source; change both in one go. -->

# The conversation contract, v1.5

**Current version: 1.5 (2026-12-21, D1-29), additive over 1.4.** Read against
`sellton-new-engine` `stage` `5496266`, cited as in 1.3. Everything marked **new 1.5** is either served there already
and fixed here, or marked **not served yet** with the lane that builds it. Nothing in 1.4 changes.

**Changes in 1.5:**

- **`AskOut`, the answer of `POST /ask`** (D1-29, planning's ASK and W1's ASK of 2026-12-17, decision 71): its ten
  fields, `people[]`, `taps[]`, `open`, `brief`, and its errors and limits, fixed as served (section 3.9), from E-AK1's
  recordings (`service/tests/fixtures/web_mock/ask/`, the tenth set). An answer has no deal or list link: what a door
  can open is in `open`, `people[]` and `taps[]` (GAP-1072).
- **`open: {tab: crm_settings}`** (E-C1, decision 72, lane E's ASK of 2026-12-18 19:00; not served yet, behind
  `ENGINE_CRM_SYNC_ANSWER`): "sync my HubSpot deals" opens the door's CRM settings; the engine never syncs.
- **Next** (E-T1, lane E's ASKs of 2026-12-19; section 3.6): `/next/bulk` takes `dismiss` (proposals only);
  `TaskAction.kind: unavailable` with a new `line`; `/do` closes a reminder with nothing to open; a reminder over a set is
  its task only; `owner.initials` may be `""`; a dashboard count that doesn't exist yet is left out.
- **The engine's rows in `tasks`** (decision 77, 552; section 6): `task_type` NULL and what else keeps every web
  workflow off them.
- **Versions renumbered:** what was 1.5 (D1-22, wave 2) is 1.6; what was 1.6 (D1-26, wave 3) is 1.7 (section 7).

**Version 1.4 (2026-12-14, D1), additive over 1.3.** Read against `sellton-new-engine` `stage` `b2c42294`,
cited as in 1.3. Everything marked **new 1.4** is **not served yet**: lane E builds it on what it has already merged
(E-PH6b's store, E-PH6a's pause, E-PH6e's offers). Nothing in 1.3 changes.

**Changes in 1.4:**

- **The person's own hours** (E-PH6b, lane E's ASK of 2026-12-14 19:00; the phone's S780 and A252): `hours` on
  `Settings`, `PUT /settings/hours`, the `Hours` and `HoursIn` shapes and their codes (section 3.5). Served only with
  `ENGINE_OWN_HOURS` on: off, `hours` is null and the route answers 404 `not_found`, so nobody sets hours the engine
  doesn't follow yet (D1's call; lane E or W says if the setting is wanted sooner). No table: the entry is kept
  in `organization.mobile.work_hours[user_id]` (B-1089).
- **Today's status line** (S745, GAP-1068 (3)): `Today.status`, served since S442 and never named here, fixed as served,
  with `action: resume_sending | null`, new 1.4: the workspace's automatic pause gets the door's "Resume sending",
  which calls 1.2's `POST /mailbox/resume` (section 3.8).
- **`POST /today/dismiss`** (S762, GAP-1068 (3)): the X on a chat offer, its row on Today and its chip (section 3.8).
- **S830, the billing pause, proposed only** (GAP-1066 (3)): `GET /me`'s `billing`, the 402 `workspace_paused`,
  `status.action: billing_resend` and `POST /billing/resend`, in section 8 until Modal serves `GET
  /billing/mobile/state` (the phone's Z1) and the resend (Z4), with D1-14.
- **Versions renumbered:** what was 1.4 (D1-22, wave 2) is 1.5; what was 1.5 (D1-26, wave 3) is 1.6 (section 7);
  at 1.5 they moved again, to 1.6 and 1.7.

**Version 1.3 (2026-12-04, D1-11), additive over 1.2.** Read against `sellton-new-engine` `stage` `5db7c96`;
every served fact cites the engine as `file:line` under `service/app/`. Everything marked **new 1.3** is either served
there already and fixed here, or marked **not served yet** with the lane that builds it. Nothing in 1.2 is removed: where
1.2 named something the engine never served (`status: done`, `too_big`, `say` with `words`), the old name stays accepted
and goes at major 2.

**Changes in 1.3:**

- **Settings** (W2-8; W2's INFO 2026-11-23): the `Settings`, `SettingsIn`, `AwayIn`, `Learned` shapes; `PUT` and
  `DELETE /settings/away`, `GET /settings/learned`, `DELETE /settings/learned/{note_id}`; their codes (section 3.5).
  `PATCH /settings` answers `away` as `GET` does (GAP-1043, the engine fixes it).
- **`limits` in `Settings`** (lane E's ANSWER 2026-11-25), not served yet, lane E builds it: the send cap's 1 to 80 by
  1, warned above 50; Autonomous at 5 approved; the away picker's 7, 1 to 90 days. **The engine refuses an Away end more
  than 90 days out**: 422 `until_too_far` (Zoran's decision).
- **Language:** `Settings` has no language field at 1.3; the engine's language is `Accept-Language` (section 1). The
  per-member field comes with 1.6 (D1-22; named 1.5 until 2026-12-21, 1.4 until 2026-12-14).
- **W1's six points** (W1's INFO 2026-11-17): the 413 is `too_large` (`too_big` accepted, gone at major 2); the codes
  `plays_unavailable` (503), `too_late` (409), `too_large` (413) listed; a `say` sends its `text` back (`words` accepted,
  gone at major 2); the alternative kinds `open_play` and `one_reminder`; the `text` card; `status` is `draft | active
  | canceled` (`done` never sent, gone at major 2); a POST reply's `after: null` and its lines; `retry_after_seconds:
  null` polls at 10 seconds; the headers in and out (section 1).
- **`database_unavailable`** (E-R2b), not served yet, lane E builds it: `retry_after_seconds: 30` in the body and
  `Retry-After: 30`.
- **`GET /next`, its actions, `GET /dashboard`** with the `Task`, `Tile`, `Next`, `Dashboard` shapes (section 3.6),
  not served yet: lane E builds them in E-T1, lane W builds W2-3 and W2-4 on a mock of them. Section 8 keeps only what
  is still proposed.
- **The list view** (E-LV1, E-LV1b; lane E's ASKs of 2026-12-10; added 2026-12-14, read against `b2c42294`): `GET
  /lists/{list_id}`, its export, Keep, Drop, Find people and Add to a play, served behind `ENGINE_LIST_VIEW` (off);
  the `List`, `ListRow`, `ListAction` and `ListAdded` shapes and their codes (section 3.7). W1-5 builds on them.
- Also found at `5db7c96` and fixed: the wait kind `grow`; the `voice_unavailable` (503) and `note_not_found` (404) codes.

**Version 1.2 (2026-11-16, D1-4), additive over 1.0.** Everything marked **new 1.2** is what the engine already
serves at `sellton-new-engine` `stage` `e64fea74`, fixed as the contract (GAP-1002, GAP-1008, GAP-1010, GAP-1022; web
G-W37, G-W39, G-W41, G-W49, G-W50). Nothing in 1.0 is renamed or removed.

**Date:** 2026-10-24. **Owner:** lane D (Zoran). **Tested by:** lane E (the engine serves it) and lane W (the door renders it); lane A already consumes it. **Source:** the engine's `api/plays.py` models at a9d0d81e (`PlayReply`, `MessageOut`, `QuestionOut`, `WaitingOut`, `LookingOut`, `SummaryOut`, `FeedItem`, `PlayInputIn`), fixed as a contract, plus the additions of the architecture document section 6 (marked **new**). Additive changes bump the minor (1.1, 1.2); a removal or a changed meaning bumps the major and waits for E and W.

## 1. Principles

- One conversation, two doors. The engine returns messages, cards and at most one open question; a door renders them and sends words or a choice back. A door never invents a choice, a line or a default.
- A choice is an `alternative`, not a tap: `say` carries the words the user would have said; the door shows a button or a chip and sends the words back.
- The question id travels back with the answer; a stale answer is `409 question_changed`.
- Language comes from the person's settings (`member_settings.language`), not from a header. Until the phone build that reads settings is out, the engine honours `Accept-Language` when it is present (transition, removed at major 2).
  **1.3, what the engine serves:** no setting carries a language yet (`Settings` has no language field,
  `api/settings.py:69`); every line is in the language of `Accept-Language`: `de` for a `de` or `de-*` tag of the highest
  weight, else `en` (`i18n/__init__.py:38`, `:41`). A door sends `Accept-Language` on every call. The per-member field
  comes with 1.6 (D1-22); the header stays read until major 2.
- Reads carry `ETag`; the same read with `If-None-Match` answers `304`. A thread read with `?after=<message id>` returns only the newer lines and says so.
  **1.3, what the engine serves:** the ETag is on `GET /plays` and `GET /plays/{id}/messages` (`main.py:38`), with
  `Cache-Control: no-cache`; a 304 has no body (`main.py:183` to `:193`). `GET /next` and `GET /dashboard` carry it too
  when lane E builds them (section 3.6). Other reads have none yet.

**Who is calling (added 2026-10-27, Q-W01).** Every route takes Clerk's JWT as `Authorization: Bearer`; the engine resolves the organisation, the user, the switch row and the roles from it, and every query is scoped by the organisation at the store layer. The phone calls the engine's hostname directly. The web door calls through its own origin: a Next.js route `src/app/api/engine/[...path]` forwards the method, the path, the query, the body and the `Authorization` header unchanged, and returns the status, `ETag`, `Retry-After` and the body unchanged; it has no logic, no cache and no retry, and it is the door's only API route for the engine. The engine's hostname is never in a browser.

**The headers, in and out (new 1.3, W1's G-W14).** In, besides `Authorization`: `If-None-Match` (the reads with an
ETag, above), `Accept-Language` (the language, above), and `Content-Type: application/json` on a body (multipart on the
photo and file uploads). Out: `Content-Type: application/json` on every body (a 204 has none); `X-Request-Id` on every response, the id a 500's line
asks the person to give support (`main.py:221`; the 500 also carries it as `request_id` in its body, `main.py:218`); `ETag` and `Cache-Control` on the reads above; `Retry-After`
(seconds) on every 429 (`main.py:264`), on `GET /me`'s 503 `org_not_ready` (`api/auth.py:65`, `:66`), and on the 503
`database_unavailable` once lane E builds E-R2b (section 2). The web's route forwards `If-None-Match` and
`Accept-Language` in, and `Content-Type` and `X-Request-Id` out, as it forwards the rest: unchanged.

## 2. Routes

| Method, path | Takes | Returns | Note |
|---|---|---|---|
| `POST /plays` | `NewPlayIn {text?}` | `PlayReply` (201) | the first words make the play and are answered in the same call |
| `POST /plays/{id}/input` | `PlayInputIn` | `PlayReply` | one turn: words, a choice, a confirm, links; `question_id` required when answering a question |
| `POST /plays/{id}/input` with multipart | `photos[]`, `text?` | `PlayReply` | business cards (today's `/cards` folds into `input` at 1.1) |
| `POST /plays/{id}/input` **new 1.1** | `people[]` (pasted or dropped: name, email, company, linkedin), `files[]` | `PlayReply` | E-28; same screening and batch readback as cards |
| `GET /plays` | | `Feed` | ETag |
| `GET /plays/{id}/messages?after=` | | `PlayReply` | ETag; `after` null means the whole thread (on this route; a POST's `after`: section 3) |
| `POST /plays/{id}/delete` | `{keep: bool}` | `Deleted` | a second delete answers the same |
| `POST /plays/{id}/rename` | `{name}` | `PlayReply` | |
| `POST /plays/{id}/undo` | | `PlayReply` | within the undo window after a confirm |
| `POST /plays/clear` | | `{cleared}` | the caller's drafts |
| `POST /ask` **1.5: shape fixed** | `AskIn {text}` (4,000 characters at most; past 1,000 read as a paste) | `AskOut` | home's chat: an answer, or a play to open with words, or a new play (section 3.9; `api/ask.py:106`) |
| `GET /today` | | `Today {line, items[], older[], feedback?}` | no model call; 1.4: `status` with `action` (section 3.8) |
| `POST /today/dismiss` **new 1.4, not served yet** | `DismissIn {id}` | `Dismissed` | a chat offer put away by its X, the caller's own (S762; section 3.8) |
| `GET /plays/{id}/stats` | | `Stats` | |
| `GET /people`, `/people/{id}`, `/companies`, `/companies/{id}` | | directory models | unchanged from `api/directory.py` |
| `GET /me`, `/settings`, `PATCH /settings` | | | language lives here from 1.1 (1.3: not yet, section 1); the settings' shapes: section 3.5 |
| `GET /settings` **1.3: shape fixed** | | `Settings` | the caller's own switches (`api/settings.py:116`) |
| `PATCH /settings` **1.3: shape fixed** | `SettingsIn` (unknown keys refused) | `Settings` | nothing is written unless the whole body is valid (`api/settings.py:170`); its `away` as `GET` says it (GAP-1043) |
| `PUT /settings/away` **new 1.3** | `AwayIn` | `Settings` | away until a day, as Home's tap keeps it (S697; `api/settings.py:130`) |
| `DELETE /settings/away` **new 1.3** | | `Settings` | "I'm back"; quiet when not away (`api/settings.py:155`) |
| `GET /settings/learned` **new 1.3** | | `Learned` | what Sellton learned from the caller's edits (S140; `api/settings.py:231`) |
| `DELETE /settings/learned/{note_id}` **new 1.3** | | `Learned` | the note stops counting and never comes back (`api/settings.py:239`) |
| `PUT /settings/hours` **new 1.4, not served yet** | `HoursIn` (unknown keys refused) | `Settings` | the caller's own zone and working day (E-PH6b, the phone's S780); 404 `not_found` while `ENGINE_OWN_HOURS` is off (section 3.5) |
| `GET /next?play=&kind=&overdue=` **new 1.3, not served yet** | | `Next` | ETag; the Next screen in one call (A8, W2-3); lane E builds it in E-T1 (section 3.6) |
| `POST /next/{id}/do` **new 1.3, not served yet** | | `TaskAction` | the prepared action (section 3.6) |
| `POST /next/{id}/snooze` **new 1.3, not served yet** | `{until: tomorrow \| next_week \| <ISO day>}` | `Task` | 422 `bad_until` for a day not ahead |
| `POST /next/{id}/done`, `/dismiss`, `/accept` **new 1.3, not served yet** | | `Task` | a second call answers the same; `accept` turns a proposal into a task, `dismiss` drops it (the engine keeps the proposal's own reason, spec 7.9); either on a task that isn't a proposal: 409 `not_a_proposal` |
| `POST /next/bulk` **new 1.3, not served yet** | `{ids: [string], action: snooze \| done \| dismiss, until?}` (max 100; `dismiss` new 1.5) | `{changed: int}` | several at once ("snooze everything to Monday"); `dismiss` changes proposals only, a task that isn't one is left and not counted (no 409 in a bulk call) |
| `GET /dashboard` **new 1.3, not served yet** | | `Dashboard` | ETag; the dashboard's rows 1 and 2 in one call (A13, W2-4), no model call (section 3.6) |
| `GET /lists/{list_id}?status=&offset=0&limit=200` **new 1.3** | | `List` | a play's companies as rows; the list id is the play's id (section 3.7; `api/lists.py:85`) |
| `GET /lists/{list_id}/export?status=` **new 1.3** | | CSV | `text/csv; charset=utf-8`, an attachment (section 3.7; `api/lists.py:98`) |
| `POST /lists/{list_id}/keep`, `/drop`, `/find_people` **new 1.3** | `{company_ids: [string]}` (1 to 1,000) | `ListAction` | a turn of the play itself (section 3.7; `api/lists.py:177`) |
| `POST /lists/{list_id}/add_to_play` **new 1.3** | `{company_ids: [string], play_id: string}` | `ListAdded` | the companies offered in another play (section 3.7; `api/lists.py:195`) |
| `PATCH /plays/{id}/settings` **new 1.2** | `PlaySettingsIn {autonomous?: bool \| null, followups?: {on?: bool, count?: int, approved?: cancel \| send}}` (unknown keys refused) | `PlayReply` (with `settings`) | the play's own Autonomous and follow-ups (S450); `autonomous: null` follows the user's switch; a key left out is unchanged; follow-ups switched off while approved ones wait answer 409 `approved_waiting` until `approved` says cancel or send (S451). `angles` stays off (B-1029) until a later version names it |
| `GET /plays/overview` **new 1.2** | | `Overview` | the week and every play's numbers in one call (S229) |
| `GET /stats` **new 1.2** | | `WeekStats` | the week's line |
| `GET /plays/{id}/stats` **1.2: fields fixed** | | `Stats` | was named with no field in 1.0 (GAP-1010) |
| `POST /onboarding/website` **new 1.2** | `{domain}` (max 253) | `WebsiteOut` (202) | research starts; poll `GET /onboarding/card` after `retry_after` |
| `POST /onboarding/intro` **new 1.2** | `{text}` | `{saved: bool}` | |
| `POST /onboarding/answers` **new 1.2** | `{topic, text}` | `{saved: true, topic}` | `topic`: `company_name \| what_we_sell \| who_buys \| why_they_buy \| approach \| writing \| voice_sample \| never_say \| company_address` |
| `GET /onboarding/card` **new 1.2** | | `CardPending \| CardShown` | |
| `POST /onboarding/card` **new 1.2** | `CardIn {approve?, correction?, edit?: {field, text}}` (one of them) | `CardPending \| CardShown \| CardApproved` | `edit.field`: `company_name \| what_we_sell \| to_whom \| edge \| approach \| writing` |
| `GET /onboarding/sample` **new 1.2** | | `SampleShown \| SampleNone \| SamplePending` | 404 `sample_off` while the engine's sample is off |
| `POST /onboarding/sample` **new 1.2** | `{edit: {subject?, body}}` (subject max 300) | `SampleShown` | |
| `POST /onboarding/sample/voice-line` **new 1.2** | `{accept: bool}` | `CardShown` | |
| `GET /mailbox` **new 1.2** | | `Mailbox` | read-only; Settings > Connections |
| `POST /mailbox/connect` **new 1.2** | `{return_url?, provider?: gmail \| outlook \| other}` | `ConnectLink {url, kind: create \| reconnect}` | the door opens `url`; the engine sends the person back to `return_url` (an app link) |
| `POST /mailbox/resume` **new 1.2** | | `{resumed: true}` | 404 `not_paused` when sending isn't paused; 1.4: it lifts the workspace's automatic pause too (`api/mailbox.py:121`, `adapters/mail/bounces.py:194`), and Today's `status.action: resume_sending` calls it (section 3.8) |
| `GET /conversations?tab=focus\|sent\|received\|waiting` **new 1.2** | | `Conversations` | what the engine built for A14 (S187); replaces section 8's proposed `/conversations` shape |
| `GET /conversations/{play_id}/{contact_id}` **new 1.2** | | `ConversationThread` | one person's thread in one play |

Errors, every route: `{detail: <code>, line: <sentence in the person's language>, request_id}`; `X-Request-Id` on every response. Codes the door must handle: `question_changed` (409), `play_busy` (409), `play_canceled` (409), `play_not_found` (404), `limit_reached` (429), `too_many_requests` (429), `brain_unavailable` (503), `database_unavailable` (503), `internal_error` (500). A door shows `line` as it is.

**New 1.2, the onboarding, mailbox and sample codes:** `no_active_org` (409), `start_with_the_website` (409), `no_card_yet` (409), `no_sample_yet` (409), `no_voice_line` (409), `sample_off` (404), `not_paused` (404), `bad_domain`, `empty_intro`, `empty_answer`, `bad_address`, `approve_or_correction`, `bad_edit`, `return_url_not_an_app_link` (422), `onboarding_unavailable`, `writer_unavailable`, `card_unavailable`, `mailbox_unavailable`, `mailbox_store_unavailable` (503). A code a door doesn't know is shown by its `line` (when the body has one) or as the generic error; never retried on its own.

**New 1.3, codes the engine already sends** (W1's G-W12): `plays_unavailable` (503: a play store or the engine isn't
connected, e.g. `api/conversations.py:93`, `api/plays.py:267`), `too_late` (409: the never-write Undo after its window,
`api/never_write.py:97`), `too_large` (413: a share, a photo, an attachment or a file over its limit,
`api/plays.py:556`, `:841`, `:1398`, `:1444`). **`too_large` is the code; 1.2's `too_big` was never sent** (only a
docstring says it, `plays/sharing.py:77`): a door that also matches `too_big` keeps working; `too_big` leaves the
contract at major 2.

**New 1.3, the settings codes** (section 3.5): `settings_unavailable` (503), `voice_unavailable` (503),
`devices_unavailable` (503), `send_cap_out_of_range` (422), `bad_notify` (422), `bad_until` (422), `until_too_far` (422,
not served yet), `confirm_above_50` (409), `autonomous_after_five_approved` (409), `note_not_found` (404); and
`no_active_org` (409) as on onboarding. **New 1.3, the Next codes** (section 3.6, not served yet): `task_not_found` (404),
`not_a_proposal` (409), `bad_until` (422). A body the route's model refuses (an unknown key where unknown keys are
refused, a wrong type) is FastAPI's own 422, whose `detail` is a list, not a code: a door shows the generic error.

**New 1.3, the list view's codes** (section 3.7): `not_found` (404, every list route while `ENGINE_LIST_VIEW` is off),
`list_not_found` (404), `play_not_found` (404), `no_companies` (422), `not_at_step` (409), `same_play` (409),
`play_canceled` (409), `plays_unavailable` (503).

**New 1.3, `database_unavailable` says when to try again** (E-R2b; not served yet, lane E builds it): the 503's body is
`{detail: "database_unavailable", line, retry_after_seconds: 30}` with the header `Retry-After: 30` (today: `{detail,
line}`, `main.py:156`). A door may offer Retry after that many seconds; it never retries on its own.

**New 1.4, codes** (not served yet): on `PUT /settings/hours`, `nothing_to_set`, `bad_timezone`, `bad_start`, `bad_end`,
`start_after_end`, `bad_days` (422, `model/work_hours.py:189`), `not_found` (404, while `ENGINE_OWN_HOURS` is off), and
as on the other settings routes `no_active_org` (409) and `settings_unavailable` (503); on `POST /today/dismiss`,
`not_a_chat_row` (422), `no_active_org` (409), `dismiss_unavailable` (503).

**New 1.5, the codes of `POST /ask`** (served; E-AK1's recordings): `empty_text` (422), `no_active_org` (409),
`play_store_unavailable` (503) carry no `line`, so the door says its own words; `database_unavailable` and
`brain_unavailable` (503), `too_many_requests` and `limit_reached` (429) carry a `line` in the person's language; a 500
is `{detail: internal_error, request_id, line}` (`main.py:233`). A 429 sends `Retry-After`; a door never retries on
its own.

## 3. Shapes

```yaml
PlayReply:
  play_id: string
  name: string
  status: draft | active | canceled | done
                                    # 1.3: the engine sends draft (nothing sent), active (sent) or canceled (discarded),
                                    # api/plays.py:286; `done` was never sent: accepted, removed at major 2
  turn: string                      # engine-internal; a door never branches on it
  pending_question: Question | null
  messages: [Message]
  waiting: Waiting | null
  summary: Summary
  paused: bool
  looking: Looking | null
  after: string | null              # the message id these come after; null = whole thread
                                    # 1.3, fixed to the engine (W1's G-W17): that reading holds on GET /plays/{id}/messages
                                    # (api/plays.py:1679 to :1685). On a POST `after` is null and `messages` are the lines
                                    # that call added, the person's and Sellton's (api/plays.py:1068 to :1074), not the
                                    # thread; a few POSTs (the same new play asked twice, a person's chat) answer the
                                    # whole thread. A door merges `messages` into what it has by `id`, either way.
  # new 1.2 (all additive; a door that doesn't draw one ignores it):
  event: {name, start?, end?, city?, booths: bool} | null    # an event play's event and its booth list (S194)
  understood: {line, parts: {roles, companies, kind, where, size, goal}} | null   # what the play read in the ask (S424); each part string or null
  delete: {people: int, asks_why: bool} | null      # what a delete would do (S422): its N people kept or removed; a cancel asks why once an email went
  undo: {kind: delete | never_write, path, until} | null    # an Undo for 30 seconds (S422): POST `path` before `until` (ISO); past `until`, none
  signals: [object]                 # the signals of its companies still in it, newest 3 a company; on GET /plays/{id}/messages only, else []
  target_count: int | null          # how many the ask wants ("find me 20 ..."), for "Found 12 of 20"; null when it names no number
  stopped_because: string | null    # why the play stopped, one plain line in the person's language; null while it runs
  stopped_at: string | null         # ISO; null while it runs or when never recorded
  settings: PlaySettings | null     # on GET /plays/{id}/messages and PATCH /plays/{id}/settings only, else null

PlaySettings:                       # new 1.2 (S450, S451)
  autonomous: bool | null           # the play's own choice; null follows the user's switch
  autonomous_effective: bool
  autonomous_allowed: bool          # true when it may be set (5 approved, or the user's switch on)
  followups: {on: bool, count: int, most: int, days: [int, int], days_min: int, days_max: int,
              dates: [string], can_raise: bool}   # dates: each step's first day (ISO), empty before the plan

Message:
  id: string
  role: user | sellton
  text: string | null
  card: Card | null
  refs: object | null               # quiet: true marks a line never spoken aloud
                                    # new 1.2: decided: {sent, scheduled, skipped} on a confirm's line
  created_at: string                # ISO 8601

Question:
  id: string
  kind: confirm_send | offer | turn
  text: string
  alternatives: [Alternative]

Alternative:                        # the door renders text; sends back what the kind says
  kind: say | start | cards | wait | reply | roles | draft | signal | connect_mailbox | add_card
        | raise_cap | suggestion | send_in_a_week | reply_draft | list    # list: new 1.1
        | one_reminder | open_play                                       # new 1.3
  text: string
  words: string | null              # say, start: the words to send back
  payload: object | null            # the rest: sent back as `choice`
  # 1.3, fixed to the engine (W1's G-W20): a `say` carries `text` and no `words` in every recording and in the code
  # (e.g. plays/tidy.py:99, plays/hold.py:78): the door sends `text` back as the words. A `say` that carries `words`
  # (1.0's reading) sends `words`; `words` on a `say` is accepted until major 2. `start` keeps its `words`
  # (plays/grow.py:566). Other keys on a `say` (`contact_id`, plays/texting.py:360) are the engine's; the door ignores them.
  # one_reminder (new 1.3): {kind, text: "One reminder"}, the follow-ups' Change; sent back as words, its `text`, as a
  #   `say` is (plays/machine.py:96; tests/test_s19c_brief_and_one_reminder.py:300).
  # open_play (new 1.3): {kind, text, play_id}, a share that belongs in another play (api/plays.py:770): the door opens
  #   that play (GET /plays/{play_id}/messages); nothing is sent back.

PlayInputIn:
  text: string | null
  confirm: bool | null
  choice: object | null             # an Alternative's payload, with its kind
  links: [{url, label}] | null      # max 3
  question_id: string | null
  people: [{name, email, company, linkedin}] | null   # new 1.1, max 300
  files: [upload] | null                               # new 1.1

Waiting:
  kind: person | companies | people | people_first | more | drafts | people_at
        | grow                      # new 1.3: a running play's "10 more", Brain still looking (S695; model/state.py:408)
  retry_after_seconds: int | null   # 1.3 (W1's G-W18): null when Brain named no interval; the door polls at 10 seconds,
                                    # the engine's own floor (plays/machine.py:148, plays/wait_clock.py:22)

Looking:
  kind: people | people_first
  companies: int
  more: int

Summary:
  companies: int
  people: int
  sent: int | null
  replied: int
  next_followup_at: string | null

FeedItem:
  play_id, name, status, turn, last_message: Message | null, unread: bool, paused: bool, contact_id: string | null
  autonomous: bool, autonomous_label: string | null      # new 1.2
Feed:
  plays: [FeedItem], line: string | null                 # line: new 1.2

Deleted:                            # new 1.2 fields: people, undo_until
  play_id, deleted: bool, kept: bool, people: int, undo_until: string | null

PlayInputIn, new 1.2:
  draft_id: string | null           # the draft card a tap came from (its message id); a replaced draft is refused (S320)
  shared: {kind: url | contact | text, ...} | null   # one thing shared into Sellton (S188); too big 413 `too_big`, another kind 422
                                                     # 1.3: the 413's code is `too_large` (api/plays.py:556, :841; section 2)
```

### 3.1 New 1.2: the play's numbers (`GET /plays/{id}/stats`, GAP-1010)

```yaml
Stats:
  people_found: int
  people_emailed: int
  emails_sent: int | null
  emails_waiting: int
  emails_planned: int | null
  next_email_at: string | null
  replied: int
  reply_rate: int | null            # per 100
  replies_by_kind: {<kind>: int}    # S73's dict, kept as it is
  kind_labels: {<kind>: string}
  out_of_office: int
  by_email: [{sequence: int, label, sent: int, replied: int}]
  meetings: int
  calls: int
  notes: int
  bounced: int
  opted_out: int
  members_by_status: {<status>: int}       # status: to_write | waiting | sent | replied | meeting | not_now | opted_out | bounced | held
  companies_by_status: {<status>: int}     # the same keys
  status_labels: {<status>: string}        # in the play's language
  conversion: Conversion | null
  pending: [{reason: waiting | scheduled | paused | held, count: int, at: string | null, reasons: [string], pace: int | null, line}]
  send_waiting: {label, inputs: [{play_id, question_id, input}], need_yes: int} | null   # "Send the waiting ones"; null when nothing waits

Conversion:
  first_emails: int
  replies: int
  positive_replies: int
  meetings: int
  outcome: string
  replies_per_100: int | null
  positive_per_100: int | null
  meetings_per_100_replies: int | null
  outcome_per_100: int | null
  replies_by_kind: [{kind, label, count: int, positive: bool}]
    # all six kinds, always, in this order: meeting, interested, question, not_now, other, not_interested;
    # label in the play's language; positive for every kind but not_interested; the counts add up to `replies`.
    # The same name as S73's top-level dict, but this one is a list inside `conversion` (E's ASK 2026-11-06).

WeekStats:   {since, emails: int | null, replies: int, meetings: int, line}
Overview:    {week: WeekStats, plays: [{play_id, name, state: needs_you | running | paused | stopped,
              numbers: {companies, sent: int | null, replied, reply_rate: int | null, meetings}, next: {line, at} | null, needs: string | null}]}
```

### 3.2 New 1.2: onboarding (GAP-1008, web G-W39)

```yaml
WebsiteOut:     {status: researching, domain, retry_after: int}
CardPending:    {pending: true, waiting_for: research | intro | writer, retry_after: int | null}
CardShown:      {pending: false, company_name, what_we_sell, to_whom, edge, verticals: [string], line, sources: [string],
                 approved: bool, approach: string, writing: string}
CardApproved:   {approved: true, written: bool, kb_seed: object}
SampleShown:    {shown: true, company: {name, domain}, to, subject, body, language: en | de, edited: bool,
                 voice_ask: {language: en | de, topic: voice_sample, line} | null, voice_line: {line, was} | null}
SampleNone:     {shown: false, why: no_company | writer}
SamplePending:  {pending: true, waiting_for: brain | writer, retry_after: int | null}
```

A door tells the union members apart by `pending`, `approved` and `shown`, never by which fields are present.

### 3.3 New 1.2: the mailbox (GAP-1022, web G-W49)

```yaml
Mailbox:
  status: none | connected | disconnected
  email: string | null
  reason: string | null
  since: string | null
  checked_at: string | null
  refused: {email, at, message} | null
  paused: {since, bounced: int, of: int} | null
  deliverability: {domain, checked_at: string | null, provider, spf: bool | null, dkim: bool | null, dmarc: bool | null} | null
  message: string | null
  why: no_mail_google | no_mail | null
```

### 3.4 New 1.2: conversations (A14, S187)

```yaml
Conversations:
  tab: focus | sent | received | waiting
  items: [ConversationItem]
  counts: {focus: int, sent: int, received: int, waiting: int}
  line: string | null

ConversationItem:
  contact_id, play_id, name, company, label, label_text, line
  at: string | null
  email_id: string | null
  group: answer | meeting | question | not_now | stopped | null
  read: string | null
  action: object | null             # rendered as the engine sent it
  actions: [object] | null
  later: object | null

ConversationThread:
  play_id, contact_id, name, company, play_name
  messages: [{kind: sent | received | scheduled, subject, text, at: string | null, goes_at: string | null, open_url: string | null}]
  reply: {email_id, draft: Draft | null, readback: bool, group: (as above) | null, read: string | null, action: object | null} | null
  email: {draft: Draft | null, readback: bool} | null
  can_reply: bool
  why_not: erased | bounced | unsubscribed | colleague | null
  question: string | null

Draft: {id: string | null, subject, body, files: [{id, name, size: int}], fact: Fact | null}
```

### 3.5 New 1.3: settings (W2-8; `api/settings.py`)

```yaml
Settings:                           # GET /settings, PATCH /settings, PUT and DELETE /settings/away (api/settings.py:69)
  send_cap: int                     # emails a day from the mailbox
  autonomous: bool | null           # follow-ups go without asking; null until the person answers
  timezone: string | null           # the person's day; read-only (no key in SettingsIn)
                                    # 1.4: with ENGINE_OWN_HOURS on, the person's own zone, as hours.timezone
                                    # (core/db.py:772); off, the workspace's, as before
  followups_approved: int           # Autonomous may be switched on at limits.autonomous_at
  company_address: string | null    # the workspace's postal address in a first email's footer; null while the footer is off
  notify: Notify | null             # the caller's own; null where the phones' store can't be read
  price: string | null              # the workspace's price, as said
  remind_day_before: bool | null    # the meeting reminder goes without asking; null until offered
  reminders_approved: int           # reminders sent on a yes; "Always remind the day before" is offered at 3
  away: Away | null                 # while the caller is away, else null (api/settings.py:93; domain/person/away.py:154)
                                    # on PATCH too: the engine answers null there today (GAP-1043, api/settings.py:206)
                                    # and fixes it to answer as GET does
  limits: Limits                    # new 1.3, not served yet: lane E builds it; on every route that answers Settings
  hours: Hours | null               # new 1.4, not served yet (E-PH6b): the caller's own zone and working day; null
                                    # while ENGINE_OWN_HOURS is off, or where organization.mobile can't be read (the
                                    # rest of Settings still answers); on every route that answers Settings

Notify:  {quiet: {from, to} | null, off: [group]}      # api/settings.py:44; from, to: HH:MM in the person's own time
         # group: replies | waiting | finds | meetings | signals | warm | other (model/mobile/notify.py:8);
         # the mailbox's pushes are never off. Default: quiet 21:00 to 08:00, nothing off (domain/person/quiet.py:15)

Away:    {from: string | null, until: string, hold: all | followups, note: string | null}   # ISO days (api/settings.py:51)
         # all: first emails, follow-ups and reminders wait; followups: follow-ups and reminders wait, first emails go
         # (domain/person/away.py:27, :28)

Limits:                             # new 1.3, not served yet (lane E's ANSWER 2026-11-25); the engine's own numbers,
                                    # so a door draws its pickers from them and never keeps its own
  send_cap:   {min: 1, max: 80, step: 1, warn_above: 50}
              # validate_cap (adapters/mail/cap.py:48), get_send_cap_max (platform/config.py:13, :646),
              # get_send_cap_warn (platform/config.py:14, :738): above warn_above, PATCH needs confirmed: true
  autonomous_at: 5                  # get_autopilot_ask_at (platform/config.py:17, :662)
  away_days:  {start: 7, min: 1, max: 90}
              # the away picker: it opens at today + start; the end is min to max days after the person's today.
              # The engine refuses an end past max (until_too_far, below): a new refusal, Zoran's decision 2026-12-04

SettingsIn:                         # PATCH /settings; unknown keys refused (api/settings.py:82)
  send_cap: int | null              # limits.send_cap.min to max, else 422 send_cap_out_of_range;
                                    # above warn_above without confirmed: 409 confirm_above_50
  autonomous: bool | null           # true before followups_approved reaches autonomous_at (and not on already):
                                    # 409 autonomous_after_five_approved; false any time
  confirmed: bool                   # default false: the person saw the warning above 50
  notify: Notify | null             # checked whole, else 422 bad_notify; 503 devices_unavailable where it can't be kept
  remind_day_before: bool | null
  # a key left out (or null) is unchanged; nothing is written unless the whole body is valid (api/settings.py:170 to :206)

AwayIn:                             # PUT /settings/away; unknown keys refused (api/settings.py:60)
  until: string                     # ISO day, after the person's today; else 422 bad_until (api/settings.py:146, :148)
                                    # new 1.3, not served yet: more than limits.away_days.max (90) days after the
                                    # person's today, 422 until_too_far
  from: string | null               # ISO day, today when none; after `until`: 422 bad_until
  hold: all | followups             # default all
  note: string | null               # max 200

Learned:     {notes: [{id, said, edits: int}]}   # api/settings.py:212; said: in the person's language, as the play said
             # it; edits: how many of their edits are behind it. DELETE of an unknown or removed id: 404 note_not_found

Hours:                              # new 1.4, not served yet (model/work_hours.py:231 `shown`, from `of` at :115)
  timezone: string                  # IANA. The first found: set in the app, the calendar's, the phone's, the
                                    # workspace's, the house default
  start: string                     # "09:00", the person's own time
  end: string                       # "18:00"; "24:00" is the end of the day
  days: [int]                       # ISO weekdays, 1 Monday .. 7 Sunday, sorted
  timezone_from: app | calendar | phone | workspace | default
  hours_from: app | default         # default: 09:00 to 18:00, Monday to Friday (model/work_hours.py:31)

HoursIn:                            # PUT /settings/hours; unknown keys refused; only the keys sent change
                                    # (model/work_hours.py:189 `checked`, with what was kept)
  timezone: string | null           # an IANA name ("Europe/Berlin"; UTC and GMT taken; "CET", "EST" refused):
                                    # else 422 bad_timezone. null: back to the calendar's, then the phone's, ...
  start: string                     # "HH:MM", 00:00 to 23:59, else 422 bad_start (null refused too)
  end: string                       # "HH:MM", up to 24:00, else 422 bad_end (null refused too)
                                    # start before end, with what was kept, else 422 start_after_end; one of the two
                                    # sent with neither kept: the other is 09:00 or 18:00
  days: [int]                       # 1 to 7, at least one, else 422 bad_days; a repeat dropped
  # an empty body: 422 nothing_to_set. Nothing is written unless the whole body is valid. The answer is Settings,
  # with hours as it now stands
```

The codes: `GET`, `PATCH` and both `/settings/away` routes answer 409 `no_active_org` without a workspace and 503
`settings_unavailable` while the settings can't be read (`api/settings.py:109`, `:112`, `:150`); the learned routes the
same with 503 `voice_unavailable` (`api/settings.py:227`). `DELETE /settings/away` when not away answers `Settings` as it
is, never an error (`api/settings.py:165`).

**The hours, new 1.4.** The person's own entry only (`principal.user_id`), kept by `PersonHours.set_hours`
(`adapters/db/org_mobile.py:78`) as minutes with the time it was set, `{timezone, start, end, days, at}`; two
writes at once are serialized on `organization.mobile`'s revision. The door's setting, as the phone's A252 draws it:
a zone search with "Use my calendar's" (sends `timezone: null`), start and end in half hours, the seven days as
toggles; it sends only what changed and redraws from the answer. With `hours` null the door shows no setting. Nobody
is ever asked for a zone in speech. With `ENGINE_OWN_HOURS` on, the send day, the cap's reset, quiet hours, Today's
times, the morning push, the follow-ups' days, the reminders and the evening recap follow it (E-PH6b).

**Away elsewhere.** Home's words set the same entry ("Hold everything until Mon 9 Nov", `POST /ask`, `api/ask.py:3356`
to `:3360`). The 90-day refusal holds there too: `POST /ask` answers with a line saying the end is too far and keeps
nothing (not served yet; lane E writes the line), never an error code.

### 3.6 New 1.3, not served yet: Next and the dashboard (A8, A13; spec 7.9; E-T1, W2-3, W2-4)

Lane E builds these in E-T1 (`GET /next` and the task actions) and with it `GET /dashboard`; lane W builds W2-3 and
W2-4 on a mock of them. Both reads carry an ETag and make no model call; the door renders, never computes, never reorders.

```yaml
Next:                               # GET /next?play=&kind=&overdue=
  line: string | null               # Sellton's one line above the list ("Nothing needs you. 2 proposals below.")
  one: Task | null                  # the one thing: the first task, its action ready
  groups: [{key: needs_me | today | this_week | later | waiting_on_them, label: string, tasks: [Task]}]
                                    # in the engine's order (spec 7.9); label in the person's language; an empty group is left out
  proposals: [Task]                 # proposed: true; Accept or Dismiss
  counts: {needs_me: int, overdue: int}   # the nav badge is needs_me, never the whole list

Task:
  id: string
  kind: reply | call | email | meeting | deal | signal | reminder | lead | hygiene    # an unknown kind: a plain icon
  action: string                    # the one action, about five words, in the person's language ("Answer Jonas")
  why: string                       # why now, one grey line ("replied 2 h ago", "from Marek's note")
  person: {id, name} | null
  company: {id, name} | null
  play_id: string | null
  deal_id: string | null            # null until deals (stage 4)
  due_at: string | null             # ISO
  best_hour: string | null          # HH:MM in the person's time; call tasks
  overdue: bool
  status: open | snoozed | done | dismissed
  snoozed_until: string | null      # ISO day
  owner: {id, initials, mine: bool}  # 1.5: initials "" when the workspace knows no name for them (the door draws
                                    # its placeholder); the name as the web reads it: user_profiles.display_name,
                                    # else org_seats.user_name, else the email before the @; the initials the web's
                                    # rule (src/features/people/initials.ts): the first letters of the first and last
                                    # word, upper case, at most two
  proposed: bool                    # a proposal: Accept or Dismiss in place of Do and Done
  source: {kind: string, id: string}   # the row that caused it (spec 7.9: a task is a row with a source)
  prepared: {kind: draft | number | brief | thread | fix, id: string | null, line: string | null} | null
                                    # what Do opens; line: the draft's first line, the number, the fix in words.
                                    # An unknown kind renders as "Open"

TaskAction:                         # POST /next/{id}/do
  kind: open_thread | open_play | call | open_brief | done | unavailable
                                    # 1.5 unavailable: the engine can't do it yet (a merge of two records); the task
                                    # stays open and unchanged
  line: string | null               # new 1.5: with unavailable, why, in the person's language ("Merging two records
                                    # isn't ready yet; merge them in your CRM."); null on the other kinds
  path: string | null               # the engine read the door opens: /conversations/{play_id}/{contact_id} or
                                    # /plays/{id}/messages; a send still goes through that play's own yes
  number: string | null             # call: the number to dial
  task: Task | null                 # done: the task as it is now (a hygiene fix applied in one tap)

Dashboard:                          # GET /dashboard: rows 1 and 2 of A13
  line: string | null
  tiles: [Tile]                     # in the engine's order
  next: [Task]                      # the first five of Next, in its order: the same tasks, not a second list

Tile:
  key: replies | leads | meetings | next | waiting | signals     # an unknown key: drawn as its label and counts
  label: string                     # in the person's language
  counts: [{key: string, label: string, n: int, href: string | null}]
            # replies: new, waiting_for_me, answered_by_sellton · leads: new_today, untouched, routed_to_me ·
            # meetings: today, this_week, to_prepare · next: needs_me, overdue ·
            # waiting: drafts, first_emails, answers, posts · signals: this_week
            # href: the engine's list route with its filter (/conversations?tab=received, /next?overdue=true): the
            # door maps it to its own screen; null: the count is text
  change: string | null             # one line, the change since yesterday
  ready: bool                       # false: drawn greyed with no links (leads until wave 4)
```

Rendering rules added: a `Task.prepared` of unknown kind renders as "Open"; a count with no `href` is text; the door
never reorders groups, tasks, tiles or counts. **1.5:** a `TaskAction` of unknown kind shows its `line`, or nothing,
and keeps the task as it is.

**New 1.5, what the actions do** (lane E's ASK of 2026-12-19 22:00):
- **`/do` on a chat reminder:** with nothing to open, it closes the reminder and answers `done` with the task as it is
  now (`status: done`); with a person, a thread or a number, it answers that kind and the task stays open until Done.
- **A reminder over a set** ("remind me Monday about these five"): on its day only its task, the walk as `prepared`
  (`kind: brief`, `line` the walk's first line). No chat message, so it doesn't show twice; Today's line may count it.
- **A dashboard count that doesn't exist yet** (`replies.answered_by_sellton`, `waiting.posts`) is left out, never 0:
  the door draws the counts it gets. The team view (`view=team`), assignment and the dashboard's rows 3 and 4
are not in 1.3 (section 8).

### 3.7 New 1.3: the list view (E-LV1, E-LV1b; spec A4, A9; `api/lists.py`, `plays/list_view.py`, `plays/list_actions.py`)

Served by the engine at `b2c42294` behind `ENGINE_LIST_VIEW` (off; every route below is 404 `not_found` while it is
off). A list is a play's companies: `list_id` is the play's id (spec A9, "every play's list"), and the 1.1 `list`
card's `list_id` is that id. A play that isn't the caller's, or is deleted, is 404 `list_not_found`.

```
List {                                   # GET /lists/{list_id} (api/lists.py:85)
  list_id: string
  name: string                           # the play's name
  total: int                             # every company of the list
  count: int                             # the companies the status filter keeps
  running: bool                          # Brain is still looking for the play
  by_status: {offered, kept, dropped, written, replied, stopped: int}
  status_labels: {offered, kept, dropped, written, replied, stopped: string}   # in the app's language (en, de)
  offset: int                            # query, 0 or more; default 0
  limit: int                             # query, 1 to 1000; default 200
  rows: [ListRow]                        # the filtered rows from offset, at most limit
}
ListRow {
  company_id: string
  name: string
  domain: string | null
  line: string | null                    # what it does, Brain's line from when the play found it
  size: int | null                       # employees
  country: string | null
  people_found: int
  status: offered | kept | dropped | written | replied | stopped
  fit: number | null                     # null until the play keeps a fit (the engine's GAP-1061)
}
ListAction = List & {                    # POST /lists/{list_id}/keep | drop | find_people (api/lists.py:164)
  said: [string]                         # what the play said in its chat this turn, in the app's language
  asked: string | null                   # the play's question now, or null
}                                        # the List part is the first page, unfiltered (offset 0, limit 200)
ListAdded {                              # POST /lists/{list_id}/add_to_play (api/lists.py:195)
  play_id: string                        # the play the companies went to
  added: int
  already: int                           # already in that play, not added again
  said: [string]
  asked: string | null
}
```

- **The filter:** `status` is one of the six; anything else is FastAPI's 422. `offset` and `limit` page the filtered
  rows.
- **Export** (`api/lists.py:98`, `plays/list_view.py:95`): `text/csv; charset=utf-8`, `Content-Disposition: attachment;
  filename="list-<list_id>.csv"` (characters other than letters, digits, `_` and `-` become `_`, 80 at most). Columns
  `company,domain,line,size,country,people_found,status`; a cell starting with `=`, `+`, `-`, `@`, a tab or a carriage
  return gets a leading `'`, so a spreadsheet never runs it. Same `status` filter, no paging.
- **The actions' body:** `{company_ids}`, 1 to 1,000; duplicates count once, ids not in the list are left out, and
  none left is 422 `no_companies`. Each action is a turn of the play, exactly as the chat's taps:
  - at "Keep these?": Keep and Find people are the keep's yes with the other offered companies tapped off (people are
    then found there, metered as the chat's); Drop is the keep's tap-off;
  - at the people and the drafts: Drop taps off the people or drafts at those companies;
  - on a running play: Drop asks first in the chat (`asked` is "Stop writing to the 12 people at these 5
    companies?"), and the list is unchanged until the person's yes in the chat; Keep and Find people are 409
    `not_at_step`;
  - 409 `not_at_step` too while the play's own question is open, or wherever the play can't take the action.
  - a selection the step has nothing to act on (Drop at the drafts where none of those companies has a draft) is a
    200 with `said: []` and `asked: null`; nothing changes (`plays/list_actions.py:60`).
- **Add to a play:** the companies join the other play's offer at its keep, or are offered as its new companies on a
  running play with nothing open and nothing offered yet ("Keep them?"; `plays/list_actions.py:85`); nothing is
  looked for before the person's yes. 404 `play_not_found` (not the caller's,
  or gone), 409 `same_play`, 409 `play_canceled`, 409 `not_at_step`, 422 `no_companies`.
- **503 `plays_unavailable`** when a store or the engine can't be reached, as on the play routes.
- No model call for the GET and the export; an action costs what the same turn costs in the chat.

### 3.8 New 1.4: Today's status line and a chat offer put away (S745, S762; `api/today.py`, `plays/today_status.py`)

```yaml
Today:                              # GET /today; 1.0 named {line, items[], older[], feedback?}; 1.4 names `status`
  status: Status | null             # served (api/today.py:252): one line under Today's title (S442)

Status:                             # api/today.py:167
  line: string                      # "Writing 4 emails for Logistics Austria.", in the person's language
  kind: working | waiting | scheduled | quiet | blocked
                                    # one line by that priority, blocked first (plays/today_status.py:200)
  action: resume_sending | null     # new 1.4, not served yet (S745): resume_sending only on a blocked line that is the
                                    # workspace's automatic pause (bounces, remove-me replies: bounces.workspace_paused,
                                    # plays/today_status.py:193), which needs ENGINE_SEND_GUARDS on to happen at all.
                                    # Never on a disconnected mailbox (it comes first), a pause set by hand,
                                    # MOB_SENDS_OFF or a limit line: those aren't the person's to lift.
                                    # Proposed: billing_resend (section 8)

DismissIn:   {id: string}           # 1 to 200; a chat row's item id, "chat:<id>" (plays/chat_tasks.py:63): Today's row
                                    # of kind chat, or the Ask box's chip for the same offer
Dismissed:   {id: string, dismissed: bool}   # false when it was gone already
```

**`action: resume_sending`.** The door puts "Resume sending" on the line. The tap calls `POST /mailbox/resume` (served
since 1.2): it lifts the workspace's automatic pause and the caller's own mailbox's bounce pause, and the count starts
fresh. A 404 `not_paused` is done too (a colleague resumed first). Then the door reads `GET /today` again. A door that
doesn't know an `action` shows the line with no button.

**`POST /today/dismiss`.** The X on a chat offer: that one row goes for good, the caller's own; nothing is sent or
scheduled. Twice is never an error (`dismissed: false`). An id that isn't a chat row: 422 `not_a_chat_row`; no
workspace: 409 `no_active_org`; the store not there: 503 `dismiss_unavailable`. The door takes the row and the chip
off at once and puts them back with the error line on a failure (the phone's A249). Served whatever
`ENGINE_PLAY_FIXES_2` says: the switch decides only when an offer settles or lapses by itself (`plays/chat_tasks.py:173`,
`:200`).

### 3.9 New 1.5: the ask's answer (`POST /ask`; `api/ask.py:106`; E-AK1's recordings)

Served. Every 200 answer carries all ten fields, null (or `[]`) when they don't apply. The door draws `messages`,
`people` and `taps` in that order; at most one of `open`, `start` and `confirm` is set (so in every recording), and the
door acts on it.

```yaml
AskOut:
  messages: [{text: string}]        # what Sellton says, in the person's language; [] when the answer only opens
  people: [AskPerson] | null        # a list of people ("who replied this week?", cold leads); null otherwise (S222)
  taps: [AskTap]                    # in the engine's order; [] for none
  open: AskOpen | null              # where the door goes, with `say` when it is a play
  say: string | null                # with open.play_id only: the words the door sends that play once it is open
                                    # (POST /plays/{id}/input), as the person's
  start: string | null              # the words that start a new play: the door calls POST /plays {text: start}
  confirm: {start: string} | null   # asked first ("Start a play for ...?", S230): "Start this play" comes back to
                                    # /ask as words and its answer carries `start`
  keep_file: {doc_id: string, name: string} | null
                                    # the yes to "Keep it in your files?" after a document was read (S350): the file
                                    # the door keeps in Your links and files; null otherwise
  undo: {kind: never_write, path: string, until: string} | null
                                    # an answer that can be undone for a moment (S673): POST `path` before `until` (ISO)
  brief: AskBrief | null            # a calendar meeting's brief for the brief screen (S337); null otherwise

AskPerson:                          # S222
  contact_id: string
  name: string
  company: string | null
  play_id: string | null
  status: string                    # their label, as Conversations has them (meeting_requested, lead, ...); an
                                    # unknown one is drawn as nothing
  last: string | null               # what happened last, a key (emailed, replied, ...), never words
  last_at: string | null            # ISO
  line: string | null               # the words to show ("Emailed Thu 24 Sep."), in the person's language
  draft: {subject: string, body: string, play_id: string} | null   # a draft waiting for them

AskTap:
  kind: say | open                  # an unknown kind: not drawn
  text: string                      # the chip's words; a `say` sends them back to /ask as the person's words
  company_id: string                # open only: the company the chip opens (ask_company.py:143)

AskOpen:                            # exactly one key
  play_id: string                   # the play (with `say`: send it there)
  contact_id: string                # the person
  company_id: string                # the company
  review: drafts | replies          # Review all on that kind (S228)
  tab: today | crm_settings         # a screen of the door's; crm_settings new 1.5, not served yet (E-C1, behind
                                    # ENGINE_CRM_SYNC_ANSWER): the door's CRM settings, wherever it keeps them; an
                                    # unknown tab: the door opens nothing and shows `messages`

AskBrief:                           # S337; api/calendar_brief.py:491 (its code comment in ask.py is older)
  event_id: string
  play_id: string | null            # the play that has this meeting, if one does
  start: string                     # ISO
  end: string | null                # ISO
  at: string                        # the start in the person's clock ("14:30")
  company: string | null
  domain: string | null
  coming: [{name: string, email: string, domain: string}]   # "" when not known
  facts: [string]
  emails: [object]                  # the last three emails with them (to, on, subject)
  mailed: object | null             # who emailed them last, and when
  signals: [object]                 # their news (title, on, type)
  moved_from: string | null         # ISO: the meeting was moved from then
  spoken: [string]                  # drive mode's four lines at most
  talking_points: [object]          # S459
  asked: string | null              # what they asked for, in their words
  join_url: string | null
  recap: object | null              # S459: the recap draft inline, after the meeting
  recap_draft_id: string | null
  recap_play_id: string | null
  open_with: [object]               # S623: the opening lines, when no play has the meeting
                                    # The brief screen draws what it knows and ignores the rest: its inner shapes are
                                    # fixed when a second door reads them (the phone's screen is the only one today)
```

Errors and limits: section 2's codes of `POST /ask`. A line's `card` never reaches the door (E-AK1). Not recorded,
described here: the 500 and `brain_unavailable`; `Retry-After` on a 429.

## 4. Cards (by `card.kind`)

Existing: `company`, `person`, `draft`, `followup_draft`, `reply_draft`, `readback`, `signal`, `offer`, `wait`, `roles`, `connect_mailbox`, `add_card`, `raise_cap`, `reminder`, `missed`, `start`, `one_reminder`, `sent`. Each card's fields are the engine's today (`checked` with `line` and `sources_line` on the three draft cards; `photo_url`, `mobile`, `mobile_status` on a person; `event` on a signal; `employees`, `match_reason`, `logo` on a company).

**New 1.1, `list`:** `{kind: "list", list_id, name, count, running: bool, shown: int}`. The engine sends it in place of company cards when a play's companies exceed the door's cap (the phone's `MAX_COMPANIES_PER_PLAY`, 50; the web's none). The phone shows the count and the first ten; the web opens the list view with the chat as control. The question that follows (`Keep these?`) is the same.

**New 1.2, kinds the engine already writes** (GAP-1002 (2), found in lane E's recordings): `reply`, `add_link`, `called`, `cards`, `edit`, `skip_followup`, `attach`, `suggestion`. Until a door draws one, rule 5 applies (rendered as text). The phone's `angles` kind is **not** in 1.2: the engine keeps it off (`ANGLES`, B-1029) until a later version names it.

**New 1.2, card keys** (all optional; a door that doesn't draw one ignores it):

- `company`: `close: bool`, the company meets the ask only in part (its kind, where or size against the play's reading of the ask; S446), so "Drop the close matches" can drop it.
- `draft`, `followup_draft`, `reply_draft`: `fact: Fact | null`, the fact the draft is built on, as a span of its own body (S440).
- `draft`, `readback`: `left_out: [{name, why}]`, whom the draft queue left out and why (S440), in the person's language.

**New 1.3, `text`** (W1's G-W19; `plays/texting.py:304` to `:314`): a text or a WhatsApp the person taps to send
(S202); Sellton sends nothing, the person's own app does.

```yaml
text:   {kind: "text", contact_id, name, number: string, intl: string | null, words: string,
         sms_url: string, wa_url: string | null}
        # number: as kept; intl: the international number, digits only, null when it can't be made;
        # sms_url: "sms:<number>&body=<words>"; wa_url: "https://wa.me/<intl>?text=<words>", null without intl.
        # The door shows the words and two taps, Messages (sms_url) and WhatsApp (wa_url, left out when null)
```

```yaml
Fact:   {text, start: int, end: int, source: {kind, name, url: string | null, date: string | null}}
        # always literally in the body: body[start:end] == text; null when no fact is kept or its sentence was edited out
```

## 5. Rendering rules a door keeps

1. Alternatives in the engine's order; never add, drop or reorder; `say` as the words; others as `choice`.
   1.3: a `say` and a `one_reminder` send their `text` as the words (a `say` with `words` sends `words`); an
   `open_play` opens its play and sends nothing.
2. One open question at a time; its id on the answer.
3. `quiet` lines are shown, never spoken (voice doors).
4. `waiting` shows a wait state and polls with `after=` at `retry_after_seconds` (1.3: at 10 seconds when it is null); `looking` is a quiet header line.
5. A card's unknown `kind` renders as text, never crashes; a test in each door pins that every kind the engine writes is known.
6. `line` on an error is shown as the engine wrote it.

## 6. Table contracts (lane D keeps these in the architecture document, section 3)

The door never reads tables. The engine's stores are the contract between E and D: `engine_actions`, `engine_send_counters`, `play_messages` (exist); `play_members`, `person_events`, `member_settings`, `connections`, `signals`, `account_people`, `account_relations`, `play_templates`, `playbook_entries`, `play_steps`, `tool_log`, `engine_limits`, `engine_pacing`, `engine_workers`, `chat_lines`, `feedback`, `workspace_switch` (migration steps 0 to 5). Each lands with a contract test in the pg suite before the engine reads it.

**New 1.5, the engine's rows in `tasks`** (decision 77, 552; behind `ENGINE_TASKS_ROWS`, off). The web reads `tasks`
too, so the engine's rows keep every web workflow off (read against the web's `stage` `a96d8a54`):
- `task_type` NULL. The column is an enum whose every value has a web path (`manual_outreach` sends on approve,
  `crm_task` goes to the CRM outbox, `review_draft` and `meeting` have CHECKs, `call` its own handler); with NULL,
  `PATCH /api/tasks/[id]` is a plain update, and the old Tasks list, its stats and the dashboard queue leave the row out.
- No `metadata.channel` (`linkedin` alone takes the web's LinkedIn decline path); the engine's own fields under
  `metadata.engine`.
- `source_kind`, `source_id` set (552: `play_reply`, `chat_task`, ...); `proposed`, `prepared_kind`, `prepared_id`,
  `snoozed_until` as `Task` says.
- `assigned_to_user_id` the owner's Clerk id; `created_by_user_id` the same, or `engine` when no person asked.
- No `deal_id` until deals (it is what the CRM push keys on).
- `status` within the enum: `open` pending, `snoozed` pending with `snoozed_until`, `done` completed, `dismissed`
  cancelled.

## 7. Versions

| Version | Date | Change |
|---|---|---|
| 1.0 | 2026-10-24 | today's `PlayReply` and routes fixed as the contract |
| 1.1 | with migration step 6 | `list` card and alternative; `people[]` and `files[]` on input; language from settings; `/cards` folded into `input` |
| 1.2 | 2026-11-16 (D1-4) | what the engine serves at `e64fea74`, fixed: the `PlayReply` fields `event`, `understood`, `delete`, `undo`, `signals`, `target_count`, `stopped_because`, `stopped_at`, `settings`; `refs.decided`; the card kinds `reply`, `add_link`, `called`, `cards`, `edit`, `skip_followup`, `attach`, `suggestion`; the card keys `close`, `fact`, `left_out`; `PATCH /plays/{id}/settings`; the play's `Stats` with `conversion.replies_by_kind`; `/plays/overview`, `/stats`; the onboarding routes and the sample; the mailbox routes; `/conversations` as built. All additive |
| 1.3 | 2026-12-04 (D1-11) | read against `5db7c96`: the settings' shapes and routes (`Settings`, `SettingsIn`, `AwayIn`, `Learned`; `PUT`/`DELETE /settings/away`, `GET`/`DELETE /settings/learned`) and their codes; `limits` in `Settings` and the 422 `until_too_far` (not served yet, lane E); `too_large` as the 413 (`too_big` accepted to major 2); the codes `plays_unavailable`, `too_late`; a `say` sends its `text` (`words` accepted to major 2); the alternatives `one_reminder`, `open_play`; the `text` card; `status` without `done` (accepted to major 2); a POST's `after` and lines; `retry_after_seconds: null` at 10 seconds; the wait kind `grow`; the headers in and out; `retry_after_seconds` 30 and `Retry-After` on `database_unavailable` (not served yet, E-R2b); `/next`, its actions, `/dashboard` and the `Next`, `Task`, `TaskAction`, `Dashboard`, `Tile` shapes (not served yet, E-T1). All additive; 2026-12-14: the list view's routes, shapes and codes, read against `b2c42294` (section 3.7) |
| 1.4 | 2026-12-14 (D1; E-PH6b, GAP-1068 (3)) | read against `b2c42294`, not served yet (lane E): `hours` on `Settings` and `PUT /settings/hours` with `Hours`, `HoursIn` and their codes, behind `ENGINE_OWN_HOURS`; `Today.status` fixed as served, with `action: resume_sending`; `POST /today/dismiss` with `DismissIn`, `Dismissed`; S830's billing pause proposed (section 8). All additive |
| 1.5 | 2026-12-21 (D1-29; draft) | read against `5496266`: `AskOut` and its shapes and codes fixed as served (section 3.9); `open.tab: crm_settings` (not served yet, E-C1); Next: `bulk` `dismiss`, `TaskAction.kind: unavailable` with `line`, the reminder and set rules, `owner.initials` may be `""`, dashboard counts left out until they exist (section 3.6); the engine's rows in `tasks` (section 6). All additive |
| 1.6 | wave 2 (D1-22) | was "1.5" until 2026-12-21, "1.4" until 2026-12-14, "1.3" until 2026-12-04: the interpretation card's chips, the autonomy scope (with "yours to send" as the fourth sending answer, and the draft's "yours to send" state on the play), the per-member language field, the interviewer card, the takeover question kind, the batch digest line (spec 7.6.10) |
| 1.7 | wave 3 (D1-26) | was "1.6" until 2026-12-21, "1.5" until 2026-12-14, "1.4" until 2026-12-04: the LinkedIn cards, the network list card, the extension's shapes |

## 8. Still proposed (planning session 2026-10-26; status 2026-12-14)

Section 8 of 1.2 proposed `/next`, `/dashboard`, `/conversations` and the `Task`, `Tile`, `Thread` shapes. `/conversations`
was fixed in 1.2 with the engine's own shape (section 3.4), which replaced `Thread`; `/next`, its actions and the
dashboard's rows 1 and 2 are fixed in 1.3 (section 3.6), whose shapes replace the ones proposed here. What is left,
for a later version, with E and W:

| Method, path | Takes | Returns | Note |
|---|---|---|---|
| `GET /next?view=team` | | `Next` | the team's tasks, admin only (stage 5) |
| `POST /next/{id}/assign`; `assign` in `POST /next/bulk` | `{user_id}` | `Task` | admin, or the owner handing over (stage 5) |
| `GET /dashboard?period=&rep=&pipeline=&play=` with `pipeline`, `week`, `plays`, `team`, `network` | | `Dashboard` | rows 3 and 4 of A13 (stage 3); `/plays/overview` and `/stats` serve the week and the plays meanwhile |
| `GET /conversations?filter=unmatched`, `POST /conversations/{thread_id}/match` | `{person_id}` | `ConversationThread` | an unmatched reply placed by the person (W2-5's unmatched filter) |

**Proposed at 1.4: S830, the billing pause** (GAP-1066 (3); the phone's S830 at `573d8f3e`, B-644). When Sellton's
billing pauses a workspace (its start grant used up and no card, or a payment failed), everything that costs and every
send stops; data and waiting jobs are kept. Not served until Modal answers `GET /billing/mobile/state` (the phone's Z1)
and the resend (Z4) under D1-14; lane E ports it then, behind its own switch (the phone's `BILLING_GATE`). No line here
carries a price, a link or "add a card" (Apple's rule 3.1.3(f)).

| Method, path | Takes | Returns | Note |
|---|---|---|---|
| `GET /me` | | `MeOut` with `billing: {state: active \| paused, email: string \| null, since: string \| null, line: string \| null}` | `email` and `line` only while paused; read once a minute, the last known state when Modal can't be read |
| a costly write while paused | | 402 `{detail: "workspace_paused", line, billing}` | the phone's costly routes: `/ask`, `/plays` and a play's input, cards and attachments, the onboarding writes, the voice, a signal's act, a mail read's consent, chase and style; a door never retries it |
| `GET /today` while paused | | `status: {line, kind: blocked, action: billing_resend}` | before every other line |
| `POST /billing/resend` | | `{sent: true, line}` | Sellton emails the billing details again; 429 `resend_wait` with `Retry-After` within the hour; 503 `billing_unavailable` (uses no hour); 409 `no_active_org` |

The phone's `open` and `not_open_line` on `/me` (403 `not_open`, production only since S836) are not proposed: the
engine's own gate is `workspace_switch` (443).

## 9. Open points (2026-11-16, lane D)

1. **A kindless alternative** (GAP-1002 (3)): the reply's `offer` question carries one alternative `{"email_id": ...}`
   with neither `kind` nor `text`, against section 3. Either the engine gives it a kind and text, or the contract
   names it. Asked of lane E; until then a door skips an alternative with no `text` rather than draw an empty chip.
   Found again at 1.3: "the other Anna" question puts one `{contact_id}` alternative per person before its Yes and No
   (`plays/hold.py:78`); the same rule applies.
2. **Routes that differ from section 2** (found at 1.2): the engine renames with `PATCH /plays/{id}` `{name}`, not
   `POST /plays/{id}/rename`; `POST /plays/{id}/cards` is still its own route (1.1 folds it into `input` with step 6);
   and it serves `POST /plays/{id}/restore`, `/discard`, `/attachments` and `POST /people/{contact_id}/chat`, which no
   version names yet. Not changed in 1.2: which side moves is for E and W.
3. **Ten 1.0 card kinds have no recording** (GAP-1002 (4)): `offer`, `wait`, `roles`, `add_card`, `raise_cap`,
   `reminder`, `missed`, `start`, `one_reminder`, `sent`. They stay in the contract; lane Q's journeys should reach them.
