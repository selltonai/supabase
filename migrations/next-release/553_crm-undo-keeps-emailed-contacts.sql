-- ============================================================
-- Migration: 553_crm-undo-keeps-emailed-contacts (stage: next-release/553)
-- Date:      2026-12-14
-- Status:    Lane D1 (card D1-28, GAP-1062; lane E's ASK of 2026-12-10 20:00).
-- Purpose:   An import's undo keeps a person somebody was emailed from. crm_undo_delete (521's body) deletes an
--            imported contact nothing uses; campaign_emails.contact_id is ON DELETE CASCADE, and the engine's send log
--            reuses the web's contact for an address (sellton-new-engine service/app/core/db.py, _contact) without a
--            campaign_contacts row. So an undo within its 7 days deleted the person and, by the cascade, the engine's
--            sent rows: the thread a follow-up is written from, "they replied, stop the follow-ups", a play's numbers.
--            One more keep condition in the `person` branch: a row in campaign_emails for the contact. It keeps any
--            contact emailed by the web or the engine; an email sent is a use, as a note is.
--            Everything else is 521's body, unchanged. Companies and deals: unchanged (campaign_emails has no company
--            or deal key).
-- Cost:      one probe of idx_campaign_emails_contact_id per contact the undo looks at.
-- Projects:  selltonai-modal and selltonai call the undo through crm_undo_import; their calls and answers are
--            unchanged, an emailed person is now counted in `kept`. sellton-new-engine: its sent rows survive an undo.
-- Contract:  no shape changes; the function's signature, grants and SECURITY DEFINER stay.
-- Rollback:  rollback/553_crm-undo-keeps-emailed-contacts.rollback.sql (521's body again).
-- ============================================================
SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.crm_undo_delete(p_import public.crm_imports, p_object text, p_ids uuid[])
RETURNS uuid[]
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_table text := CASE p_object WHEN 'deal' THEN 'deals' WHEN 'person' THEN 'contacts' ELSE 'companies' END;
  v_task text := CASE p_object WHEN 'deal' THEN 'deal_id' WHEN 'person' THEN 'contact_id' ELSE 'company_id' END;
  v_lookup text := CASE WHEN p_object IN ('deal', 'person') THEN '' ELSE
      'OR EXISTS (SELECT 1 FROM public.company_work_queue q
                   WHERE q.company_id = r.id AND q.kind = ''details'' AND q.source = ''crm_import''
                     AND q.company_after = r.updated_at AND q.company_before <= mine.since)' END;
  v_uses text := CASE p_object
    WHEN 'deal' THEN
      'AND NOT EXISTS (SELECT 1 FROM public.deal_activities n WHERE n.deal_id = r.id AND n.activity_type = ''note'' AND n.actor = ''user'')
       AND NOT EXISTS (SELECT 1 FROM public.crm_import_repeats p JOIN public.crm_imports i ON i.id = p.import_id
                        WHERE p.deal_id = r.id AND i.run_id IS DISTINCT FROM $5 AND i.status NOT IN (''undoing'', ''undone'')
                          -- 519: the same bytes again say nothing new of the deal
                          AND (i.file_sha256 IS NULL OR i.file_sha256 IS DISTINCT FROM $7))'
    WHEN 'person' THEN
      'AND NOT EXISTS (SELECT 1 FROM public.campaign_contacts cc WHERE cc.contact_id = r.id)
       AND NOT EXISTS (SELECT 1 FROM public.deal_people dp WHERE dp.contact_id = r.id)
       AND NOT EXISTS (SELECT 1 FROM public.deals d WHERE d.primary_contact_id = r.id)
       AND NOT EXISTS (SELECT 1 FROM public.contact_notes n WHERE n.contact_id = r.id)
       AND NOT EXISTS (SELECT 1 FROM public.contact_activities n WHERE n.contact_id = r.id AND n.activity_type = ''note''
                         AND COALESCE(n.user_id, ''system'') NOT IN ('''', ''system''))
       -- 553 (D1-28, GAP-1062): an email sent to the person is a use; campaign_emails cascades from contacts
       AND NOT EXISTS (SELECT 1 FROM public.campaign_emails ce WHERE ce.contact_id = r.id)'
    ELSE
      'AND NOT EXISTS (SELECT 1 FROM public.deals d WHERE d.company_id = r.id)
       AND NOT EXISTS (SELECT 1 FROM public.company_contacts cc WHERE cc.company_id = r.id)
       AND NOT EXISTS (SELECT 1 FROM public.campaign_companies cc WHERE cc.company_id = r.id)
       AND NOT EXISTS (SELECT 1 FROM public.company_activities n WHERE n.company_id = r.id AND n.activity_type = ''note_added''
                         AND COALESCE(n.created_by_user_id, ''system'') NOT IN ('''', ''system''))' END;
  v_gone uuid[];
BEGIN
  IF COALESCE(CARDINALITY(p_ids), 0) = 0 THEN
    RETURN '{}';
  END IF;
  EXECUTE FORMAT('
    WITH mine AS (
      SELECT e.sellton_id, MIN(public.crm_import_part_end($1, $2, e.created_at)) AS since FROM public.crm_external_ids e
       WHERE e.organization_id = $3 AND e.object = $4 AND e.created_run_id = $5 AND e.sellton_id = ANY ($6) GROUP BY e.sellton_id
    ), gone AS (
      DELETE FROM public.%I r USING mine
       WHERE r.id = mine.sellton_id AND r.id = ANY ($6) AND r.organization_id = $3 AND (r.updated_at <= mine.since %s)
         AND NOT EXISTS (
           SELECT 1 FROM public.crm_external_ids x
            WHERE x.organization_id = $3 AND x.object = $4 AND x.sellton_id = r.id AND x.tombstoned_at IS NULL
              AND x.created_run_id IS DISTINCT FROM $5
              -- a second row of this file for the same record has its own link, without a mark
              AND NOT EXISTS (SELECT 1 FROM public.crm_sync_records s WHERE s.connection_id = x.connection_id AND s.object = x.object
                                AND s.remote_id = x.remote_id AND s.run_id = $5))
         AND NOT EXISTS (SELECT 1 FROM public.tasks t WHERE t.%I = r.id
                           AND t.status::text IN (''pending'', ''in_progress'', ''scheduled'', ''in_review''))
         %s
      RETURNING r.id)
    SELECT ARRAY_AGG(id) FROM gone', v_table, v_lookup, v_task, v_uses)
    INTO v_gone USING p_import.restarts, p_import.finished_at, p_import.organization_id, p_object, p_import.run_id, p_ids,
          p_import.file_sha256;
  RETURN COALESCE(v_gone, '{}');
END;
$$;

REVOKE ALL ON FUNCTION public.crm_undo_delete(public.crm_imports, text, uuid[]) FROM PUBLIC, anon, authenticated;
