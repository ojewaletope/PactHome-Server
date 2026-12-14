-- Applied 10 December 2026 to the development database.
--
-- schema.sql as loaded predated the schema revision and was missing these two
-- columns. POST /api/samples failed on the first real upload because of it:
--   column "eda_status" of relation "samples" does not exist
alter table signals.samples
  add column if not exists eda_status      smallint,
  add column if not exists skin_temp_status smallint;
