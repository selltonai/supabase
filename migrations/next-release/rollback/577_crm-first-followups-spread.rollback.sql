-- Rollback of 577_crm-first-followups-spread: nothing to take back. The file wrote rows of 513's own table, and taking an
-- unfinished one away would make every deal of its pipeline due at once, which is what 577 prevents. The rows go with 513's
-- rollback, which drops the table.
SELECT 1;
