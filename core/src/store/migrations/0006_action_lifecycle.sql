-- Stage 4 PR 3, an action's life: the revision the user confirmed, which is
-- the only one that may run (executions.rev must equal it).
ALTER TABLE actions ADD COLUMN confirmed_rev INTEGER;
