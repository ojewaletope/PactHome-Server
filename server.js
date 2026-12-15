import express from "express";
import pg from "pg";
import "dotenv/config";

// One pool for the process, as in the Regulation App.
const pool = new pg.Pool({ connectionString: process.env.DATABASE_URL });

const app = express();
// A 600-row batch is roughly 90 KB, uncomfortably close to the 100 KB default.
app.use(express.json({ limit: "8mb" }));

app.get("/api/health", async (_req, res) => {
  const { rows } = await pool.query("select now() as now");
  res.json({ ok: true, now: rows[0].now });
});

/** Row counts, so an overnight run can be checked without opening psql. */
app.get("/api/stats", async (_req, res) => {
  const { rows } = await pool.query(`
    select
      (select count(*) from episodes.marks)    as marks,
      (select count(*) from signals.uploads)   as uploads,
      (select count(*) from signals.samples)   as samples,
      (select max(recorded_at) from signals.samples) as latest_sample,
      (select count(*) from signals.samples where eda_us is not null)         as with_eda,
      (select count(*) from signals.samples where heart_rate_bpm is not null) as with_hr,
      (select count(*) from signals.samples where skin_temp_c is not null)    as with_temp
  `);
  res.json(rows[0]);
});

/**
 * A press from a device.
 *
 * The id is generated on the device, so this endpoint is safe to call twice.
 * A repeat is not discarded, though: the phone sends a mark the moment the
 * button is pressed and sends it again once the caregiver has added a label
 * or a note, so a second POST for the same id merges the new detail in.
 *
 * Only label_id and signs can be changed that way. pressed_at, source and
 * device_id stay as first written, because pressed_at is what every episode
 * window is anchored to and a later message must never move it.
 */
app.post("/api/marks", async (req, res) => {
  const b = req.body ?? {};
  if (!b.mark_id || !b.device_id || !b.pressed_at) {
    return res
      .status(400)
      .json({ error: "mark_id, device_id and pressed_at are required" });
  }

  // Resolve the device to a family rather than trusting the client to say.
  const dev = await pool.query(
    `select family_id from core.devices
      where device_id = $1 and unpaired_at is null`,
    [b.device_id],
  );
  if (dev.rowCount === 0) {
    return res.status(404).json({ error: "device not paired" });
  }

  const result = await pool.query(
    `insert into episodes.marks as m
         (mark_id, family_id, source, device_id, pressed_at, reported_lag, label_id, signs)
     values ($1, $2, $3, $4, to_timestamp($5::bigint / 1000.0), $6, $7, $8)
     on conflict (mark_id) do update set
       label_id = coalesce(excluded.label_id, m.label_id),
       signs    = coalesce(excluded.signs,    m.signs)
     returning (xmax = 0) as inserted`,
    [
      b.mark_id,
      dev.rows[0].family_id,
      b.source ?? "watch",
      b.device_id,
      b.pressed_at,
      b.reported_lag ?? null,
      b.label_id ?? null,
      b.signs ?? null,
    ],
  );

  // rowCount is always 1 now that a conflict updates rather than doing
  // nothing. xmax is zero on a freshly inserted row and non-zero on one that
  // was updated, which is the only way left to tell the two apart.
  const inserted = result.rows[0]?.inserted === true;

  res.json({
    ok: true,
    stored: inserted, // a mark the server had not seen before
    updated: !inserted, // an existing mark that just gained a label or notes
    duplicate: !inserted, // kept so the watch's existing handling still reads
  });
});

/**
 * A batch of per-second samples.
 *
 * Idempotent twice over. signals.uploads has a UNIQUE sha256, so the same
 * batch arriving again is recognised and does no work; signals.samples is
 * keyed on (family_id, recorded_at), so overlapping batches cannot duplicate
 * a second. Both matter because the watch cannot tell a lost response from a
 * lost request, and retries rather than risk losing data.
 *
 * The whole batch is one transaction: either the upload row and its samples
 * are both there, or neither is.
 */
