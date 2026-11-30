-- Ensure pg_trgm is available for trigram GIN indexes on product/supplier names.
-- Keep the matching CREATE EXTENSION in 0003 before its dependent index definitions
-- for fresh database initialization. This idempotent migration also covers databases
-- where 0003 was already recorded before that line was added.
CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA extensions;
