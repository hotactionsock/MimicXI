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

  // ── Shared Endgame Live Event & Sky Pop Vault widgets ──────────────────
  function phaseLabel(p) {
    return ({ prepping: "Prepping jobs", mustering: "Mustering", travelling: "Travelling together", fighting: "In combat" })[p] || p || "Active";
  }

  function watchEventCharId(ev) {
    const roster = ev && Array.isArray(ev.roster) ? ev.roster : [];
    if (!roster.length) return 0;
    const alive = roster.filter(m => m.status !== "dead" && m.status !== "offline");
    const pool = alive.length ? alive : roster;
    const tank = pool.find(m => m.role === "tank");
    return (tank || pool[0]).charid || 0;
  }

  function liveEventHtml(ev, opts) {
    const o = opts || {};
    if (!ev) return o.emptyHtml != null ? o.emptyHtml : `<div class="ls-eg-row"><span class="console-meta">No event active right now.</span></div>`;
    const roster = Array.isArray(ev.roster) ? ev.roster : [];
    const roles = ["tank", "healer", "support", "damage"];
    const roleLabels = { tank: "Tanks", healer: "Healers", support: "Support", damage: "Damage" };
    const byRole = o.compact ? "" : roles.map(r => {
      const list = roster.filter(m => (m.role || "damage") === r);
      if (!list.length) return "";
      return `<div class="ls-eg-row"><span class="ls-eg-label">${roleLabels[r]} (${list.length})</span> ${list.map(m =>
        `<span class="ls-eg-night"><a href="bot.html?id=${m.charid}">${esc(m.name)}</a> <span class="job-chip" data-job="${esc(m.main || "")}">${esc(m.main || "?")}${m.sub ? `/${esc(m.sub)}` : ""}</span>${m.guest ? ` <span class="console-meta">(guest)</span>` : m.ally ? ` <span class="console-meta">(ally)</span>` : ""} <span class="console-meta">${esc((m.status || "").replace("_", " "))}</span></span>`
      ).join(" ")}</div>`;
    }).join("");
    const rawGear = Array.isArray(ev.target_gear) ? ev.target_gear : [];
    const gear = rawGear.filter(g => Array.isArray(g.want) && g.want.length > 0);
    const gearHtml = gear.length ? `<div class="ls-eg-row"><span class="ls-eg-label">Target gear</span> ${gear.slice(0, o.compact ? 4 : 12).map(g =>
      `<span class="ls-eg-night"><strong>${esc(g.name)}</strong>${g.abjuration ? ` <span class="console-meta">(abj)</span>` : ""}: ${(Array.isArray(g.want) ? g.want : []).slice(0, 4).map(w =>
        `<a href="bot.html?id=${w.charid}">${esc(w.name)}</a>${w.sponsor ? ` <b>★</b>` : w.wish ? ` <b>♥</b>` : ""}`
      ).join(", ")}</span>`
    ).join(" ")}</div>` : "";
    const when = ev.phase === "fighting" ? "under way" : (ev.at > Date.now() / 1000 ? `in ${Math.max(1, Math.round((ev.at - Date.now() / 1000) / 60))} min` : "now");
    const watchId = watchEventCharId(ev);
    const watchBtn = watchId ? ` <a class="filter-chip" style="padding:2px 8px;font-size:0.78rem;margin-left:6px" href="watch.html?id=${watchId}" title="Open live camera on this event's leader">Watch &rarr;</a>` : "";
    const cheerKey = `${ev.ls_id || 0}:${ev.key || "event"}`;
    const cheerCount = (window._mimicCheers && window._mimicCheers[cheerKey]) || 0;
    const cheerBtn = ev.ls_id ? ` <button type="button" class="filter-chip" style="padding:2px 8px;font-size:0.78rem;margin-left:4px" data-cheer-ls="${Number(ev.ls_id)}" data-cheer-key="${esc(ev.key || "event")}" title="Cheer on this raid">&#128293; Cheer${cheerCount ? ` (${cheerCount})` : ""}</button>` : "";
    return `
      <div class="ls-eg-row">
        <strong>${esc(ev.name || ev.type)}</strong>
        <span class="party-tag is-called">${esc(phaseLabel(ev.phase))}</span>
        ${ev.zone_name ? `<span class="console-meta">in ${esc(ev.zone_name)}</span>` : ""}
        ${ev.phase === "mustering" && ev.muster_zone_name ? `<span class="console-meta">(mustering in ${esc(ev.muster_zone_name)})</span>` : ""}
        ${ev.ally ? `· with ${esc(ev.ally)}` : ev.ally_name ? `· with ${esc(ev.ally_name)}` : ""}
        · <span class="console-meta">${when} · ${roster.length || ev.called || 0} signed up${ev.gathered != null && roster.length ? ` (${ev.gathered}/${roster.length} ready)` : ""}</span>${watchBtn}${cheerBtn}
      </div>
      ${byRole}
      ${gearHtml}`;
  }

  // Global raid cheer button handler + initial cheer count hydration
  window._mimicCheers = window._mimicCheers || {};
  getJson("/api/endgame/cheers").then(d => {
    if (d && d.cheers) {
      window._mimicCheers = d.cheers;
      document.querySelectorAll("[data-cheer-ls]").forEach(btn => {
        const k = `${btn.dataset.cheerLs}:${btn.dataset.cheerKey}`;
        const n = window._mimicCheers[k] || 0;
        if (n) btn.innerHTML = `&#128293; Cheer (${n})`;
      });
    }
  }).catch(() => {});

  document.addEventListener("click", async ev => {
    const btn = ev.target.closest("[data-cheer-ls]");
    if (!btn) return;
    ev.preventDefault();
    const ls_id = Number(btn.dataset.cheerLs);
    const key = btn.dataset.cheerKey || "event";
    try {
      const base = (window.MIMIC_API_BASE || "").replace(/\/$/, "");
      const r = await fetch(base + "/api/endgame/cheer", {
        method: "POST",
        headers: { "Content-Type": "application/json", Accept: "application/json" },
        body: JSON.stringify({ ls_id, key }),
      });
      if (r.ok) {
        const d = await r.json();
        window._mimicCheers[d.key] = d.count;
        btn.classList.add("is-active");
        btn.innerHTML = `&#128293; Cheer (${d.count})`;
      }
    } catch (_) {}
  });

  function killCardsHtml(kills) {
    if (!kills || !kills.length) return `<p class="feed-empty">No recent boss kills recorded yet.</p>`;
    return `<div class="boards-grid">${kills.map(k => `
      <article class="board-card">
        <div style="display:flex;justify-content:space-between;align-items:baseline;gap:8px;margin-bottom:6px">
          ${k.ls_id ? `<a href="linkshell.html?id=${k.ls_id}" style="font-weight:600;color:${esc(k.ls_color || "")}">${esc(k.ls_name)}</a>` : `<strong>Linkshell</strong>`}
          <time class="console-meta" data-ts="${k.ts}">${ago(k.ts)}</time>
        </div>
        <p style="margin:0 0 8px;font-size:0.9rem;color:var(--ink)">${esc(k.message)}</p>
        ${(k.drops && k.drops.length) ? `<ul style="margin:0;padding-left:16px;font-size:0.8rem;color:var(--crystal-amber)">${k.drops.map(d => `<li>${esc(d.message)}</li>`).join("")}</ul>` : ""}
      </article>`).join("")}</div>`;
  }

  function popVaultHtml(pv) {
    if (!pv) return "";
    const gods = (pv.gods || []).map(g => `
      <span class="ls-eg-night">
        <strong>${esc(g.name)}</strong>
        ${g.ready ? `<span class="party-tag is-called">Ready</span>` : `<span class="console-meta">${g.gem_count}/1 gem · ${g.stone_count}/1 stone</span>`}
        · <span class="console-meta">Seal: <b>${g.seal_count}</b></span>
      </span>`).join("");
    const triggers = (pv.triggers || []).map(t => `<span class="console-meta">${esc(t.name)}: <b>${t.count}</b>${t.farmer ? ` (${esc(t.farmer)})` : ""}</span>`).join(" · ");
    return `
      <div class="ls-eg-row ls-eg-nights">
        <span class="ls-eg-label">Sky Pop Vault</span>
        ${gods}
        <span class="ls-eg-night"><strong>Kirin</strong> ${pv.kirin_ready ? `<span class="party-tag is-hnm">Ready to Pop!</span>` : `<span class="console-meta">${pv.seals_ready || 0}/4 seals</span>`}</span>
      </div>
      ${triggers ? `<div class="ls-eg-row"><span class="ls-eg-label">Triggers</span> ${triggers}</div>` : ""}`;
  }

  // Job colours (the small diamonds) and the role each job plays in a party.
  const JOB_COLOUR = { WAR: "#ef7d6b", MNK: "#f2a65a", THF: "#e0c25e", BLM: "#c58cf0", DRK: "#d0617a", SAM: "#f08a8a",
    DRG: "#6fb6e8", DNC: "#f2a0c8", BLU: "#5fa8ff", RNG: "#a7c76a", WHM: "#8fe0a6", SCH: "#6fd1c0", RDM: "#e46f8f",
    BRD: "#b6a6ff", COR: "#e8b56a", GEO: "#7fd08a", PLD: "#e8d39a", NIN: "#9aa6c4", RUN: "#8ec9d8", BST: "#c9a26b",
    SMN: "#9fc0ff", PUP: "#d3b48f" };
  const JOB_ROLE = { WHM: "healer", SCH: "healer", DNC: "healer", PLD: "tank", NIN: "tank", RUN: "tank",
    RDM: "support", BRD: "support", COR: "support", GEO: "support" };
  function jobRole(job) { return JOB_ROLE[job] || "damage"; }
  function jobDia(job) { return `<span class="dia" style="background:${JOB_COLOUR[job] || "#7D8896"}"></span>`; }

  // ── Cheers (wallet.py): any signed-in account, any bot but its own, once a
  // day. +50 max HP for an hour. Pages listen for "mimic:cheered".
  function cheerButton(id, c, cls) {
    c = c || {};
    if (c.own) {
      return `<span class="cheer-tally ${cls || ""}" title="Cheers from other players (you can't cheer your own bots)"><span class="cheer-ico">&#10022;</span> ${Number(c.total || 0).toLocaleString()} cheer${c.total === 1 ? "" : "s"}${c.today ? ` <span class="fx-faint">(${c.today} today)</span>` : ""}</span>`;
    }
    const done = !!c.mine_today;
    const spent = !done && c.left === 0;  // (3 cheers a day per account, wallet.py)
    return `<button type="button" class="btn btn-ghost cheer-btn${done ? " is-cheered" : ""}${spent ? " is-spent" : ""} ${cls || ""}" data-cheer="${Number(id)}"
      title="${done ? "You cheered them today" : spent ? "You've used your 3 cheers today - more at the reset" : `Cheer them on: +50 max HP for an hour, 5 Shards (${c.left != null ? c.left : 3} of 3 cheers left today)`}"
      ${done || spent ? "disabled" : ""}><span class="cheer-ico">&#10022;</span> ${done ? "Cheered" : "Cheer"}<span class="cheer-n">${Number(c.total || 0).toLocaleString()}</span></button>`;
  }
  // Out of cheers for the day: every other Cheer button on the page goes grey.
  function spendAll() {
    document.querySelectorAll("[data-cheer]:not(.is-cheered)").forEach(x => {
      x.disabled = true;
      x.classList.add("is-spent");
      x.title = "You've used your 3 cheers today - more at the reset";
    });
  }
  function cheerBuff(c) {
    if (!c || !c.buff_until || c.buff_until * 1000 <= Date.now()) return "";
    const mins = Math.max(1, Math.round((c.buff_until * 1000 - Date.now()) / 60000));
    return `<span class="cheer-buff" title="Cheered on: +${c.hp || 50} max HP for ${mins} more minute${mins === 1 ? "" : "s"}">+${c.hp || 50} HP <span>${mins}m</span></span>`;
  }
  async function loadCheers(ids) {
    ids = [...new Set((ids || []).map(Number).filter(Boolean))];
    if (!ids.length) return {};
    try {
      const r = await fetch(`/api/cheers?ids=${ids.join(",")}`, { credentials: "include" });
      return (await r.json()).cheers || {};
    } catch (e) { return {}; }
  }
  function toast(html, kind) {
    const t = document.createElement("div");
    t.className = `mimic-toast ${kind || ""}`;
    t.innerHTML = html;
    document.body.appendChild(t);
    requestAnimationFrame(() => t.classList.add("is-in"));
    setTimeout(() => { t.classList.remove("is-in"); setTimeout(() => t.remove(), 400); }, 2600);
  }
  document.addEventListener("click", async ev => {
    const b = ev.target.closest("[data-cheer]");
    if (!b || b.disabled) return;
    ev.preventDefault();
    const id = b.dataset.cheer;
    b.disabled = true;
    let r, d = {};
    try {
      r = await fetch(`/api/bots/${id}/cheer`, { method: "POST", credentials: "include", headers: { Accept: "application/json" } });
      d = await r.json();
    } catch (e) { r = { status: 0 }; }
    if (r.status === 401) { location.href = `signin.html?next=${encodeURIComponent(location.pathname.slice(1) + location.search)}`; return; }
    if (r.status !== 201) {
      toast(esc(d.error || "Couldn't cheer right now"), "is-error");
      b.disabled = r.status === 409 || r.status === 403;
      if (d.spent) spendAll();
      return;
    }
    if (d.cheers && d.cheers.left === 0) spendAll();
    document.querySelectorAll(`[data-cheer="${id}"]`).forEach(x => { x.outerHTML = cheerButton(id, d.cheers, x.className.replace(/\b(btn|btn-ghost|cheer-btn|is-cheered)\b/g, "").trim()); });
    toast(`Cheered <b>${esc(d.name)}</b> - +${d.cheers.hp} max HP for an hour${d.earned ? ` <span class="shard-amt">+${d.earned} Shards</span>` : ""}`);
    document.dispatchEvent(new CustomEvent("mimic:cheered", { detail: { charid: Number(id), ...d } }));
  });

  // ── Friends' bots (friends.py): a flair on your own bots and your friends'.
  // Loaded once a page; pages that drew before it arrived redraw on
  // "mimic:friends".
  let friendSets = null, friendLoad = null;
  function loadFriendBots(force) {
    if (friendLoad && !force) return friendLoad;
    friendLoad = fetch("/api/me/friend-bots", { credentials: "include" })
      .then(r => r.json())
      .catch(() => ({ mine: [], friends: [] }))
      .then(d => {
        friendSets = { mine: new Set(d.mine || []), friends: new Set(d.friends || []) };
        document.dispatchEvent(new Event("mimic:friends"));
        return friendSets;
      });
    return friendLoad;
  }
  function flair(id) {
    if (!friendSets) return "";
    id = Number(id);
    if (friendSets.mine.has(id)) return `<span class="bot-flair is-mine" title="One of your bots">Yours</span>`;
    if (friendSets.friends.has(id)) return `<span class="bot-flair is-friend" title="Your friend's bot">&#9829; Friend</span>`;
    return "";
  }
  loadFriendBots();

  window.MimicBots = { JOB_COLOUR, loadFriendBots, flair, jobRole, jobDia, esc, setText, getJson, ago, refreshTimes, avatar, categoryLabel, linkName, CATEGORY_LABELS,
                       RARITIES, RARITY_LABELS, titleHtml, nationChip,
                       cheerButton, cheerBuff, loadCheers, toast,
                       follows, isFollowing, toggleFollow, followButton, followStrip,
                       phaseLabel, watchEventCharId, liveEventHtml, popVaultHtml, killCardsHtml };
})();
