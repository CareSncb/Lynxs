// LynxDash News — robot Cloudflare
// Toutes les 5 minutes : lit les sources, garde ce qui parle de gyroroues, traduit en français
// (Workers AI), envoie les rumeurs et nouveaux modèles en notification ntfy, et publie la liste
// sur /news.json pour l'appli. On ne garde que le titre, un court résumé, la source et le lien.

const SOURCES = [
  { name: "Forum electricunicycle.org", url: "https://forum.electricunicycle.org/discover/all.xml/" },
  { name: "Reddit r/ElectricUnicycle", url: "https://www.reddit.com/r/ElectricUnicycle/new/.rss" },
  { name: "Google Actu", url: "https://news.google.com/rss/search?q=gyroroue&hl=fr&gl=BE&ceid=BE:fr", google: true },
  { name: "Google News", url: "https://news.google.com/rss/search?q=%22electric+unicycle%22&hl=en-US&gl=US&ceid=US:en", google: true },
  { name: "Google News", url: "https://news.google.com/rss/search?q=Begode+OR+Leaperkim+OR+%22Veteran+Sherman%22+OR+Kingsong+OR+%22InMotion+V%22+OR+Nosfet+OR+%22Extreme+Bull%22+unicycle&hl=en-US&gl=US&ceid=US:en", google: true, filter: true },
  { name: "Electrek", url: "https://electrek.co/feed/", filter: true },
];

const BRANDS = ["Begode", "Gotway", "Leaperkim", "Veteran", "InMotion", "KingSong", "Extreme Bull", "Nosfet", "Ninebot"];
const EUC_WORDS = ["unicycle", "gyroroue", "monowheel", "monoroue", "euc", "eenwieler", ...BRANDS.map(b => b.toLowerCase())];

const has = (t, words) => words.some(w => t.includes(w));

function classify(text) {
  const t = " " + text.toLowerCase() + " ";
  if (has(t, ["recall", "rappel de", "rappel produit", "safety notice", "safety warning", "safety issue", "cut-out", "cutout",
              "caught fire", "battery fire", " fire ", "incendie", "prend feu", "défaut", "defect", "do not update",
              "ne pas mettre à jour", "dangerous", "dangereux", "faulty", "défectueu"])) return "recall";
  if (has(t, ["leak", "rumor", "rumour", "teaser", "tease", "prototype", "spotted", "upcoming", "coming soon", "sneak peek",
              "rumeur", "fuite", "bientôt", "prochain", "render", "insider"])) return "rumor";
  if (has(t, ["firmware", "update", "mise à jour", "fw "])) return "firmware";
  if (has(t, ["launch", "announce", "unveil", "release", "new model", "pre-order", "preorder", "pre order", "now available",
              "officially", "lancement", "nouveau", "nouvelle", "annonce", "dévoile", "précommande"])) return "launch";
  if (has(t, ["sale", "discount", "black friday", "deal", "coupon", "promo", "soldes", "réduction"])) return "deal";
  return "other";
}
const LABEL = { recall: "Rappel sécurité", rumor: "Rumeur", launch: "Nouveau modèle", firmware: "Firmware", deal: "Promo", other: "Actu" };

const brandIn = text => BRANDS.find(b => text.toLowerCase().includes(b.toLowerCase())) || null;

