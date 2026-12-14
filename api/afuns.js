// Server-side relay: the game-stats request is made by Vercel, so the admin's own IP is never sent to the stats provider.
export default async function handler(req, res) {
  const pid = String(req.query.pid || "");
  if (!/^\d{5,12}$/.test(pid)) return res.status(400).json({ error: "bad pid" });
  try {
    const r = await fetch(`https://yx.dmzgame.com/intl_warpath/pid_detail?pid=${pid}&page=1&perPage=60`);
    if (!r.ok) return res.status(502).json({ error: "upstream " + r.status });
    const j = await r.json();
    res.setHeader("Cache-Control", "s-maxage=3600");
    return res.status(200).json(j);
  } catch (e) {
    return res.status(502).json({ error: "upstream unreachable" });
  }
}
