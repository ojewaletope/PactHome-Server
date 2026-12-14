-- PACT-home · bench seed
-- One test family, the real Watch 8, and a few labels. Safe to re-run.

BEGIN;

INSERT INTO core.families
    (family_id, cohort_label, started_on, time_zone, comm_groups, watch_marking_on)
VALUES
    ('D-01', 'bench test', CURRENT_DATE, 'America/New_York',
     ARRAY['Minimally speaking'], TRUE)
ON CONFLICT (family_id) DO NOTHING;

-- device_id is the watch's real serial, taken from `adb devices`.
INSERT INTO core.devices (device_id, family_id, device_type)
VALUES ('RFGL803M99V', 'D-01', 'watch')
ON CONFLICT (device_id) DO NOTHING;

-- Placeholder secrets. Real bcrypt hashes come when auth is built.
INSERT INTO core.accounts (account_id, role, family_id, secret_hash)
VALUES ('D-01',        'caregiver', 'D-01', 'placeholder-not-a-hash'),
       ('staff-tope',  'admin',     NULL,   'placeholder-not-a-hash')
ON CONFLICT (account_id) DO NOTHING;

INSERT INTO episodes.episode_labels (family_id, text, position)
SELECT 'D-01', t.text, t.pos
FROM (VALUES ('Overwhelmed', 1), ('Frustrated', 2), ('Too loud', 3)) AS t(text, pos)
WHERE NOT EXISTS (
    SELECT 1 FROM episodes.episode_labels WHERE family_id = 'D-01'
);

COMMIT;
