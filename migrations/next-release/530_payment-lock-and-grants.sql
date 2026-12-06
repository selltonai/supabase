-- ============================================================
-- Migration: 530_payment-lock-and-grants (stage: next-release/530; renumber at promotion if 530 is taken)
-- Date:      2026-12-03
-- Ticket:    KAN-borce28 (plan: locked workspaces and the single Grant, Borce 3 Dec 2026)
-- Purpose:   A new workspace is locked until it is paid for, redeems a code or is given a grant by staff. One Grant:
--            an amount and an end date, usage only, never invoiced; at its end the workspace locks until a card is
--            added (or a new code), unless a card is on file, which then is billed from there.
--            1. organization.payment_lock: why a workspace may not work. A running work-access override
--               (work_access_mode 'force_allow', not expired) beats the lock, so a grant is an override over an ARMED
--               lock: when the override's time passes the lock holds by itself, with no job needed.
--            2. A trigger locks new sign-ups, behind billing_settings 'lock_new_workspaces' (0 or missing: off).
--            3. A trigger keeps browsers (anon, authenticated) from changing the columns that decide access.
--            4. start_workspace_grant / extend_workspace_grant / end_workspace_grant, payment_lock_card_added,
--               lock_unpaid_workspace, activate_with_discount_code: each one transaction under the workspace's row lock.
--            5. package_codes gets a kind: package (as before), grant (amount and days) or card_only (no amount).
--               redeem_package_code opens at once, with no approval. activate_package_checkout also clears the lock and
--               what an ended budget left behind.
-- Projects:  selltonai-database/supabase (owner). selltonai (redeem, checkout, free-activate, the gate), selltonai-modal
--            (the gate, card added), backoffice (grants, codes, locks, the 15-minute job). The mobile service
--            reads nothing here: the lock closes the web (Billing and Market contacts stay), not the phone app.
-- Contract:  Additive columns; three functions replaced with the same names and arguments. redeem_package_code no
--            longer returns recommendation_id for new redemptions (it returns kind and allowance_id).
--            With lock_new_workspaces off nothing locks by itself and every existing row reads as before
--            (payment_lock NULL).
-- Depends:   422, 427, 428, 446, 453, 454; organization.work_access_* (324), dispatch_suspended* (302),
--            signup_source (379), billing_cohort (446), fees_paused_at; billing_settings.
-- Rollback:  rollback/530_payment-lock-and-grants.rollback.sql
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- 1. Columns --------------------------------------------------------------------------------------------

ALTER TABLE public.organization
  ADD COLUMN IF NOT EXISTS payment_lock text
    CONSTRAINT organization_payment_lock_check
      CHECK (payment_lock IS NULL OR payment_lock IN ('not_paid', 'grant_ended', 'card_required')),
  ADD COLUMN IF NOT EXISTS payment_locked_at timestamptz,
  ADD COLUMN IF NOT EXISTS payment_lock_by text;

COMMENT ON COLUMN public.organization.payment_lock IS
  '530: why the workspace may not work, or NULL. not_paid: never paid, opens by a package by card, a code or a grant (adding only a card does not). grant_ended: opens by adding a card or a new code. card_required: activated without paying here, opens by adding a card. A running work_access_mode force_allow beats it, so while a grant runs the lock is armed underneath.';

ALTER TABLE public.package_codes
  ADD COLUMN IF NOT EXISTS kind text NOT NULL DEFAULT 'package'
    CONSTRAINT package_codes_kind_check CHECK (kind IN ('package', 'grant', 'card_only')),
  ADD COLUMN IF NOT EXISTS allowance_id uuid;

ALTER TABLE public.package_codes ALTER COLUMN invoice_ref DROP NOT NULL;
ALTER TABLE public.package_codes DROP CONSTRAINT IF EXISTS package_codes_terms_check;
ALTER TABLE public.package_codes ADD CONSTRAINT package_codes_terms_check CHECK (
  CASE kind
    WHEN 'package' THEN invoice_ref IS NOT NULL
                        AND (package_id IS NOT NULL OR (grant_usd IS NOT NULL AND validity_days IS NOT NULL))
    WHEN 'grant' THEN package_id IS NULL AND grant_usd IS NOT NULL AND validity_days IS NOT NULL
    ELSE package_id IS NULL AND grant_usd IS NULL AND validity_days IS NULL
  END
);

COMMENT ON COLUMN public.package_codes.kind IS
  '530: package (a deal paid by invoice, as 453), grant (grant_usd for validity_days, usage only, no fees) or card_only (activates; the workspace opens when a card is added).';
COMMENT ON COLUMN public.package_codes.allowance_id IS
  '530: the workspace_allowances row the redemption started; no key, the row may be deleted.';

-- 2. New sign-ups are locked ----------------------------------------------------------------------------
-- Only real sign-ups: a Clerk workspace id. Workspaces that tests and jobs insert by hand keep working.

CREATE OR REPLACE FUNCTION public.lock_new_workspace()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.payment_lock IS NULL
     AND NEW.id ~ '^org_[0-9A-Za-z]{20,}$'
     AND NEW.activation_paid_at IS NULL
     AND coalesce((SELECT value FROM public.billing_settings WHERE key = 'lock_new_workspaces'), 0) >= 1 THEN
    NEW.payment_lock := 'not_paid';
    NEW.payment_locked_at := now();
    NEW.payment_lock_by := 'system:signup';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS organization_lock_new_workspace ON public.organization;
CREATE TRIGGER organization_lock_new_workspace
  BEFORE INSERT ON public.organization
  FOR EACH ROW EXECUTE FUNCTION public.lock_new_workspace();

-- 3. Browsers never decide access -----------------------------------------------------------------------
-- The table is readable and writable by the API roles, so the columns that decide who may work are guarded here.
-- SECURITY INVOKER on purpose: current_user is the API role, and the service role, the owner and the functions
-- below (SECURITY DEFINER) pass.

CREATE OR REPLACE FUNCTION public.guard_workspace_access_columns()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF current_user NOT IN ('anon', 'authenticated') THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'INSERT' THEN
    IF NEW.activation_paid_at IS NOT NULL OR NEW.work_access_mode IS DISTINCT FROM 'auto'
       OR NEW.work_access_reason IS NOT NULL OR NEW.work_access_until IS NOT NULL
       OR NEW.dispatch_suspended IS TRUE OR NEW.dispatch_suspended_reason IS NOT NULL
       OR NEW.signup_source IS NOT NULL OR NEW.billing_cohort IS NOT NULL
       OR NEW.billing_cycle_anchor IS NOT NULL OR NEW.fees_paused_at IS NOT NULL THEN
      RAISE EXCEPTION 'workspace access is set by Sellton only' USING ERRCODE = '42501';
    END IF;
    -- The lock itself is set after this trigger (lock_new_workspace runs later by name); a browser cannot pick one.
    NEW.payment_lock := NULL;
    NEW.payment_locked_at := NULL;
    NEW.payment_lock_by := NULL;
    RETURN NEW;
  END IF;
  IF NEW.signup_source IS DISTINCT FROM OLD.signup_source
     OR NEW.payment_lock IS DISTINCT FROM OLD.payment_lock
     OR NEW.payment_locked_at IS DISTINCT FROM OLD.payment_locked_at
     OR NEW.payment_lock_by IS DISTINCT FROM OLD.payment_lock_by
     OR NEW.activation_paid_at IS DISTINCT FROM OLD.activation_paid_at
     OR NEW.work_access_mode IS DISTINCT FROM OLD.work_access_mode
     OR NEW.work_access_reason IS DISTINCT FROM OLD.work_access_reason
     OR NEW.work_access_until IS DISTINCT FROM OLD.work_access_until
     OR NEW.dispatch_suspended IS DISTINCT FROM OLD.dispatch_suspended
     OR NEW.dispatch_suspended_reason IS DISTINCT FROM OLD.dispatch_suspended_reason
     OR NEW.billing_cohort IS DISTINCT FROM OLD.billing_cohort
     OR NEW.billing_cycle_anchor IS DISTINCT FROM OLD.billing_cycle_anchor
     OR NEW.fees_paused_at IS DISTINCT FROM OLD.fees_paused_at THEN
    RAISE EXCEPTION 'workspace access is set by Sellton only' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS organization_guard_access_columns ON public.organization;