function clean(s) {
  s = (s || "").replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g, "$1").replace(/<[^>]+>/g, " ");
  const ent = { "&amp;": "&", "&quot;": '"', "&#39;": "'", "&apos;": "'", "&lt;": "<", "&gt;": ">", "&nbsp;": " ", "&#32;": " " };
  s = s.replace(/&(amp|quot|#39|apos|lt|gt|nbsp|#32);/g, m => ent[m] || m).replace(/\s+/g, " ").trim();
  if (s.startsWith("submitted by")) return "";
  return s.length > 220 ? s.slice(0, 220) + "…" : s;
}

function tag(block, name) {
  const m = block.match(new RegExp(`<${name}(?:\\s[^>]*)?>([\\s\\S]*?)</${name}>`, "i"));
  return m ? m[1] : "";
}

function parseFeed(xml) {
  const out = [];
  const blocks = xml.match(/<item[\s>][\s\S]*?<\/item>|<entry[\s>][\s\S]*?<\/entry>/gi) || [];
  for (const b of blocks) {
    let link = clean(tag(b, "link"));
    if (!link) { const m = b.match(/<link[^>]*href="([^"]+)"/i); if (m) link = m[1].replace(/&amp;/g, "&"); }
    const title = clean(tag(b, "title"));
    const summary = clean(tag(b, "description") || tag(b, "summary") || tag(b, "content"));
    const date = clean(tag(b, "pubDate") || tag(b, "published") || tag(b, "updated") || tag(b, "dc:date"));
    if (title && link) out.push({ title, link, summary, date });
  }
  return out;
}

const looksFrench = s => {
  const t = " " + s.toLowerCase() + " ";
  return [" le ", " la ", " les ", " des ", " une ", " est ", " pour ", " avec ", " du ", "é", "è", "à "].filter(w => t.includes(w)).length >= 2;
};

async function toFrench(env, text) {
  if (!text || looksFrench(text)) return text;
  try {
    const r = await env.AI.run("@cf/meta/m2m100-1.2b", { text, source_lang: "english", target_lang: "french" });
    return r?.translated_text || text;
  } catch { return text; }
}

const key = t => t.toLowerCase().replace(/[^a-z0-9]/g, "").slice(0, 60);

async function collect(env) {
  const list = JSON.parse((await env.NEWS.get("items")) || "[]");
  const seenIDs = new Set(list.map(i => i.id));
  const seenTitles = new Set(list.map(i => key(i.title)));
  const firstRun = list.length === 0;
  const cutoff = Date.now() - 60 * 86400e3;
  const fresh = [];

  const feeds = await Promise.all(SOURCES.map(async src => {
    try {
      const r = await fetch(src.url, { headers: { "User-Agent": "LynxDash-News/1.0 (lecteur RSS; gyrocare.be)" }, cf: { cacheTtl: 120 } });
      return r.ok ? { src, items: parseFeed(await r.text()) } : { src, items: [] };
    } catch { return { src, items: [] }; }
  }));

  for (const { src, items } of feeds) {
    for (const raw of items) {
      let title = raw.title, source = src.name;
      if (src.google) {
        const i = title.lastIndexOf(" - ");
        if (i > 0) { source = title.slice(i + 3); title = title.slice(0, i); }
      }
      const summary = src.google ? "" : raw.summary;
      const all = title + " " + summary;
      if (src.filter && !has(all.toLowerCase(), EUC_WORDS)) continue;
      const date = Date.parse(raw.date) || Date.now();
      if (date < cutoff || seenIDs.has(raw.link) || seenTitles.has(key(title))) continue;
      seenIDs.add(raw.link); seenTitles.add(key(title));
      fresh.push({ id: raw.link, title, summary, source, date: date / 1000, tag: classify(all), brand: brandIn(all) });
    }
  }

  // Traduction (au plus 40 par passage pour rester dans le quota gratuit)
  for (const it of fresh.slice(0, 40)) {
    it.titleFR = await toFrench(env, it.title);
    it.summaryFR = it.summary ? await toFrench(env, it.summary) : "";
  }

  // Notifications : rumeurs et nouveaux modèles (pas au tout premier passage)
  if (!firstRun) {
    const important = fresh.filter(i => i.tag === "recall" || i.tag === "rumor" || i.tag === "launch").slice(0, 6);
    for (const it of important) {
      const head = `${it.tag === "rumor" ? "🤫" : it.tag === "recall" ? "⚠️" : "🆕"} ${LABEL[it.tag]}${it.brand ? " · " + it.brand : ""}`;
      await fetch("https://ntfy.sh/", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ topic: env.NTFY_TOPIC, title: head, message: `${it.titleFR || it.title}\n${it.source}`,
                               click: it.id, tags: ["unicycle"] }),
      }).catch(() => {});
    }
  }

  const merged = [...fresh, ...list]
    .filter(i => i.date * 1000 > Date.now() - 90 * 86400e3)
    .sort((a, b) => b.date - a.date)
    .slice(0, 300);
  await env.NEWS.put("items", JSON.stringify(merged));
  await env.NEWS.put("updated", String(Date.now()));
  return fresh.length;
}

export default {
  async scheduled(event, env, ctx) {
    ctx.waitUntil(collect(env));
  },
  async fetch(req, env) {
    const url = new URL(req.url);
    const cors = { "Access-Control-Allow-Origin": "*", "Content-Type": "application/json; charset=utf-8" };
    if (url.pathname === "/news.json") {
      const items = (await env.NEWS.get("items")) || "[]";
      return new Response(`{"updated":${(await env.NEWS.get("updated")) || 0},"topic":"${env.NTFY_TOPIC}","items":${items}}`, { headers: cors });
    }
    if (url.pathname === "/run") {
      const n = await collect(env);
      return new Response(JSON.stringify({ nouveautes: n }), { headers: cors });
    }
    return new Response("LynxDash News — /news.json", { headers: { "Content-Type": "text/plain; charset=utf-8" } });
  },
};
