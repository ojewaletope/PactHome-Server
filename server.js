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
      (select count(*) from signals.eda)        as eda_rows,
      (select count(*) from signals.heart_rate) as hr_rows,
      (select count(*) from signals.skin_temp)  as temp_rows,
      (select count(*) from signals.movement)   as movement_rows,
      (select count(*) from signals.wear_events)    as wear_events,
      (select count(*) from signals.tracker_events) as tracker_events
  `);
  res.json(rows[0]);
});

/**
 * The labels a device may offer when marking.
 *
 * Two queries rather than one join, so an unpaired device is a 404 while a
 * paired device with no labels is an empty list. "This watch is not enrolled"
 * and "this family has not set labels up yet" are different problems and
 * should not look identical from the watch.
 *
 * The family comes from core.devices, never from the caller. Row-level
 * security is not in force yet — the API still connects as a superuser — so
 * the family filter in the second query is the only thing scoping this result.
 *
 * Retired labels are excluded. A retired label must still resolve for marks
 * that already reference it, but it must not be offered for new ones.
 */
app.get("/api/labels", async (req, res) => {
  const deviceId = req.query.device_id;
  if (!deviceId) return res.status(400).json({ error: "device_id required" });

  const dev = await pool.query(
    `select family_id from core.devices
      where device_id = $1 and unpaired_at is null`,
    [deviceId],
  );
  if (dev.rowCount === 0) {
    return res.status(404).json({ error: "device not paired" });
  }

  const family = dev.rows[0].family_id;
  const { rows } = await pool.query(
    `select label_id, text, position
       from episodes.episode_labels
      where family_id = $1 and retired_at is null
      order by position`,
    [family],
  );
  res.json({ ok: true, family_id: family, labels: rows });
});

/**
 * A press from a device.
 *
 * The id is generated on the device, so a re-send is a no-op rather than a
 * duplicate episode.
 *
 * A mark cannot be completed after it is written: episodes.marks carries an
 * append-only trigger, so an attempt to fill in a label later raises rather
 * than updating. The device must therefore send the label and signs in the
 * first and only POST.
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
    `insert into episodes.marks
         (mark_id, family_id, source, device_id, pressed_at, reported_lag, label_id, signs)
     values ($1, $2, $3, $4, to_timestamp($5::bigint / 1000.0), $6, $7, $8)
     on conflict (mark_id) do nothing`,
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

  res.json({
    ok: true,
    stored: result.rowCount === 1,
    duplicate: result.rowCount === 0,
  });
});

/**
 * A batch of per-second samples, fanned out to one table per stream.
 *
 * Each stream is written when it arrives, so a late EDA batch never touches a
 * row that is already there. signals.samples is a view that joins the four by
 * second; nothing in this file writes to it.
 *
 * Idempotent twice over. signals.uploads has a UNIQUE sha256, so the same batch
 * arriving again does no work; each stream table is keyed on
 * (family_id, recorded_at), so overlapping batches cannot duplicate a second.
 * Both matter because the watch cannot tell a lost response from a lost
 * request, and retries rather than risk losing data.
 *
 * Two things repeat in all four inserts and are deliberate:
 *
 *   floor(t / 1000.0)   the second is floored here as well as on the watch, so
 *                       an older build cannot write a sub-second row that the
 *                       view would then show as two rows for one second.
 *
 *   v is not null or    the status is kept even when the reading is null. EDA
 *   s is not null       status -5 and HR status -3 are how the rollup detects
 *                       off-wrist, and those rows usually carry no value at
 *                       all. Filtering on the value alone would throw the wear
 *                       signal away and score off-wrist time as valid.
 */

/**
 * Wear and tracker events. They ride out with a sample batch but are not part
 * of its sha256, so a resend can carry events the first attempt never had.
 * Called on the normal path and on a duplicate, because the watch advances all four of its cursors
 *  on a 200 either way — anything skipped here is lost.
 */
async function insertSideChannels(client, b, family, uploadId, inserted) {
  if (Array.isArray(b.wear) && b.wear.length > 0) {
    inserted.wear_events = (
      await client.query(
        `insert into signals.wear_events (family_id, at, on_body, upload_id)
         select $1, to_timestamp(a::bigint / 1000.0), o, $4
           from unnest($2::bigint[], $3::boolean[]) as u(a, o)
         on conflict (family_id, at) do nothing`,
        [
          family,
          b.wear.map((x) => x.at),
          b.wear.map((x) => !!x.on_body),
          uploadId,
        ],
      )
    ).rowCount;
  }
  if (Array.isArray(b.tracker_events) && b.tracker_events.length > 0) {
    inserted.tracker_events = (
      await client.query(
        `insert into signals.tracker_events (family_id, at, tracker, state, reason)
         select $1, to_timestamp(a::bigint / 1000.0), t, s, r
           from unnest($2::bigint[], $3::text[], $4::text[], $5::text[]) as u(a, t, s, r)
         on conflict do nothing`,
        [
          family,
          b.tracker_events.map((x) => x.at),
          b.tracker_events.map((x) => x.tracker),
          b.tracker_events.map((x) => x.state),
          b.tracker_events.map((x) => x.reason),
        ],
      )
    ).rowCount;
  }
  if (Array.isArray(b.ibi) && b.ibi.length > 0) {
    // Beats written by a watch build older than delivered_at carry no delivery
    // stamp, and that column is half the primary key now. Inserting them would
    // fail the whole batch; dropping them quietly would lose them while the
    // watch advanced its cursor regardless. So they are counted and reported
    // back, which is the only way anyone finds out.
    const stamped = b.ibi.filter((x) => Number.isFinite(x.delivered_at));
    const unstamped = b.ibi.length - stamped.length;
    if (unstamped > 0) inserted.ibi_no_delivery_stamp = unstamped;
    if (stamped.length > 0) {
      inserted.ibi = (
        await client.query(
          `with incoming as (
             select distinct on (d, q) d, q, a, v, s
               from unnest($2::bigint[], $3::int[], $4::bigint[], $5::int[], $6::int[])
                    as u(d, q, a, v, s)
              where v between 0 and 32767
              order by d, q
           )
           insert into signals.ibi (family_id, delivered_at, seq, beat_at, ibi_ms, ibi_status)
           select $1, to_timestamp(d::bigint / 1000.0), q,
                  to_timestamp(a::bigint / 1000.0), v, s from incoming
           on conflict (family_id, delivered_at, seq) do nothing`,
          [
            family,
            stamped.map((x) => x.delivered_at),
            stamped.map((x) => x.seq),
            stamped.map((x) => x.at),
            stamped.map((x) => x.ibi_ms),
            stamped.map((x) => (x.status === undefined ? null : x.status)),
          ],
        )
      ).rowCount;
    }
  }
}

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

    let uploadId;
    if (up.rowCount === 0) {
      const prior = await client.query(
        `select upload_id from signals.uploads where sha256 = $1`,
        [b.sha256],
      );
      uploadId = prior.rows[0]?.upload_id ?? null;
      const dup = {};
      if (uploadId !== null) {
        await insertSideChannels(client, b, family, uploadId, dup);
      }
      await client.query("commit");
      return res.json({
        ok: true,
        duplicate: true,
        received: b.rows.length,
        inserted: dup,
      });
    }
    uploadId = up.rows[0].upload_id;

    const n = (v) => (v === undefined || v === null ? null : v);
    const i = (v) => (v === undefined || v === null ? null : Math.round(v));

    const at = b.rows.map((r) => r.recorded_at);
    const eda = b.rows.map((r) => n(r.eda_us));
    const edaS = b.rows.map((r) => i(r.eda_status));
    const hr = b.rows.map((r) => i(r.heart_rate_bpm));
    const hrS = b.rows.map((r) => i(r.hr_status));
    const temp = b.rows.map((r) => n(r.skin_temp_c));
    const tempS = b.rows.map((r) => i(r.skin_temp_status));
    const move = b.rows.map((r) => n(r.movement_g));

    const inserted = {};

    inserted.eda = (
      await client.query(
        `with incoming as (
         select floor(t / 1000.0) as sec, v, s
           from unnest($2::bigint[], $3::real[], $4::smallint[]) as u(t, v, s)
          where v is not null or s is not null
       ), merged as (
         select distinct on (sec) sec, v, s from incoming order by sec
       )
       insert into signals.eda (family_id, recorded_at, eda_us, eda_status, upload_id)
       select $1, to_timestamp(sec), v, s, $5 from merged
       on conflict (family_id, recorded_at) do nothing`,
        [family, at, eda, edaS, uploadId],
      )
    ).rowCount;

    inserted.heart_rate = (
      await client.query(
        `with incoming as (
         select floor(t / 1000.0) as sec, v, s
           from unnest($2::bigint[], $3::smallint[], $4::smallint[]) as u(t, v, s)
          where v is not null or s is not null
       ), merged as (
         select distinct on (sec) sec, v, s from incoming order by sec
       )
       insert into signals.heart_rate (family_id, recorded_at, heart_rate_bpm, hr_status, upload_id)
       select $1, to_timestamp(sec), v, s, $5 from merged
       on conflict (family_id, recorded_at) do nothing`,
        [family, at, hr, hrS, uploadId],
      )
    ).rowCount;

    inserted.skin_temp = (
      await client.query(
        `with incoming as (
         select floor(t / 1000.0) as sec, v, s
           from unnest($2::bigint[], $3::real[], $4::smallint[]) as u(t, v, s)
          where v is not null or s is not null
       ), merged as (
         select distinct on (sec) sec, v, s from incoming order by sec
       )
       insert into signals.skin_temp (family_id, recorded_at, skin_temp_c, skin_temp_status, upload_id)
       select $1, to_timestamp(sec), v, s, $5 from merged
       on conflict (family_id, recorded_at) do nothing`,
        [family, at, temp, tempS, uploadId],
      )
    ).rowCount;

    inserted.movement = (
      await client.query(
        `with incoming as (
         select floor(t / 1000.0) as sec, v
           from unnest($2::bigint[], $3::real[]) as u(t, v)
          where v is not null
       ), merged as (
         select distinct on (sec) sec, v from incoming order by sec
       )
       insert into signals.movement (family_id, recorded_at, movement_g, upload_id)
       select $1, to_timestamp(sec), v, $4 from merged
       on conflict (family_id, recorded_at) do nothing`,
        [family, at, move, uploadId],
      )
    ).rowCount;

    await insertSideChannels(client, b, family, uploadId, inserted);

    // Inside the transaction, so a batch either lands with its rollup rebuilt
    // or not at all.
    await client.query(`select signals.after_upload($1)`, [uploadId]);

    await client.query("commit");
    res.json({
      ok: true,
      upload_id: uploadId,
      received: b.rows.length,
      inserted,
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
