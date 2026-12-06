-- ============================================================
-- Migration: 476_crm-deal-health-writes
-- Date:      2026-12-02
-- Purpose:   CRM build, the SQL writes of four of 460's health columns, read by 468's crm_deal_health and 470's
--            reports (A to Z plan C32; contract 6.3; lane M's M-10 builds on it). Before this nothing wrote
--            last_inbound_at, last_outbound_at, people_engaged or last_reply_sentiment, so crm_deal_health counted
--            every deal from its created_at and every deal older than 30 days read at risk.
--              1. 349's AFTER INSERT trigger function on deal_activities, bump_crm_deal_last_activity, now also
--                 writes the health columns, in the same one UPDATE of the deal (one deal write per activity, not
--                 two):
--                   inbound  (email_in, linkedin_in, crm_email_in): last_inbound_at moves forward to the activity's
--                            created_at; last_reply_sentiment = the lower-case metadata.sentiment of the newest
--                            inbound activity (NULL when that one carries none); people_engaged = the count of
--                            distinct contact_id of the deal's inbound activities.
--                   outbound (email_out, linkedin_out, crm_email_out, owner_email): last_outbound_at moves forward.
--                 The key is metadata.sentiment: Modal's reply handlers write it (webhook_router.py email_in,
--                 reply_handler_service.py _record_inbound_deal_touch for {channel}_in), and on stage 2026-12-02
--                 29 of 29 email_in and 60 of 60 linkedin_in rows carry it (values POSITIVE, VERY_POSITIVE,
--                 NEUTRAL, NEGATIVE; 468 reads them lower case). reply_no (457) is not inbound here: it is a note
--                 the projection writes beside the reply's own email_in or linkedin_in row.
--                 crm_email_in, crm_email_out and owner_email are listed now so 484 (lane I) needs no change here.
--              2. A bumping activity (bumps_last_activity) still moves updated_at, as 349 always did (it counts as a
--                 touch, also for I-12's undo). A non-bumping inbound or outbound row keeps updated_at with 461's
--                 app.crm_keep_updated_at, set for the one UPDATE and put back to its earlier value after it.
--              3. A failure of the health write never blocks the activity insert: it is caught, logged as a
--                 WARNING, and 349's own last_activity_at write runs as before (a failure of that one still fails
--                 the insert, unchanged from 349).
--              4. A one-off backfill of every deal with an inbound or outbound activity, with the same switch, so no
--                 deal's updated_at moves; only deals whose values change are written.
--            overdue_tasks stays Modal's (M-7 cron).
-- Projects:  selltonai-database/supabase (owner). Writers: every insert into deal_activities (Modal's
--            record_crm_deal_activity_for_contact callers, 457's projection, lane I's 484). Readers: 468, 470, M-10.
-- Contract:  Additive in behaviour: no column, no index, no type; one trigger function body replaced (same name,
--            same trigger), one data backfill of 460's columns.
-- Depends:   349 (the trigger), 460 (the columns), 461 (prepare_crm_deal_update and app.crm_keep_updated_at).
-- Rollback:  rollback/476_crm-deal-health-writes.rollback.sql (349's body; the backfilled values stay).
-- ============================================================

SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.bump_crm_deal_last_activity()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  -- 476: the health columns of 460, written in the same UPDATE as 349's last_activity_at.
  v_in BOOLEAN := NEW.activity_type IN ('email_in', 'linkedin_in', 'crm_email_in');
  v_out BOOLEAN := NEW.activity_type IN ('email_out', 'linkedin_out', 'crm_email_out', 'owner_email');
  v_sentiment TEXT;
  v_people INTEGER;
  v_keep TEXT;
  v_done BOOLEAN := FALSE;
BEGIN
  IF v_in OR v_out THEN
    BEGIN
      IF v_in THEN
        v_sentiment := LOWER(NULLIF(BTRIM(NEW.metadata->>'sentiment'), ''));
        SELECT COUNT(DISTINCT a.contact_id)::INTEGER INTO v_people
        FROM public.deal_activities a
        WHERE a.deal_id = NEW.deal_id
          AND a.activity_type IN ('email_in', 'linkedin_in', 'crm_email_in');
      END IF;

      IF NOT NEW.bumps_last_activity THEN
        v_keep := current_setting('app.crm_keep_updated_at', TRUE);
        PERFORM set_config('app.crm_keep_updated_at', 'on', TRUE);
      END IF;

      UPDATE public.deals
      SET last_activity_at = CASE WHEN NEW.bumps_last_activity
                                  THEN GREATEST(last_activity_at, NEW.created_at) ELSE last_activity_at END,
          last_inbound_at = CASE WHEN v_in THEN GREATEST(last_inbound_at, NEW.created_at) ELSE last_inbound_at END,
          last_reply_sentiment = CASE WHEN v_in AND NEW.created_at >= COALESCE(last_inbound_at, '-infinity'::TIMESTAMPTZ)
                                      THEN v_sentiment ELSE last_reply_sentiment END,
          people_engaged = CASE WHEN v_in THEN COALESCE(v_people, people_engaged) ELSE people_engaged END,
          last_outbound_at = CASE WHEN v_out THEN GREATEST(last_outbound_at, NEW.created_at) ELSE last_outbound_at END
      WHERE id = NEW.deal_id
        AND organization_id = NEW.organization_id;

      IF NOT NEW.bumps_last_activity THEN
        PERFORM set_config('app.crm_keep_updated_at', COALESCE(v_keep, ''), TRUE);
      END IF;
      v_done := TRUE;
    EXCEPTION WHEN OTHERS THEN
      -- The subtransaction is rolled back (the switch too); the activity insert goes on.
      RAISE WARNING 'crm deal health write failed for deal % activity %: % %', NEW.deal_id, NEW.id, SQLSTATE, SQLERRM;
    END;
  END IF;

  -- 349's write, unchanged; also the fallback when the health write above failed.
  IF NOT v_done AND NEW.bumps_last_activity THEN
    UPDATE public.deals
    SET last_activity_at = GREATEST(last_activity_at, NEW.created_at)
    WHERE id = NEW.deal_id
      AND organization_id = NEW.organization_id;
  END IF;

  RETURN NEW;
END;
$$;

COMMENT ON FUNCTION public.bump_crm_deal_last_activity() IS
  '349 last_activity_at bump; 476 also writes last_inbound_at, last_reply_sentiment (metadata.sentiment, lower case), '
  'people_engaged and last_outbound_at in the same UPDATE. A non-bumping row keeps updated_at (461 switch). '
  'A failed health write is a WARNING and never blocks the insert.';

-- 390 revoked PUBLIC execute on this internal function; CREATE OR REPLACE keeps that grant state.
REVOKE ALL ON FUNCTION public.bump_crm_deal_last_activity() FROM PUBLIC, anon, authenticated;

-- One-off backfill (476): every deal with an inbound or outbound activity, updated_at kept.
DO $$
DECLARE
  v_rows INTEGER;
BEGIN
  PERFORM set_config('app.crm_keep_updated_at', 'on', TRUE);

  WITH inb AS (
    SELECT a.deal_id, MAX(a.created_at) AS last_in, COUNT(DISTINCT a.contact_id)::INTEGER AS people
    FROM public.deal_activities a
    WHERE a.activity_type IN ('email_in', 'linkedin_in', 'crm_email_in')
    GROUP BY a.deal_id
  ), newest AS (
    SELECT DISTINCT ON (a.deal_id) a.deal_id, LOWER(NULLIF(BTRIM(a.metadata->>'sentiment'), '')) AS sentiment
    FROM public.deal_activities a
    WHERE a.activity_type IN ('email_in', 'linkedin_in', 'crm_email_in')
    ORDER BY a.deal_id, a.created_at DESC, a.id DESC
  ), outb AS (
    SELECT a.deal_id, MAX(a.created_at) AS last_out
    FROM public.deal_activities a
    WHERE a.activity_type IN ('email_out', 'linkedin_out', 'crm_email_out', 'owner_email')
    GROUP BY a.deal_id
  ), src AS (
    SELECT COALESCE(i.deal_id, o.deal_id) AS deal_id, i.last_in, i.people, n.sentiment, o.last_out
    FROM inb i
    JOIN newest n ON n.deal_id = i.deal_id
    FULL JOIN outb o ON o.deal_id = i.deal_id
  )
  UPDATE public.deals d
  SET last_inbound_at = GREATEST(d.last_inbound_at, s.last_in),
      last_reply_sentiment = CASE WHEN s.last_in IS NOT NULL AND s.last_in >= COALESCE(d.last_inbound_at, '-infinity'::TIMESTAMPTZ)
                                  THEN s.sentiment ELSE d.last_reply_sentiment END,
      people_engaged = COALESCE(s.people, d.people_engaged),
      last_outbound_at = GREATEST(d.last_outbound_at, s.last_out)
  FROM src s
  WHERE d.id = s.deal_id
    AND (d.last_inbound_at IS DISTINCT FROM GREATEST(d.last_inbound_at, s.last_in)
         OR d.last_outbound_at IS DISTINCT FROM GREATEST(d.last_outbound_at, s.last_out)
         OR d.people_engaged IS DISTINCT FROM COALESCE(s.people, d.people_engaged)
         OR (s.last_in IS NOT NULL AND s.last_in >= COALESCE(d.last_inbound_at, '-infinity'::TIMESTAMPTZ)
             AND d.last_reply_sentiment IS DISTINCT FROM s.sentiment));
  GET DIAGNOSTICS v_rows = ROW_COUNT;

  PERFORM set_config('app.crm_keep_updated_at', '', TRUE);
  RAISE NOTICE '476 health backfill: % deals written', v_rows;
END $$;
