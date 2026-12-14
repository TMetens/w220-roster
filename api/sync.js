// Server-side game-stats sync (afuns.cc). Requests to the stats provider come from Vercel, never from players' or admins' devices.
// GET  /api/sync            -> full sync (daily Vercel Cron, needs Authorization: Bearer CRON_SECRET)
// POST /api/sync {token}    -> refresh one player's stats, using his personal edit token
export const config = { maxDuration: 60 };

const SB_URL = "https://eexnvvkafteqemezhjpw.supabase.co";
const SB_KEY = "sb_publishable_hYMFA9kbn0HPd6CYlnkGUA_bCyyi-zn";

async function rpc(fn, args) {
  const r = await fetch(`${SB_URL}/rest/v1/rpc/${fn}`, {
    method: "POST", headers: { apikey: SB_KEY, "Content-Type": "application/json" }, body: JSON.stringify(args) });
  const t = await r.text();
  if (!r.ok) throw new Error(t);
  return t ? JSON.parse(t) : null;
}
async function fetchStats(gid) {
  const r = await fetch(`https://yx.dmzgame.com/intl_warpath/pid_detail?pid=${gid}&page=1&perPage=60`);
  if (!r.ok) return [];
  const j = await r.json();
  return (j && j.Data || []).map(d => ({ game_id: String(d.pid), day: String(d.day).replace(/(\d{4})(\d{2})(\d{2})/, "$1-$2-$3"),
    nick: d.nick, alliance: d.gnick, power: d.power, max_power: d.maxpower, kills: d.sumkill, deaths: d.die, score: d.score }));
}

export default async function handler(req, res) {
  const SYNC = process.env.SYNC_TOKEN;
  if (!SYNC) return res.status(500).json({ error: "not configured" });
  try {
    if (req.method === "POST") {
      const body = typeof req.body === "string" ? JSON.parse(req.body || "{}") : (req.body || {});
      const token = String(body.token || "");
      if (!/^[0-9a-f-]{36}$/i.test(token)) return res.status(400).json({ error: "bad token" });
      const prof = await rpc("get_my_profile", { p_token: token });
      if (!prof || !/^\d{5,12}$/.test(prof.game_id || "")) return res.status(400).json({ error: "no game id" });
      const rows = await fetchStats(prof.game_id);
      if (!rows.length) return res.status(200).json({ found: false });
      await rpc("admin_store_stats", { p_token: SYNC, p_rows: rows });
      return res.status(200).json({ found: true, latest: rows[0] });
    }
    if (req.headers.authorization !== `Bearer ${process.env.CRON_SECRET}`) return res.status(401).json({ error: "unauthorized" });
    const pr = await fetch(`${SB_URL}/rest/v1/players?select=game_id&game_id=not.is.null`, { headers: { apikey: SB_KEY } }).then(r => r.json());
    const ids = [...new Set(pr.map(p => p.game_id).filter(g => /^\d{5,12}$/.test(g)))];
    let found = 0;
    for (let i = 0; i < ids.length; i += 5) {
      const batch = await Promise.all(ids.slice(i, i + 5).map(g => fetchStats(g).catch(() => [])));
      const rows = batch.flat();
      found += batch.filter(b => b.length).length;
      if (rows.length) await rpc("admin_store_stats", { p_token: SYNC, p_rows: rows });
    }
    return res.status(200).json({ players: ids.length, found });
  } catch (e) {
    return res.status(502).json({ error: "sync failed" });
  }
}
