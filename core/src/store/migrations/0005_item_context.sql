-- Stage 3: what the lookups returned for an item when it was planned
-- (contacts, accounts, repositories, a pull request), so a redo, a cloud
-- preview and the cloud draft that follows all see the same facts, and the
-- host isn't asked again. '{}' for a note.
ALTER TABLE items ADD COLUMN context_json TEXT NOT NULL DEFAULT '{}';
