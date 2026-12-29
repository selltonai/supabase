-- Rollback of 577_user-organizations-joined-at.
-- Nothing to undo: the column stays. phone_billing_address (569) reads it, and stage had it before 577.
SELECT 1;
