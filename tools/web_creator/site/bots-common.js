// Shared helpers for the world bot pages (bots.html, bot.html).
(function () {
  const CATEGORY_LABELS = {
    lifecycle: "Life",
    level:     "Level up",
    death:     "Defeat",
    combat:    "Combat",
    gear:      "Gear",
    magic:     "Magic",
    item:      "Items",
    job:       "Jobs",
    party:     "Party",
    travel:    "Travel",
    nm:        "Notorious",
    shop:      "Shopping",
    quest:     "Quests",
    mission:   "Missions",
    craft:     "Crafting",
  };

  function esc(s) {
    return String(s == null ? "" : s).replace(/[&<>"']/g, c => ({
      "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;",
    }[c]));
  }

  function setText(id, text) {
    const el = document.getElementById(id);
    if (el) el.textContent = text;
  }

  async function getJson(path) {
    const base = (window.MIMIC_API_BASE || "").replace(/\/$/, "");
    const r = await fetch(base + path, { headers: { Accept: "application/json" } });
    if (!r.ok) throw new Error("HTTP " + r.status);
    return r.json();
  }

  // Unix seconds -> "just now", "5 minutes ago", "2 days ago".
  function ago(ts) {
    if (!ts) return "";
    const seconds = Math.max(0, Math.floor(Date.now() / 1000) - ts);
    const units = [["day", 86400], ["hour", 3600], ["minute", 60]];
    for (const [unit, size] of units) {
      if (seconds >= size) {
        const n = Math.floor(seconds / size);
        return `${n} ${unit}${n === 1 ? "" : "s"} ago`;
      }
    }
    return "just now";
  }

  function refreshTimes(root) {
    root.querySelectorAll("time[data-ts]").forEach(t => {
      t.textContent = ago(Number(t.dataset.ts));
    });
  }

  // Face portrait (the site's /face-icon route), falling back to the initial.
  function avatar(bot, cls) {
    const initial = esc((bot.name || "?").charAt(0));
    if (bot.race && bot.face != null) {
      return `<span class="${cls}"><img src="/face-icon/${bot.race}/${bot.face}" alt="" loading="lazy"
        onerror="this.replaceWith(Object.assign(document.createElement('span'), {className: 'avatar-initial', textContent: '${initial}'}))"></span>`;
    }
    return `<span class="${cls}"><span class="avatar-initial">${initial}</span></span>`;
  }

  function categoryLabel(category) {
    return CATEGORY_LABELS[category] || (category ? category.charAt(0).toUpperCase() + category.slice(1) : "");
  }

  // An event's sentence, with the bot's name (when it leads) linking to its page.
  function linkName(e) {
    const message = String(e.message || "");
    if (e.name && message.startsWith(e.name)) {
      return `<a class="feed-name" href="bot.html?id=${e.charid}">${esc(e.name)}</a>${esc(message.slice(e.name.length))}`;
    }
    return esc(message);
  }

  // Achievement rarities (bots.py RARITIES), lowest first, with display names.
  const RARITIES = ["common", "uncommon", "rare", "exceptional", "relic", "mythic"];
  const RARITY_LABELS = { common: "Common", uncommon: "Uncommon", rare: "Rare", exceptional: "Exceptional", relic: "Relic", mythic: "Mythic" };

  // A title, coloured by its rarity; relic and mythic titles get flair.
  function titleHtml(title, rarity, cls) {
    if (!title) return "";
    const r = RARITIES.includes(rarity) ? rarity : "common";
    const flair = r === "mythic" ? " has-flair has-sparkle" : r === "relic" ? " has-flair" : "";
    return `<span class="r-title r-${r}${flair}${cls ? " " + cls : ""}" title="${RARITY_LABELS[r]} title">${esc(title)}</span>`;
  }

  // Its allegiance, in the nation's colour (San d'Oria red, Bastok blue, Windurst green).
  const NATION_KEYS = { "San d'Oria": "sandoria", "Bastok": "bastok", "Windurst": "windurst" };
  function nationChip(nation) {
    if (!nation) return "";
    return `<span class="nation-chip nation-${NATION_KEYS[nation] || "other"}" title="Allegiance: ${esc(nation)}">${esc(nation)}</span>`;
  }

  // ── Following: the bots this viewer follows, kept in their browser ────────
  const FOLLOW_KEY = "mimic.following", FOLLOW_MAX = 30;
  function follows() {
    try {
      const v = JSON.parse(localStorage.getItem(FOLLOW_KEY) || "[]");
      return Array.isArray(v) ? v.filter(Number.isInteger) : [];
    } catch (_) { return []; }
  }
  function isFollowing(id) { return follows().includes(Number(id)); }
  function toggleFollow(id) {
    id = Number(id);
    let list = follows();
    list = list.includes(id) ? list.filter(x => x !== id) : [id, ...list].slice(0, FOLLOW_MAX);
    try { localStorage.setItem(FOLLOW_KEY, JSON.stringify(list)); } catch (_) {}
    document.querySelectorAll(`[data-follow="${id}"]`).forEach(paintFollow);
    document.dispatchEvent(new CustomEvent("mimic:following", { detail: list }));
    return list.includes(id);
  }
  function paintFollow(btn) {
    const on = isFollowing(btn.dataset.follow);
    btn.classList.toggle("is-following", on);
    btn.setAttribute("aria-pressed", on ? "true" : "false");
    btn.innerHTML = on ? "&#9733; Following" : "&#9734; Follow";
    btn.title = on ? "Stop following" : "Follow to keep track of them on the Adventurers and Chronicle pages";
  }
  function followButton(id, cls) {
    const on = isFollowing(id);
    return `<button type="button" class="btn btn-ghost follow-btn${on ? " is-following" : ""} ${cls || ""}" data-follow="${Number(id)}"
      aria-pressed="${on}">${on ? "&#9733; Following" : "&#9734; Follow"}</button>`;
  }
  document.addEventListener("click", ev => {
    const b = ev.target.closest("[data-follow]");
    if (!b) return;
    ev.preventDefault();
    toggleFollow(b.dataset.follow);
  });

  // The "Following" strip (bots.html, chronicle.html): where each followed bot
  // is and the last thing of note it did. Hidden when following no one.
  function followStrip(el) {
    if (!el) return;
    async function draw() {
      const ids = follows();
      if (!ids.length) { el.hidden = true; el.innerHTML = ""; return; }
      let bots = [];
      try { bots = (await getJson(`/api/bots/following?ids=${ids.join(",")}`)).bots || []; } catch (_) { return; }
      if (!bots.length) { el.hidden = true; return; }
      bots.sort((a, b) => (b.online - a.online) || ((b.latest || {}).ts || 0) - ((a.latest || {}).ts || 0));
      el.hidden = false;
      el.innerHTML = `<div class="follow-strip-head"><h2 class="section-label">Following</h2>
          <span class="follow-strip-note">${bots.filter(b => b.online).length} of ${bots.length} online</span></div>
        <div class="follow-cards">${bots.map(b => `
          <a class="follow-card${b.online ? " is-online" : ""}" href="${b.online ? "watch" : "bot"}.html?id=${b.charid}">
            ${avatar(b, "follow-av")}
            <span class="follow-body">
              <span class="follow-name">${esc(b.name)} <span class="follow-lv">Lv ${b.level} ${esc(b.job)}</span></span>
              <span class="follow-where">${b.online ? `<span class="follow-on"></span>${esc(b.zone)}` : "Offline"}</span>
              ${b.doing ? `<span class="follow-doing">${esc(b.doing.message)}</span>` : ""}
              ${b.latest ? `<span class="follow-latest">${esc(b.latest.message)} · <time data-ts="${b.latest.ts}">${ago(b.latest.ts)}</time></span>` : ""}
            </span>
          </a>`).join("")}</div>`;
    }
    draw();
    document.addEventListener("mimic:following", draw);
    setInterval(() => { if (!document.hidden) draw(); }, 60000);
  }

  window.MimicBots = { esc, setText, getJson, ago, refreshTimes, avatar, categoryLabel, linkName, CATEGORY_LABELS,
                       RARITIES, RARITY_LABELS, titleHtml, nationChip,
                       follows, isFollowing, toggleFollow, followButton, followStrip };
})();