app.post("/api/samples", async (req, res) => {
  const b = req.body ?? {};
  if (
    !b.device_id ||
    !b.sha256 ||
    !Array.isArray(b.rows) ||
    b.rows.length === 0
  ) {
    return res.status(400).json({
      error: "device_id, sha256 and a non-empty rows array are required",
    });
  }

  const client = await pool.connect();
  try {
    await client.query("begin");

    const dev = await client.query(
      `select family_id from core.devices
        where device_id = $1 and unpaired_at is null`,
      [b.device_id],
    );
    if (dev.rowCount === 0) {
      await client.query("rollback");
      return res.status(404).json({ error: "device not paired" });
    }
    const family = dev.rows[0].family_id;

    const up = await client.query(
      `insert into signals.uploads
           (device_id, family_id, sha256, batch_start, batch_end)
       values ($1, $2, $3,
               to_timestamp($4::bigint / 1000.0),
               to_timestamp($5::bigint / 1000.0))
       on conflict (sha256) do nothing
       returning upload_id`,
      [b.device_id, family, b.sha256, b.batch_start, b.batch_end],
    );

    if (up.rowCount === 0) {
      await client.query("commit");
      return res.json({
        ok: true,
        duplicate: true,
        received: b.rows.length,
        inserted: 0,
      });
    }
    const uploadId = up.rows[0].upload_id;

    const n = (v) => (v === undefined || v === null ? null : v);
    const i = (v) => (v === undefined || v === null ? null : Math.round(v));

    const ins = await client.query(
      `with incoming as (
         select t, e, es, h, hs, sc, ss, m
           from unnest($2::bigint[], $3::real[], $4::smallint[], $5::smallint[],
                       $6::smallint[], $7::real[], $8::smallint[], $9::real[])
                  as u(t, e, es, h, hs, sc, ss, m)
       ), merged as (
         select t, max(e) e, max(es) es, max(h) h, max(hs) hs,
                max(sc) sc, max(ss) ss, max(m) m
           from incoming group by t
       )
       insert into signals.samples as s
           (family_id, recorded_at, eda_us, eda_status, heart_rate_bpm,
            hr_status, skin_temp_c, skin_temp_status, movement_g, upload_id)
       select $1, to_timestamp(t / 1000.0), e, es, h, hs, sc, ss, m, $10
         from merged
       on conflict (family_id, recorded_at) do update set
         eda_us           = coalesce(s.eda_us,           excluded.eda_us),
         eda_status       = coalesce(s.eda_status,       excluded.eda_status),
         heart_rate_bpm   = coalesce(s.heart_rate_bpm,   excluded.heart_rate_bpm),
         hr_status        = coalesce(s.hr_status,        excluded.hr_status),
         skin_temp_c      = coalesce(s.skin_temp_c,      excluded.skin_temp_c),
         skin_temp_status = coalesce(s.skin_temp_status, excluded.skin_temp_status),
         movement_g       = coalesce(s.movement_g,       excluded.movement_g)`,
      [
        family,
        b.rows.map((r) => r.recorded_at),
        b.rows.map((r) => n(r.eda_us)),
        b.rows.map((r) => i(r.eda_status)),
        b.rows.map((r) => i(r.heart_rate_bpm)),
        b.rows.map((r) => i(r.hr_status)),
        b.rows.map((r) => n(r.skin_temp_c)),
        b.rows.map((r) => i(r.skin_temp_status)),
        b.rows.map((r) => n(r.movement_g)),
        uploadId,
      ],
    );

    await client.query("commit");
    res.json({
      ok: true,
      upload_id: uploadId,
      received: b.rows.length,
      inserted: ins.rowCount,
    });
  } catch (e) {
    await client.query("rollback").catch(() => {});
    throw e;
  } finally {
    client.release();
  }
});

app.use((err, _req, res, _next) => {
  console.error(err);
  res.status(500).json({ error: "server error" });
});

const port = Number(process.env.PORT) || 3001;
app.listen(port, "0.0.0.0", () =>
  console.log(`PACT server on http://0.0.0.0:${port}`),
);