CREATE TRIGGER organization_guard_access_columns
  BEFORE INSERT OR UPDATE ON public.organization
  FOR EACH ROW EXECUTE FUNCTION public.guard_workspace_access_columns();

-- The old codes and the activation records: read and written by the servers only.
REVOKE ALL ON TABLE public.discount_codes, public.activation_fees FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.discount_codes, public.activation_fees TO service_role;
DO $$
BEGIN
  IF to_regclass('public.discount_code_redemptions') IS NOT NULL THEN
    REVOKE ALL ON TABLE public.discount_code_redemptions FROM PUBLIC, anon, authenticated;
    GRANT ALL ON TABLE public.discount_code_redemptions TO service_role;
  END IF;
END $$;

-- 4. Helpers --------------------------------------------------------------------------------------------

-- A card as Modal's _has_card_on_file counts it.
CREATE OR REPLACE FUNCTION public.workspace_card_on_file(p_org_id text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.billing_customers
     WHERE organization_id = p_org_id
       AND (coalesce(stripe_payment_method_id, '') <> '' OR coalesce(card_last4, '') <> '' OR coalesce(card_brand, '') <> '')
  );
$$;

-- Archived as the backoffice reads it: deleted, the 'archived' dispatch reason, or an open deletion request.
CREATE OR REPLACE FUNCTION public.workspace_is_archived(p_org_id text)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE v_flag boolean := false;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.organization
                  WHERE id = p_org_id AND NOT coalesce(deleted, false)
                    AND dispatch_suspended_reason IS DISTINCT FROM 'archived') THEN
    RETURN true;
  END IF;
  IF to_regclass('public.workspace_deletions') IS NOT NULL THEN
    EXECUTE 'SELECT EXISTS (SELECT 1 FROM public.workspace_deletions
                             WHERE organization_id = $1 AND status NOT IN (''cancelled'', ''reversed''))'
      INTO v_flag USING p_org_id;
  END IF;
  RETURN v_flag;
END;
$$;

-- A workspace that signed up in the phone app is phone-only on the web until it opens with a package, a code or a
-- Grant (its web pages: Billing and Market contacts). Opening gives the person who did it a full web seat; with no
-- person (a Grant by hand) everyone whose seat nobody decided by hand.
CREATE OR REPLACE FUNCTION public.open_web_seats(p_org_id text, p_user_id text, p_actor text)
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
  UPDATE public.org_seats s
     SET seat_kind = 'web', seat_kind_changed_at = now(), seat_kind_changed_by = left(coalesce(p_actor, 'system'), 320)
    FROM public.organization o
   WHERE o.id = p_org_id AND o.signup_source = 'mobile' AND s.organization_id = p_org_id
     AND s.seat_kind_changed_at IS NULL
     AND (nullif(btrim(coalesce(p_user_id, '')), '') IS NULL OR s.clerk_user_id = p_user_id);
$$;

-- A Grant whose date has passed is over, whether or not the 15-minute job has closed its row yet. Called with the
-- workspace's row locked.
CREATE OR REPLACE FUNCTION public.close_past_workspace_grant(p_org_id text, p_actor text)
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
  UPDATE public.workspace_allowances
     SET status = 'expired', ended_by = left(coalesce(p_actor, 'system'), 320), ended_at = expires_at,
         last_alert_percent = 100, claimed_at = NULL
   WHERE organization_id = p_org_id AND status = 'active' AND starts_with(reason, 'Grant: ') AND expires_at <= now();
$$;

-- 5. Grants ---------------------------------------------------------------------------------------------

