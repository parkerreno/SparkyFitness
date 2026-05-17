-- Migrate Health Connect / HealthKit body fat data that was incorrectly stored
-- as a custom measurement (category name `body_fat`/`BodyFat`) into the
-- canonical `check_in_measurements.body_fat_percentage` column.
--
-- Background: prior to this fix, the mobile app emitted `type: 'body_fat'`
-- but `measurementService.processHealthData` only handled `weight` and
-- `body_fat_percentage`, so body fat records fell through to the
-- `default:` custom-category branch (see PR adding `body_fat`/`BodyFat`
-- aliases to that switch).
--
-- Idempotent: rerunning after the bug fix is in place is a no-op because
-- step 5 has already removed the bug-path rows that step 1 selects.

BEGIN;

-- Step 1: pick the canonical bug-path measurement per (user_id, entry_date).
-- Restrict to known sync sources to avoid touching user-created custom
-- categories that happen to be named "body_fat". Restrict to numeric
-- values in (0, 100] (matches the transformer guard at
-- SparkyFitnessMobile/src/services/healthconnect/dataTransformation.ts:334).
-- Tie-break with updated_at first because daily-frequency custom entries
-- have their `entry_timestamp` normalized to start-of-day by
-- upsertCustomMeasurement (measurementRepository.ts:696-701).
CREATE TEMP TABLE _body_fat_migration_winners ON COMMIT DROP AS
SELECT DISTINCT ON (cm.user_id, cm.entry_date)
    cm.user_id,
    cm.entry_date,
    cm.value::numeric AS body_fat_value
FROM custom_measurements cm
JOIN custom_categories cc ON cc.id = cm.category_id
WHERE cc.name IN ('body_fat', 'BodyFat')
  AND (cm.source ILIKE 'health%connect%' OR cm.source = 'HealthKit')
  AND trim(cm.value) ~ '^-?\d+(\.\d+)?$'
  AND cm.value::numeric > 0
  AND cm.value::numeric <= 100
ORDER BY cm.user_id, cm.entry_date,
         cm.updated_at DESC NULLS LAST,
         cm.entry_timestamp DESC NULLS LAST,
         cm.id DESC;

-- Observability: surface counts so operators can see what the migration did
DO $$
DECLARE
    winner_count BIGINT;
    skipped_non_numeric BIGINT;
BEGIN
    SELECT COUNT(*) INTO winner_count FROM _body_fat_migration_winners;

    SELECT COUNT(*) INTO skipped_non_numeric
    FROM custom_measurements cm
    JOIN custom_categories cc ON cc.id = cm.category_id
    WHERE cc.name IN ('body_fat', 'BodyFat')
      AND (cm.source ILIKE 'health%connect%' OR cm.source = 'HealthKit')
      AND NOT (
          trim(cm.value) ~ '^-?\d+(\.\d+)?$'
          AND cm.value::numeric > 0
          AND cm.value::numeric <= 100
      );

    RAISE NOTICE '[migrate_body_fat] backfill candidates: %, skipped (non-numeric / out-of-range, left in place): %',
        winner_count, skipped_non_numeric;
END$$;

-- Step 2: UPDATE existing check_in_measurements rows whose
-- body_fat_percentage is NULL. Preserve manual entries (non-null values
-- are not clobbered).
UPDATE check_in_measurements cim
SET body_fat_percentage = w.body_fat_value,
    updated_at = now(),
    updated_by_user_id = w.user_id
FROM _body_fat_migration_winners w
WHERE cim.user_id = w.user_id
  AND cim.entry_date = w.entry_date
  AND cim.body_fat_percentage IS NULL;

-- Step 3: INSERT new rows where no check_in_measurements row exists for
-- that (user_id, entry_date). There is no unique constraint on
-- (user_id, entry_date), so use INSERT ... WHERE NOT EXISTS rather than
-- ON CONFLICT, mirroring the upsert pattern in
-- measurementRepository.upsertCheckInMeasurements.
INSERT INTO check_in_measurements (
    user_id, entry_date, body_fat_percentage,
    created_by_user_id, updated_by_user_id, created_at, updated_at
)
SELECT
    w.user_id, w.entry_date, w.body_fat_value,
    w.user_id, w.user_id, now(), now()
FROM _body_fat_migration_winners w
WHERE NOT EXISTS (
    SELECT 1 FROM check_in_measurements cim
    WHERE cim.user_id = w.user_id AND cim.entry_date = w.entry_date
);

-- Step 4: delete the bug-path custom measurement rows. Delete *all* rows
-- matching the source filter (not just the winners) because they are all
-- stale duplicates of either the just-backfilled value or the manual
-- value we preserved. Rows that failed the numeric guard are left
-- untouched so an operator can investigate them.
DELETE FROM custom_measurements cm
USING custom_categories cc
WHERE cc.id = cm.category_id
  AND cc.name IN ('body_fat', 'BodyFat')
  AND (cm.source ILIKE 'health%connect%' OR cm.source = 'HealthKit')
  AND trim(cm.value) ~ '^-?\d+(\.\d+)?$'
  AND cm.value::numeric > 0
  AND cm.value::numeric <= 100;

-- Step 5: delete now-empty body_fat / BodyFat custom categories. Leaves
-- categories with any remaining (e.g. manual or out-of-range) entries
-- untouched.
DELETE FROM custom_categories cc
WHERE cc.name IN ('body_fat', 'BodyFat')
  AND NOT EXISTS (
      SELECT 1 FROM custom_measurements cm WHERE cm.category_id = cc.id
  );

COMMIT;