-- The single Grant. p_by_staff: given by hand, so a manual "allowed" override is replaced (a code never replaces
-- one). Statuses: started | already_done | unknown_organization | archived | invalid_request | paying |
-- payment_failed | blocked_by_admin | already_open | grant_running.
CREATE OR REPLACE FUNCTION public.start_workspace_grant(
  p_org_id text,
  p_amount_usd numeric,
  p_days integer,
  p_reason text,
  p_actor text,
  p_dedupe_key text,
  p_by_staff boolean DEFAULT false,
  p_recommendation_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_now timestamptz := now();
  v_org public.organization%ROWTYPE;
  v_customer public.billing_customers%ROWTYPE;
  v_active public.workspace_allowances%ROWTYPE;
  v_existing public.workspace_allowances%ROWTYPE;
  v_card boolean;
  v_override boolean;
  v_until timestamptz;
  v_id uuid;
  v_actor text := left(coalesce(nullif(btrim(p_actor), ''), 'system'), 320);
BEGIN
  IF p_org_id IS NULL OR p_amount_usd IS NULL OR p_amount_usd <= 0 OR p_amount_usd > 1000000
     OR p_days IS NULL OR p_days < 1 OR p_days > 3650 OR nullif(btrim(coalesce(p_reason, '')), '') IS NULL THEN
    RETURN jsonb_build_object('status', 'invalid_request');
  END IF;
  SELECT * INTO v_org FROM public.organization WHERE id = p_org_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('status', 'unknown_organization');
  END IF;
  IF p_dedupe_key IS NOT NULL THEN
    SELECT * INTO v_existing FROM public.workspace_allowances WHERE dedupe_key = p_dedupe_key;
    IF FOUND THEN
      RETURN jsonb_build_object('status', 'already_done', 'allowance_id', v_existing.id,
                                'amount_usd', v_existing.amount_usd, 'expires_at', v_existing.expires_at);
    END IF;
  END IF;
  IF public.workspace_is_archived(p_org_id) THEN
    RETURN jsonb_build_object('status', 'archived');
  END IF;

  SELECT * INTO v_customer FROM public.billing_customers WHERE organization_id = p_org_id;
  v_card := public.workspace_card_on_file(p_org_id);

  -- A paying customer gets goodwill, never a grant: their fees go on.
  IF v_org.billing_cohort = 'existing' OR (v_card AND v_customer.billing_started_at IS NOT NULL) THEN
    RETURN jsonb_build_object('status', 'paying');
  END IF;
  IF (v_org.dispatch_suspended AND v_org.dispatch_suspended_reason = 'payment_failed')
     OR (v_card AND v_customer.status = 'suspended') THEN
    RETURN jsonb_build_object('status', 'payment_failed');
  END IF;
  v_override := v_org.work_access_mode <> 'auto' AND (v_org.work_access_until IS NULL OR v_org.work_access_until > v_now);
  IF v_org.work_access_mode = 'force_block' AND v_override
     AND NOT starts_with(coalesce(v_org.work_access_reason, ''), 'Allowance') THEN
    RETURN jsonb_build_object('status', 'blocked_by_admin');
  END IF;

  PERFORM public.close_past_workspace_grant(p_org_id, v_actor);
  SELECT * INTO v_active FROM public.workspace_allowances
   WHERE organization_id = p_org_id AND status = 'active' FOR UPDATE;
  IF v_active.id IS NOT NULL AND v_active.kind <> 'goodwill' THEN
    RETURN jsonb_build_object('status', 'grant_running', 'allowance_id', v_active.id);
  END IF;
  IF v_org.work_access_mode = 'force_allow' AND v_override AND NOT p_by_staff THEN
    RETURN jsonb_build_object('status', 'already_open');
  END IF;

  -- Goodwill comes off invoices, and there are none during a grant.
  IF v_active.id IS NOT NULL THEN
    UPDATE public.workspace_allowances SET status = 'ended', ended_by = v_actor, ended_at = v_now WHERE id = v_active.id;
  END IF;

  v_until := v_now + make_interval(days => p_days);
  -- A plain 'pilot' row: Modal invoices nothing inside its window, no fee and no usage, then or later.
  INSERT INTO public.workspace_allowances
    (organization_id, kind, amount_usd, starts_at, expires_at, on_end, invoiced, reason, set_by, approved_by,
     approved_at, status, dedupe_key, recommendation_id)
  VALUES
    (p_org_id, 'pilot', round(p_amount_usd, 2), v_now, v_until, 'pause', false,
     left('Grant: ' || btrim(p_reason), 2000), v_actor, v_actor, v_now, 'active', p_dedupe_key, p_recommendation_id)
  RETURNING id INTO v_id;

  IF NOT v_card THEN
    -- With no card, billing has not started: it starts at the card, later. The grant is the only limit while it runs.
    -- A customer with a card keeps their own monthly limit and auto-charge setting.
    UPDATE public.billing_customers
       SET billing_started_at = NULL, card_added_at = NULL, monthly_spend_limit = NULL, spend_limit_paused_at = NULL,
           spend_warning_sent_at = NULL, auto_charge_enabled = true,
           status = CASE WHEN status = 'suspended' THEN 'active' ELSE status END, updated_at = v_now
     WHERE organization_id = p_org_id;
  END IF;

  UPDATE public.organization
     SET work_access_mode = 'force_allow',
         work_access_reason = format('Allowance: Grant %s USD until %s', to_char(p_amount_usd, 'FM999999990.00'),
                                     to_char(v_until AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI')),
         work_access_until = v_until,
         work_access_updated_by = v_actor,
         work_access_updated_at = v_now,
         -- Armed: it holds the moment the override's time passes. A card on file needs none.
         payment_lock = CASE WHEN v_card THEN NULL ELSE 'grant_ended' END,
         payment_locked_at = CASE WHEN v_card THEN NULL ELSE v_until END,
         payment_lock_by = CASE WHEN v_card THEN NULL ELSE v_actor END,
         fees_paused_at = NULL,
         billing_cohort = coalesce(billing_cohort, 'new'),
         billing_cycle_anchor = CASE WHEN v_card THEN billing_cycle_anchor ELSE NULL END,
         dispatch_suspended = CASE WHEN (dispatch_suspended_reason IN ('card_required', 'card_removed', 'spend_limit_reached', 'billing_setup_required')
                                    OR (dispatch_suspended_reason = 'backoffice_manual_block' AND work_access_mode = 'force_block'
                                        AND starts_with(coalesce(work_access_reason, ''), 'Allowance')))
                                   THEN false ELSE dispatch_suspended END,
         dispatch_suspended_at = CASE WHEN (dispatch_suspended_reason IN ('card_required', 'card_removed', 'spend_limit_reached', 'billing_setup_required')
                                    OR (dispatch_suspended_reason = 'backoffice_manual_block' AND work_access_mode = 'force_block'
                                        AND starts_with(coalesce(work_access_reason, ''), 'Allowance')))
                                      THEN NULL ELSE dispatch_suspended_at END,
         dispatch_suspended_reason = CASE WHEN (dispatch_suspended_reason IN ('card_required', 'card_removed', 'spend_limit_reached', 'billing_setup_required')
                                    OR (dispatch_suspended_reason = 'backoffice_manual_block' AND work_access_mode = 'force_block'
                                        AND starts_with(coalesce(work_access_reason, ''), 'Allowance')))
                                          THEN NULL ELSE dispatch_suspended_reason END
   WHERE id = p_org_id;

  IF p_by_staff THEN
    PERFORM public.open_web_seats(p_org_id, NULL, v_actor);
  END IF;
  RETURN jsonb_build_object('status', 'started', 'allowance_id', v_id, 'amount_usd', round(p_amount_usd, 2),
                            'expires_at', v_until, 'card_on_file', v_card,
                            'replaced_goodwill_id', v_active.id);
END;
$$;

-- More dollars, more days, or both, on the running grant. Statuses: extended | not_running | invalid_request.
CREATE OR REPLACE FUNCTION public.extend_workspace_grant(
  p_allowance_id uuid,
  p_add_usd numeric,
  p_add_days integer,
  p_actor text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_now timestamptz := now();
  v_org_id text;
  v_row public.workspace_allowances%ROWTYPE;
  v_usd numeric := coalesce(p_add_usd, 0);
  v_days integer := coalesce(p_add_days, 0);
  v_share numeric;
  v_until timestamptz;
BEGIN
  IF v_usd < 0 OR v_days < 0 OR (v_usd = 0 AND v_days = 0) OR v_usd > 1000000 OR v_days > 3650 THEN
    RETURN jsonb_build_object('status', 'invalid_request');
  END IF;
  SELECT organization_id INTO v_org_id FROM public.workspace_allowances WHERE id = p_allowance_id;
  PERFORM 1 FROM public.organization WHERE id = v_org_id FOR UPDATE;
  SELECT * INTO v_row FROM public.workspace_allowances WHERE id = p_allowance_id FOR UPDATE;
  IF NOT FOUND OR v_row.status <> 'active' OR NOT starts_with(v_row.reason, 'Grant: ') OR v_row.expires_at <= v_now THEN
    RETURN jsonb_build_object('status', 'not_running');
  END IF;
  v_until := v_row.expires_at + make_interval(days => v_days);
  v_share := greatest(
    v_row.spent_usd / (v_row.amount_usd + round(v_usd, 2)),
    extract(epoch FROM v_now - v_row.starts_at) / greatest(extract(epoch FROM v_until - v_row.starts_at), 1));
  UPDATE public.workspace_allowances
     SET amount_usd = amount_usd + round(v_usd, 2), expires_at = v_until,
         -- The alerts start again where the grant now stands: the larger of money and time, as the job reads it.
         last_alert_percent = least(last_alert_percent, CASE
           WHEN v_share >= 0.8 THEN 80 WHEN v_share >= 0.5 THEN 50 ELSE 0 END)
   WHERE id = p_allowance_id
  RETURNING * INTO v_row;
  UPDATE public.organization
     SET work_access_until = v_until,
         work_access_reason = format('Allowance: Grant %s USD until %s', to_char(v_row.amount_usd, 'FM999999990.00'),
                                     to_char(v_until AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI')),
         work_access_updated_by = left(coalesce(p_actor, 'system'), 320), work_access_updated_at = v_now,
         payment_locked_at = CASE WHEN payment_lock IS NULL THEN NULL ELSE v_until END
   WHERE id = v_org_id AND work_access_mode = 'force_allow' AND starts_with(coalesce(work_access_reason, ''), 'Allowance');
  RETURN jsonb_build_object('status', 'extended', 'allowance_id', p_allowance_id, 'amount_usd', v_row.amount_usd,
                            'expires_at', v_until);
END;
$$;

-- The grant ends: spent, its date passed, or staff ended it. The override goes back to auto, so the armed lock holds
-- (with a card on file there is none and billing starts). Statuses: ended | not_running | invalid_request.
CREATE OR REPLACE FUNCTION public.end_workspace_grant(
  p_allowance_id uuid,
  p_status text,
  p_actor text,
  p_spent_usd numeric DEFAULT NULL,
  -- What the caller decided on: an extension in between makes the end stale, and it answers not_running.
  p_expected_amount numeric DEFAULT NULL,
  p_expected_expires_at timestamptz DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_now timestamptz := now();
  v_org_id text;
  v_row public.workspace_allowances%ROWTYPE;
  v_card boolean;
  v_locked boolean;
  v_actor text := left(coalesce(nullif(btrim(p_actor), ''), 'system'), 320);
BEGIN
  IF p_status NOT IN ('spent', 'expired', 'ended') THEN
    RETURN jsonb_build_object('status', 'invalid_request');
  END IF;
  SELECT organization_id INTO v_org_id FROM public.workspace_allowances WHERE id = p_allowance_id;
  PERFORM 1 FROM public.organization WHERE id = v_org_id FOR UPDATE;
  SELECT * INTO v_row FROM public.workspace_allowances WHERE id = p_allowance_id FOR UPDATE;
  IF NOT FOUND OR v_row.status <> 'active' OR NOT starts_with(v_row.reason, 'Grant: ')
     OR (p_expected_amount IS NOT NULL AND p_expected_amount <> v_row.amount_usd)
     OR (p_expected_expires_at IS NOT NULL AND abs(extract(epoch FROM p_expected_expires_at - v_row.expires_at)) > 1) THEN
    RETURN jsonb_build_object('status', 'not_running');
  END IF;
  UPDATE public.workspace_allowances
     SET status = p_status, ended_by = v_actor, ended_at = least(v_now, v_row.expires_at),
         spent_usd = greatest(coalesce(p_spent_usd, spent_usd), 0),
         last_alert_percent = 100, claimed_at = NULL
   WHERE id = p_allowance_id;
  v_card := public.workspace_card_on_file(v_org_id);
  UPDATE public.organization
     SET work_access_mode = 'auto', work_access_reason = NULL, work_access_until = NULL,
         work_access_updated_by = v_actor, work_access_updated_at = v_now
   WHERE id = v_org_id AND work_access_mode = 'force_allow' AND starts_with(coalesce(work_access_reason, ''), 'Allowance');
  UPDATE public.organization
     SET payment_lock = CASE WHEN v_card THEN NULL
                             WHEN payment_lock = 'card_required' THEN payment_lock
                             -- Activated and unlocked meanwhile (staff freed it): not locked again.
                             WHEN payment_lock IS NULL AND activation_paid_at IS NOT NULL THEN NULL
                             ELSE 'grant_ended' END,
         -- With a card they go on as a paying customer.
         activation_paid_at = CASE WHEN v_card THEN coalesce(activation_paid_at, v_now) ELSE activation_paid_at END
   WHERE id = v_org_id
  RETURNING payment_lock IS NOT NULL INTO v_locked;
  UPDATE public.organization
     SET payment_locked_at = CASE WHEN v_locked THEN v_now END, payment_lock_by = CASE WHEN v_locked THEN v_actor END
   WHERE id = v_org_id;
  RETURN jsonb_build_object('status', 'ended', 'allowance_id', p_allowance_id, 'organization_id', v_org_id,
                            'locked', v_locked, 'card_on_file', v_card);
END;
$$;

-- 6. A card, an old code, a lock by staff ---------------------------------------------------------------

-- Called by Modal after a card is stored. Opens grant_ended and card_required, and activates (they now pay by card).
-- not_paid stays: adding only a card does not open a workspace that was never paid for.
CREATE OR REPLACE FUNCTION public.payment_lock_card_added(p_org_id text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_org public.organization%ROWTYPE;
  v_grant boolean;
BEGIN
  SELECT * INTO v_org FROM public.organization WHERE id = p_org_id FOR UPDATE;
  IF v_org.id IS NULL OR NOT public.workspace_card_on_file(p_org_id) THEN
    RETURN jsonb_build_object('cleared', false, 'payment_lock', v_org.payment_lock);
  END IF;
  IF v_org.payment_lock IS NULL THEN
    -- A card during a Grant that needed no lock still makes them a customer.
    SELECT EXISTS (SELECT 1 FROM public.workspace_allowances
                    WHERE organization_id = p_org_id AND status = 'active' AND starts_with(reason, 'Grant: ')) INTO v_grant;
    IF v_grant THEN
      UPDATE public.organization SET activation_paid_at = coalesce(activation_paid_at, now()) WHERE id = p_org_id;
    END IF;
    RETURN jsonb_build_object('cleared', false, 'payment_lock', NULL);
  END IF;
  -- not_paid holds only while nothing was paid: an activated workspace opens with its card.
  IF v_org.payment_lock = 'not_paid' AND v_org.activation_paid_at IS NULL THEN
    RETURN jsonb_build_object('cleared', false, 'payment_lock', v_org.payment_lock);
  END IF;
  UPDATE public.organization
     SET payment_lock = NULL, payment_locked_at = NULL, payment_lock_by = NULL,
         activation_paid_at = coalesce(activation_paid_at, now())
   WHERE id = p_org_id;
  RETURN jsonb_build_object('cleared', true, 'payment_lock', v_org.payment_lock);
END;
$$;

-- An old 100% discount code (the app checked it): activates, and the workspace opens when a card is added. Never
-- replaces another block. Statuses: activated | already_activated | unknown_organization | archived | existing_cohort.
CREATE OR REPLACE FUNCTION public.activate_with_discount_code(
  p_org_id text,
  p_code text,
  p_user_id text,
  p_discounted_cents integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_now timestamptz := now();
  v_org public.organization%ROWTYPE;
  v_card boolean;
  v_running boolean;
BEGIN
  SELECT * INTO v_org FROM public.organization WHERE id = p_org_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('status', 'unknown_organization'); END IF;
  IF public.workspace_is_archived(p_org_id) THEN RETURN jsonb_build_object('status', 'archived'); END IF;
  IF v_org.activation_paid_at IS NOT NULL THEN
    RETURN jsonb_build_object('status', 'already_activated', 'activation_paid_at', v_org.activation_paid_at);
  END IF;
  v_card := public.workspace_card_on_file(p_org_id);
  v_running := v_org.work_access_mode = 'force_allow' AND (v_org.work_access_until IS NULL OR v_org.work_access_until > v_now);
  UPDATE public.organization
     SET activation_paid_at = v_now,
         payment_lock = CASE WHEN v_card THEN NULL ELSE 'card_required' END,
         payment_locked_at = CASE WHEN v_card THEN NULL ELSE v_now END,
         payment_lock_by = CASE WHEN v_card THEN NULL ELSE 'system:discount_code' END,
         -- As before for the notices that read it; an existing block keeps its own reason.
         dispatch_suspended_reason = CASE WHEN NOT v_card AND NOT v_running AND NOT coalesce(dispatch_suspended, false)
                                          THEN 'card_required' ELSE dispatch_suspended_reason END,
         dispatch_suspended_at = CASE WHEN NOT v_card AND NOT v_running AND NOT coalesce(dispatch_suspended, false)
                                      THEN v_now ELSE dispatch_suspended_at END,
         dispatch_suspended = CASE WHEN NOT v_card AND NOT v_running THEN true ELSE dispatch_suspended END
   WHERE id = p_org_id;
  PERFORM public.open_web_seats(p_org_id, p_user_id, 'system:discount_code');
  INSERT INTO public.activation_fees
    (organization_id, amount_paid_cents, amount_discounted_cents, discount_code, activated_by, paid_at, source, metadata)
  VALUES (p_org_id, 0, greatest(coalesce(p_discounted_cents, 0), 0), p_code, p_user_id, v_now, 'discount_code',
          jsonb_build_object('activation_source', 'discount_code'));
  RETURN jsonb_build_object('status', 'activated', 'activation_paid_at', v_now, 'card_on_file', v_card);
END;
$$;

-- Staff lock a workspace that is open without paying. Statuses: locked | already_locked | card_on_file |
-- grant_running | paying | archived | unknown_organization.
CREATE OR REPLACE FUNCTION public.lock_unpaid_workspace(p_org_id text, p_actor text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_now timestamptz := now();
  v_org public.organization%ROWTYPE;
  v_lock text;
  v_actor text := left(coalesce(nullif(btrim(p_actor), ''), 'system'), 320);
  v_override boolean;
BEGIN
  SELECT * INTO v_org FROM public.organization WHERE id = p_org_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('status', 'unknown_organization'); END IF;
  IF public.workspace_is_archived(p_org_id) THEN RETURN jsonb_build_object('status', 'archived'); END IF;
  IF public.workspace_card_on_file(p_org_id) THEN RETURN jsonb_build_object('status', 'card_on_file'); END IF;
  IF v_org.billing_cohort = 'existing' THEN RETURN jsonb_build_object('status', 'paying'); END IF;
  PERFORM public.close_past_workspace_grant(p_org_id, v_actor);
  IF EXISTS (SELECT 1 FROM public.workspace_allowances
              WHERE organization_id = p_org_id AND status = 'active' AND kind <> 'goodwill') THEN
    RETURN jsonb_build_object('status', 'grant_running');
  END IF;
  v_override := v_org.work_access_mode = 'force_allow' AND (v_org.work_access_until IS NULL OR v_org.work_access_until > v_now);
  IF v_org.payment_lock IS NOT NULL AND NOT v_override THEN
    RETURN jsonb_build_object('status', 'already_locked', 'payment_lock', v_org.payment_lock);
  END IF;
  -- Someone who was activated or billed here before opens it with a card; the rest were never customers.
  v_lock := CASE WHEN v_org.activation_paid_at IS NULL
                      AND NOT EXISTS (SELECT 1 FROM public.billing_customers
                                       WHERE organization_id = p_org_id AND billing_started_at IS NOT NULL)
                 THEN 'not_paid' ELSE 'card_required' END;
  UPDATE public.organization
     SET payment_lock = v_lock, payment_locked_at = v_now, payment_lock_by = v_actor,
         work_access_mode = CASE WHEN work_access_mode = 'force_allow' THEN 'auto' ELSE work_access_mode END,
         work_access_reason = CASE WHEN work_access_mode = 'force_allow' THEN NULL ELSE work_access_reason END,
         work_access_until = CASE WHEN work_access_mode = 'force_allow' THEN NULL ELSE work_access_until END,
         work_access_updated_by = v_actor, work_access_updated_at = v_now
   WHERE id = p_org_id;
  RETURN jsonb_build_object('status', 'locked', 'payment_lock', v_lock);
END;
$$;

-- 7. Codes: one function, three kinds, opens at once -----------------------------------------------------

CREATE OR REPLACE FUNCTION public.redeem_package_code(
  p_code text,
  p_org_id text,
  p_email text,
  p_user_id text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_now timestamptz := now();
  v_code text := upper(btrim(coalesce(p_code, '')));
  v_email text := lower(btrim(coalesce(p_email, '')));
  v_row public.package_codes%ROWTYPE;
  v_org public.organization%ROWTYPE;
  v_pkg public.billing_packages%ROWTYPE;
  v_reason text;
  v_flag boolean;
  v_card boolean;
  v_grant numeric(12, 2);
  v_days integer;
  v_label text;
  v_grant_result jsonb;
  v_ended_id uuid;
  v_until timestamptz;
  v_allowance_id uuid;
  v_override boolean;
BEGIN
  -- The refusals, in the contract's order. The first that applies is recorded and returned.
  IF (SELECT count(*) FROM public.package_code_attempts
       WHERE organization_id = p_org_id AND created_at > v_now - interval '24 hours') >= 10 THEN
    v_reason := 'too_many_attempts';
  END IF;

  IF v_reason IS NULL THEN
    -- Two redemptions of one code: the second waits here, then reads it used.
    SELECT * INTO v_row FROM public.package_codes WHERE code = v_code FOR UPDATE;
    IF NOT FOUND THEN
      v_reason := 'not_found';
    ELSIF v_row.redeemed_at IS NOT NULL AND v_row.redeemed_org_id = p_org_id THEN
      -- The same workspace again (a retried request): the first redemption's answer, nothing written or counted.
      RETURN jsonb_build_object(
        'ok', true, 'already_redeemed', true, 'kind', v_row.kind, 'allowance_id', v_row.allowance_id,
        'recommendation_id', v_row.recommendation_id,
        'expires_at', (SELECT expires_at FROM public.workspace_allowances WHERE id = v_row.allowance_id),
        'blocked', coalesce((SELECT (work_access_mode <> 'force_allow' OR work_access_until <= v_now)
                                    AND (payment_lock IS NOT NULL
                                         OR (dispatch_suspended AND dispatch_suspended_reason = 'card_required'))
                               FROM public.organization WHERE id = p_org_id), false),
        'package_id', v_row.package_id,
        'grant_usd', coalesce(v_row.grant_usd, (SELECT grant_usd FROM public.billing_packages WHERE id = v_row.package_id)),
        'validity_days', coalesce(v_row.validity_days,
                                  (SELECT validity_days FROM public.billing_packages WHERE id = v_row.package_id)));
    ELSIF NOT v_row.active THEN
      v_reason := 'inactive';
    ELSIF v_row.expires_at <= v_now THEN
      v_reason := 'expired';
    ELSIF v_row.redeemed_at IS NOT NULL THEN
      v_reason := 'used';
    ELSIF (v_row.email_domain IS NOT NULL
           AND (position('@' IN v_email) = 0 OR split_part(v_email, '@', 2) <> v_row.email_domain))
       OR (v_row.email_exact IS NOT NULL AND v_email <> v_row.email_exact) THEN
      v_reason := 'email_mismatch';
    END IF;
  END IF;

  IF v_reason IS NULL THEN
    SELECT * INTO v_org FROM public.organization WHERE id = p_org_id FOR UPDATE;
    PERFORM public.close_past_workspace_grant(p_org_id, 'system:package_code');
    v_flag := false;
    -- Archived as the backoffice reads it (app/cs/deletion/exclusion.ts): the deleted marker, the 'archived'
    -- dispatch reason, or an open workspace_deletions request. A workspace that does not exist counts as deleted.
    IF FOUND AND NOT v_org.deleted AND v_org.dispatch_suspended_reason IS DISTINCT FROM 'archived'
       AND to_regclass('public.workspace_deletions') IS NOT NULL THEN
      EXECUTE 'SELECT EXISTS (SELECT 1 FROM public.workspace_deletions
                               WHERE organization_id = $1 AND status NOT IN (''cancelled'', ''reversed''))'
        INTO v_flag USING p_org_id;
    END IF;
    IF v_org.id IS NULL OR v_org.deleted OR v_org.dispatch_suspended_reason = 'archived' OR v_flag THEN
      v_reason := 'archived';
    ELSIF v_org.billing_cohort = 'existing' THEN
      v_reason := 'existing_cohort';
    ELSIF v_row.kind <> 'card_only'
          AND EXISTS (SELECT 1 FROM public.workspace_allowances
                       WHERE organization_id = p_org_id AND status = 'active' AND kind <> 'goodwill'
                         AND (v_row.kind = 'grant' OR starts_with(reason, 'Usage grant: '))) THEN
      -- One grant at a time. A deal paid by invoice replaces a running Grant (below); a Grant never replaces one.
      v_reason := 'already_activated_with_grant';
    ELSIF EXISTS (SELECT 1 FROM public.cs_recommendations
                   WHERE organization_id = p_org_id AND status = 'proposed'
                     AND starts_with(dedupe_key, 'package_code:')) THEN
      -- One code per workspace (B14): an earlier code's proposal still waits for approval or dismissal.
      v_reason := 'package_pending';
    ELSIF v_row.kind = 'card_only' AND v_org.activation_paid_at IS NOT NULL THEN
      v_reason := 'already_activated';
    ELSIF v_org.work_access_mode = 'force_block' AND (v_org.work_access_until IS NULL OR v_org.work_access_until > v_now)
          AND NOT starts_with(coalesce(v_org.work_access_reason, ''), 'Allowance') THEN
      v_reason := 'blocked_by_admin';
    ELSIF v_row.kind <> 'card_only' AND v_org.dispatch_suspended AND v_org.dispatch_suspended_reason = 'payment_failed' THEN
      v_reason := 'payment_failed';
    END IF;
  END IF;

  -- A Grant: its own rules decide first, so a refusal leaves the code unused.
  IF v_reason IS NULL AND v_row.kind = 'grant' THEN
    v_grant_result := public.start_workspace_grant(
      p_org_id, v_row.grant_usd, v_row.validity_days,
      'Code ' || v_row.code || coalesce(' · ' || nullif(btrim(v_row.note), ''), ''),
      v_row.created_by, 'package_code:' || v_row.code, false, NULL);
    IF v_grant_result->>'status' NOT IN ('started', 'already_done') THEN
      v_reason := CASE v_grant_result->>'status'
                    WHEN 'grant_running' THEN 'already_activated_with_grant'
                    WHEN 'already_open' THEN 'already_open'
                    WHEN 'paying' THEN 'existing_cohort'
                    ELSE v_grant_result->>'status' END;
    END IF;
  END IF;

  IF v_reason IS NOT NULL THEN
    INSERT INTO public.package_code_attempts (organization_id, code_tried, reason)
    VALUES (p_org_id, left(v_code, 200), v_reason);
    RETURN jsonb_build_object('ok', false, 'reason', v_reason);
  END IF;

  PERFORM public.open_web_seats(p_org_id, p_user_id, 'system:package_code');

  IF v_row.kind = 'grant' THEN
    UPDATE public.package_codes
       SET redeemed_org_id = p_org_id, redeemed_by = p_user_id, redeemed_at = v_now,
           allowance_id = (v_grant_result->>'allowance_id')::uuid
     WHERE code = v_row.code;
    RETURN jsonb_build_object('ok', true, 'kind', 'grant', 'blocked', false, 'package_id', NULL,
                              'grant_usd', v_row.grant_usd, 'validity_days', v_row.validity_days,
                              'allowance_id', v_grant_result->>'allowance_id',
                              'expires_at', v_grant_result->>'expires_at');
  END IF;

  v_card := public.workspace_card_on_file(p_org_id);
  v_override := v_org.work_access_mode = 'force_allow' AND (v_org.work_access_until IS NULL OR v_org.work_access_until > v_now);

  IF v_row.kind = 'card_only' THEN
    UPDATE public.package_codes
       SET redeemed_org_id = p_org_id, redeemed_by = p_user_id, redeemed_at = v_now WHERE code = v_row.code;
    UPDATE public.organization
       SET activation_paid_at = v_now,
           payment_lock = CASE WHEN v_card THEN NULL ELSE 'card_required' END,
           payment_locked_at = CASE WHEN v_card THEN NULL ELSE v_now END,
           payment_lock_by = CASE WHEN v_card THEN NULL ELSE 'system:package_code' END
     WHERE id = p_org_id;
    INSERT INTO public.activation_fees
      (organization_id, amount_paid_cents, amount_discounted_cents, paid_at, activated_by, metadata, source,
       invoice_ref, invoiced_price_cents)
    VALUES
      (p_org_id, 0, 0, v_now, p_user_id, jsonb_build_object('package_code', v_row.code, 'kind', 'card_only'),
       'package_code', v_row.invoice_ref, round(v_row.price_usd * 100)::integer);
    RETURN jsonb_build_object('ok', true, 'kind', 'card_only', 'blocked', NOT v_card AND NOT v_override,
                              'package_id', NULL, 'grant_usd', NULL, 'validity_days', NULL, 'allowance_id', NULL,
                              'expires_at', NULL);
  END IF;

  -- A deal paid by invoice. The terms: the code's own (a custom deal, or an override on a package), else the
  -- package's as they are now. Staff issued the code for a paid invoice, so the grant starts now.
  IF v_row.package_id IS NOT NULL THEN
    SELECT * INTO v_pkg FROM public.billing_packages WHERE id = v_row.package_id;
  END IF;
  v_grant := coalesce(v_row.grant_usd, v_pkg.grant_usd);
  v_days := coalesce(v_row.validity_days, v_pkg.validity_days);
  v_label := coalesce(v_pkg.label, 'Custom');
  v_until := v_now + make_interval(days => v_days);

  -- A running Grant, trial, budget or goodwill ends here: the deal's own grant replaces it.
  UPDATE public.workspace_allowances
     SET status = 'ended', ended_by = 'system:package_code', ended_at = v_now
   WHERE organization_id = p_org_id AND status = 'active'
  RETURNING id INTO v_ended_id;

  INSERT INTO public.workspace_allowances
    (organization_id, kind, amount_usd, starts_at, expires_at, on_end, invoiced, reason, set_by, approved_by,
     approved_at, status, dedupe_key)
  VALUES
    (p_org_id, 'prepaid', v_grant, v_now, v_until, 'continue_billed', true,
     left('Usage grant: ' || v_label || ' · ' || v_row.invoice_ref, 2000),
     'system:package_code', v_row.created_by, v_now, 'active', 'package_code:' || v_row.code)
  RETURNING id INTO v_allowance_id;

  UPDATE public.package_codes
     SET redeemed_org_id = p_org_id, redeemed_by = p_user_id, redeemed_at = v_now, allowance_id = v_allowance_id
   WHERE code = v_row.code;

  INSERT INTO public.activation_fees
    (organization_id, amount_paid_cents, amount_discounted_cents, paid_at, activated_by, metadata, source, package_id,
     invoice_ref, invoiced_price_cents)
  VALUES
    (p_org_id, 0, 0, v_now, p_user_id, jsonb_build_object('package_code', v_row.code), 'package_code', v_row.package_id,
     v_row.invoice_ref, round(v_row.price_usd * 100)::integer);

  -- Opens now. Without a card the override carries it to the end, over a lock armed to ask for a card; a manual
  -- override by staff is left alone, and a card on file needs neither.
  UPDATE public.organization
     SET activation_paid_at = coalesce(activation_paid_at, v_now),
         payment_lock = CASE WHEN v_card THEN NULL ELSE 'card_required' END,
         payment_locked_at = CASE WHEN v_card THEN NULL ELSE v_until END,
         payment_lock_by = CASE WHEN v_card THEN NULL ELSE 'system:package_code' END,
         fees_paused_at = CASE WHEN starts_with(coalesce(work_access_reason, ''), 'Allowance')
                                 OR dispatch_suspended_reason = 'card_removed' THEN NULL ELSE fees_paused_at END,
         dispatch_suspended = CASE WHEN dispatch_suspended_reason IN ('card_required', 'card_removed', 'spend_limit_reached', 'billing_setup_required')
                                     OR (dispatch_suspended_reason = 'backoffice_manual_block'
                                         AND starts_with(coalesce(work_access_reason, ''), 'Allowance'))
                                   THEN false ELSE dispatch_suspended END,
         dispatch_suspended_at = CASE WHEN dispatch_suspended_reason IN ('card_required', 'card_removed', 'spend_limit_reached', 'billing_setup_required')
                                        OR (dispatch_suspended_reason = 'backoffice_manual_block'
                                            AND starts_with(coalesce(work_access_reason, ''), 'Allowance'))
                                      THEN NULL ELSE dispatch_suspended_at END,
         dispatch_suspended_reason = CASE WHEN dispatch_suspended_reason IN ('card_required', 'card_removed', 'spend_limit_reached', 'billing_setup_required')
                                            OR (dispatch_suspended_reason = 'backoffice_manual_block'
                                                AND starts_with(coalesce(work_access_reason, ''), 'Allowance'))
                                          THEN NULL ELSE dispatch_suspended_reason END
   WHERE id = p_org_id;
  UPDATE public.organization
     SET work_access_mode = CASE WHEN v_card THEN 'auto' ELSE 'force_allow' END,
         work_access_reason = CASE WHEN v_card THEN NULL
                                   ELSE format('Allowance: Usage grant %s USD until %s', to_char(v_grant, 'FM999999990.00'),
                                               to_char(v_until AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI')) END,
         work_access_until = CASE WHEN v_card THEN NULL ELSE v_until END,
         work_access_updated_by = 'system:package_code', work_access_updated_at = v_now
   WHERE id = p_org_id
     AND (work_access_mode = 'auto' OR starts_with(coalesce(work_access_reason, ''), 'Allowance')
          OR (work_access_mode = 'force_allow' AND work_access_until <= v_now));

  RETURN jsonb_build_object('ok', true, 'kind', 'package', 'blocked', false, 'package_id', v_row.package_id,
                            'grant_usd', v_grant, 'validity_days', v_days, 'allowance_id', v_allowance_id,
                            'expires_at', v_until, 'ended_allowance_id', v_ended_id);
END;
$$;

COMMENT ON FUNCTION public.redeem_package_code(text, text, text, text) IS
  '530: redeem an activation code (upper-cased) for a workspace with the person''s verified email. Refusals are recorded in package_code_attempts and returned as {ok: false, reason}; a refused code stays unused. grant: start_workspace_grant, opens at once, does not activate. card_only: activates, opens when a card is added. package: activates, an activation_fees row (0 paid, invoiced_price_cents) and the usage grant, opens at once. Returns {ok: true, kind, blocked, package_id, grant_usd, validity_days, allowance_id, expires_at}.';

-- 8. A card purchase also clears the lock ----------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.activate_package_checkout(
  p_session_id text,
  p_org_id text,
  p_package_id text,
  p_amount_paid_cents integer,
  p_currency text,
  p_payment_intent_id text,
  p_user_id text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_now timestamptz := now();
  v_actor constant text := 'system:stripe_checkout';
  v_dedupe text := 'checkout:' || p_session_id;
  v_pkg public.billing_packages%ROWTYPE;
  v_fee_id uuid;
  v_grant_id uuid;
  v_ended_id uuid;
  v_existing_id uuid;
  v_had_fee boolean;
  v_had_grant boolean;
BEGIN
  IF nullif(btrim(coalesce(p_session_id, '')), '') IS NULL OR nullif(btrim(coalesce(p_org_id, '')), '') IS NULL THEN
    RETURN jsonb_build_object('status', 'invalid_request');
  END IF;

  -- One activation at a time per workspace: a second webhook for the same session waits here, then finds the work
  -- done.
  PERFORM 1 FROM public.organization WHERE id = p_org_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('status', 'unknown_organization');
  END IF;

  SELECT id INTO v_fee_id FROM public.activation_fees WHERE stripe_checkout_session_id = p_session_id;
  SELECT id INTO v_grant_id FROM public.workspace_allowances WHERE dedupe_key = v_dedupe;
  v_had_fee := v_fee_id IS NOT NULL;
  v_had_grant := v_grant_id IS NOT NULL;

  -- Activate (a retry finishes what an earlier attempt left).
  UPDATE public.organization SET activation_paid_at = v_now WHERE id = p_org_id AND activation_paid_at IS NULL;

  IF v_had_fee AND v_had_grant THEN
    RETURN jsonb_build_object('status', 'already_done', 'activation_fee_id', v_fee_id, 'allowance_id', v_grant_id,
                              'ended_allowance_id', NULL);
  END IF;

  PERFORM public.open_web_seats(p_org_id, p_user_id, v_actor);

  -- 530: paid, so whatever kept the workspace closed for not paying goes: the lock, the missing-card pause and what an
  -- ended grant or budget left (its block and the paused fees). Any other block keeps its own reason.
  UPDATE public.organization
     SET payment_lock = NULL, payment_locked_at = NULL, payment_lock_by = NULL,
         fees_paused_at = CASE WHEN (work_access_mode = 'force_block' AND starts_with(coalesce(work_access_reason, ''), 'Allowance'))
                                    OR dispatch_suspended_reason = 'card_removed'
                               THEN NULL ELSE fees_paused_at END,
         dispatch_suspended = CASE WHEN dispatch_suspended_reason IN ('card_required', 'card_removed', 'billing_setup_required')
                                     OR (dispatch_suspended_reason = 'backoffice_manual_block' AND work_access_mode = 'force_block'
                                         AND starts_with(coalesce(work_access_reason, ''), 'Allowance'))
                                   THEN false ELSE dispatch_suspended END,
         dispatch_suspended_at = CASE WHEN dispatch_suspended_reason IN ('card_required', 'card_removed', 'billing_setup_required')
                                        OR (dispatch_suspended_reason = 'backoffice_manual_block' AND work_access_mode = 'force_block'
                                            AND starts_with(coalesce(work_access_reason, ''), 'Allowance'))
                                      THEN NULL ELSE dispatch_suspended_at END,
         dispatch_suspended_reason = CASE WHEN dispatch_suspended_reason IN ('card_required', 'card_removed', 'billing_setup_required')
                                            OR (dispatch_suspended_reason = 'backoffice_manual_block' AND work_access_mode = 'force_block'
                                                AND starts_with(coalesce(work_access_reason, ''), 'Allowance'))
                                          THEN NULL ELSE dispatch_suspended_reason END,
         work_access_updated_by = CASE WHEN work_access_mode = 'force_block' AND starts_with(coalesce(work_access_reason, ''), 'Allowance')
                                       THEN v_actor ELSE work_access_updated_by END,
         work_access_updated_at = CASE WHEN work_access_mode = 'force_block' AND starts_with(coalesce(work_access_reason, ''), 'Allowance')
                                       THEN v_now ELSE work_access_updated_at END,
         work_access_until = CASE WHEN work_access_mode = 'force_block' AND starts_with(coalesce(work_access_reason, ''), 'Allowance')
                                  THEN NULL ELSE work_access_until END,
         work_access_reason = CASE WHEN work_access_mode = 'force_block' AND starts_with(coalesce(work_access_reason, ''), 'Allowance')
                                   THEN NULL ELSE work_access_reason END,
         work_access_mode = CASE WHEN work_access_mode = 'force_block' AND starts_with(coalesce(work_access_reason, ''), 'Allowance')
                                 THEN 'auto' ELSE work_access_mode END
   WHERE id = p_org_id;

  SELECT * INTO v_pkg FROM public.billing_packages WHERE id = p_package_id;

  IF NOT v_had_fee THEN
    INSERT INTO public.activation_fees
      (organization_id, amount_paid_cents, currency, paid_at, stripe_checkout_session_id, stripe_payment_intent_id,
       activated_by, metadata, source, package_id)
    VALUES
      (p_org_id, greatest(coalesce(p_amount_paid_cents, 0), 0), lower(coalesce(nullif(btrim(p_currency), ''), 'usd')),
       v_now, p_session_id, p_payment_intent_id, p_user_id,
       -- The package's terms at payment: a partial refund reduces the grant from these, whatever the package says
       -- later.
       CASE WHEN v_pkg.id IS NULL THEN '{}'::jsonb
            ELSE jsonb_build_object('package', jsonb_build_object(
                   'id', v_pkg.id, 'label', v_pkg.label, 'price_usd', v_pkg.price_usd,
                   'grant_usd', v_pkg.grant_usd, 'validity_days', v_pkg.validity_days)) END,
       'stripe_checkout', p_package_id)
    RETURNING id INTO v_fee_id;
  END IF;

  IF v_had_grant THEN
    -- Only the fee row was missing.
    RETURN jsonb_build_object('status', 'activated', 'activation_fee_id', v_fee_id, 'allowance_id', v_grant_id,
                              'ended_allowance_id', NULL);
  END IF;

  -- The money is recorded and the workspace activated in both refusals below; no grant is written.
  IF v_pkg.id IS NULL THEN
    RETURN jsonb_build_object('status', 'unknown_package', 'activation_fee_id', v_fee_id, 'allowance_id', NULL,
                              'ended_allowance_id', NULL);
  END IF;
  IF coalesce(p_amount_paid_cents, 0) < round(v_pkg.price_usd * 100) THEN
    RETURN jsonb_build_object('status', 'amount_mismatch', 'activation_fee_id', v_fee_id, 'allowance_id', NULL,
                              'ended_allowance_id', NULL);
  END IF;

  -- B16: a running trial or budget (any active allowance that is not a usage grant) ends at payment.
  UPDATE public.workspace_allowances
     SET status = 'ended', ended_by = v_actor, ended_at = v_now
   WHERE organization_id = p_org_id AND status = 'active'
     AND (NOT starts_with(reason, 'Usage grant: ') OR kind = 'goodwill')
  RETURNING id INTO v_ended_id;

  -- B14: one grant at a time.
  SELECT id INTO v_existing_id
    FROM public.workspace_allowances
   WHERE organization_id = p_org_id AND status = 'active' AND starts_with(reason, 'Usage grant: ')
   LIMIT 1;
  IF v_existing_id IS NOT NULL THEN
    RETURN jsonb_build_object('status', 'grant_conflict', 'activation_fee_id', v_fee_id, 'allowance_id', NULL,
                              'ended_allowance_id', v_ended_id, 'existing_allowance_id', v_existing_id);
  END IF;

  -- The ended allowance's override goes back to auto (checked after the conflict: a running grant keeps its own).
  -- A manual admin override (any other reason) is left alone.
  UPDATE public.organization
     SET work_access_mode = 'auto', work_access_reason = NULL, work_access_until = NULL,
         work_access_updated_by = v_actor, work_access_updated_at = v_now
   WHERE id = p_org_id AND work_access_mode = 'force_allow' AND starts_with(coalesce(work_access_reason, ''), 'Allowance');

  BEGIN
    INSERT INTO public.workspace_allowances
      (organization_id, kind, amount_usd, starts_at, expires_at, on_end, invoiced, reason, set_by, approved_by,
       approved_at, status, dedupe_key)
    VALUES
      (p_org_id, 'prepaid', v_pkg.grant_usd, v_now, v_now + make_interval(days => v_pkg.validity_days),
       'continue_billed', true,
       'Usage grant: ' || v_pkg.label || ' · ' || coalesce(nullif(btrim(p_payment_intent_id), ''), p_session_id),
       v_actor, v_actor, v_now, 'active', v_dedupe)
    RETURNING id INTO v_grant_id;
  EXCEPTION WHEN unique_violation THEN
    -- An allowance granted at the same moment by a writer that does not lock the workspace (the backoffice).
    SELECT id INTO v_existing_id
      FROM public.workspace_allowances WHERE organization_id = p_org_id AND status = 'active' LIMIT 1;
    RETURN jsonb_build_object('status', 'grant_conflict', 'activation_fee_id', v_fee_id, 'allowance_id', NULL,
                              'ended_allowance_id', v_ended_id, 'existing_allowance_id', v_existing_id);
  END;

  RETURN jsonb_build_object('status', 'activated', 'activation_fee_id', v_fee_id, 'allowance_id', v_grant_id,
                            'ended_allowance_id', v_ended_id);
END;
$$;

COMMENT ON FUNCTION public.activate_package_checkout(text, text, text, integer, text, text, text) IS
  '530: as 454, and a purchase clears the payment lock, a missing-card pause and the block an ended grant or budget left; a running Grant or goodwill ends.';

-- 9. Card removed while a Grant runs: the Grant goes on, and its lock is armed again. --------------------

CREATE OR REPLACE FUNCTION public.payment_lock_card_removed(p_org_id text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE v_row public.workspace_allowances%ROWTYPE;
BEGIN
  PERFORM 1 FROM public.organization WHERE id = p_org_id FOR UPDATE;
  SELECT * INTO v_row FROM public.workspace_allowances
   WHERE organization_id = p_org_id AND status = 'active' AND starts_with(reason, 'Grant: ') AND expires_at > now();
  IF NOT FOUND THEN
    RETURN jsonb_build_object('grant_running', false);
  END IF;
  UPDATE public.organization
     SET payment_lock = 'grant_ended', payment_locked_at = v_row.expires_at, payment_lock_by = 'system:card_removed'
   WHERE id = p_org_id;
  -- Billing starts again at the next card, never in between.
  UPDATE public.billing_customers SET billing_started_at = NULL, card_added_at = NULL, updated_at = now()
   WHERE organization_id = p_org_id AND NOT public.workspace_card_on_file(p_org_id);
  RETURN jsonb_build_object('grant_running', true, 'allowance_id', v_row.id, 'expires_at', v_row.expires_at);
END;
$$;

-- 11. Service role only ---------------------------------------------------------------------------------

DO $$
DECLARE f text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.workspace_card_on_file(text)',
    'public.workspace_is_archived(text)',
    'public.close_past_workspace_grant(text, text)',
    'public.open_web_seats(text, text, text)',
    'public.start_workspace_grant(text, numeric, integer, text, text, text, boolean, uuid)',
    'public.extend_workspace_grant(uuid, numeric, integer, text)',
    'public.end_workspace_grant(uuid, text, text, numeric, numeric, timestamptz)',
    'public.payment_lock_card_added(text)',
    'public.payment_lock_card_removed(text)',
    'public.activate_with_discount_code(text, text, text, integer)',
    'public.lock_unpaid_workspace(text, text)',
    'public.lock_new_workspace()',
    'public.redeem_package_code(text, text, text, text)',
    'public.activate_package_checkout(text, text, text, integer, text, text, text)'
  ] LOOP
    EXECUTE 'REVOKE ALL ON FUNCTION ' || f || ' FROM PUBLIC, anon, authenticated';
    EXECUTE 'GRANT EXECUTE ON FUNCTION ' || f || ' TO service_role';
  END LOOP;
END $$;

COMMENT ON FUNCTION public.start_workspace_grant(text, numeric, integer, text, text, text, boolean, uuid) IS
  '530: the single Grant (amount and days, usage only): a plain pilot allowance with reason ''Grant: ...'' that Modal invoices nothing inside, an ''Allowance'' work-access override until its end, and the grant_ended lock armed under it when no card is on file. Does not activate.';
