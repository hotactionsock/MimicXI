// The site-wide search's pages (search.py): the full results (search.html)
// and the database entries a result opens - an item (item.html), a monster
// (mob.html), a zone (zone.html), a mission or quest (story.html).
(function () {
  const B = window.MimicBots;
  const esc = B.esc;
  const page = (location.pathname.split("/").pop() || "").toLowerCase();
  const P = new URLSearchParams(location.search);
  const root = document.getElementById("db-root");
  const hero = document.getElementById("db-hero");

  const ICON = {
    adventurers: "&#9670;", linkshells: "&#9741;", items: "&#9635;", monsters: "&#9760;", zones: "&#9650;",
    battlefields: "&#9876;", missions: "&#9733;", quests: "&#10070;", pages: "&#8594;",
  };
  const CHANCE = {
    always: "Always", very_common: "Very common", common: "Common", uncommon: "Uncommon", rare: "Rare",
    very_rare: "Very rare", super_rare: "Super rare", ultra_rare: "Ultra rare",
  };

  function setHero(eyebrow, title, lede, pic) {
    document.title = `${title} - MimicXI`;
    hero.innerHTML = `
      <div class="container db-hero-inner">
        ${pic || ""}
        <div>
          <span class="eyebrow">${eyebrow}</span>
          <h1>${esc(title)}</h1>
          ${lede ? `<p class="lede">${lede}</p>` : ""}
        </div>
      </div>`;
  }
  const section = (title, body, note) => `
    <section class="db-section">
      <h2 class="boards-section">${title}${note ? ` <span class="db-note">${note}</span>` : ""}</h2>
      ${body}
    </section>`;
  const empty = text => `<p class="db-empty">${text}</p>`;
  const fail = text => { root.innerHTML = `<div class="container">${empty(text)}</div>`; };

  function botChip(b) {
    return `<a class="db-bot" href="bot.html?id=${b.id}">${B.avatar(b, "db-bot-face")}
      <span class="db-bot-text"><span class="db-bot-name">${esc(b.name)}${b.online ? `<span class="gs-online" title="Online"></span>` : ""}</span>
      <span class="db-bot-sub">${esc(b.sub || b.job || "")}</span></span></a>`;
  }
  const botGrid = list => `<div class="db-bots">${list.map(botChip).join("")}</div>`;

  function resultCard(kind, r) {
    const pic = kind === "items" ? `<img class="db-ico" src="${esc(r.icon)}" alt="" loading="lazy">`
      : kind === "adventurers" ? B.avatar(r, "db-ico db-face")
      : `<span class="db-ico db-glyph" aria-hidden="true">${ICON[kind] || "&#9670;"}</span>`;
    const tag = kind === "adventurers" && r.online ? `<span class="gs-online" title="Online"></span>`
      : (kind === "missions" || kind === "quests") ? `<span class="gs-tag">${r.done || 0} done</span>`
      : r.kind === "NM" || r.kind === "HNM" ? `<span class="gs-tag gs-tag--nm">${r.kind}</span>` : "";
    return `<a class="db-card" href="${esc(r.url)}">${pic}
      <span class="db-card-text"><span class="db-card-name">${esc(r.name)}${tag}</span>
      <span class="db-card-sub">${esc(r.sub || "")}</span></span></a>`;
  }

  // ── search.html ────────────────────────────────────────────────────────
  async function searchPage() {
    const q = (P.get("q") || "").trim();
    const type = P.get("type") || "";
    setHero("Search the world", q ? `Results for "${q}"` : "Search", "");
    hero.querySelector(".db-hero-inner > div").insertAdjacentHTML("beforeend", `
      <form class="db-bigsearch" action="search.html" method="get" role="search" autocomplete="off">
        <input type="search" name="q" value="${esc(q)}" placeholder="Adventurers, items, monsters, zones, missions, quests, linkshells..." aria-label="Search" spellcheck="false">
        <button type="submit">Search</button>
      </form>`);
    if (q.length < 2) {
      root.innerHTML = `<div class="container">${empty("Type at least two letters - a name, an item, a monster, a zone, a mission...")}
        <div class="db-try">Try: ${["Leaping Lizzy", "Haubergeon", "Fei'Yin", "Headstone Pilgrimage", "Elysium", "Kraken Club"]
          .map(t => `<a class="filter-chip" href="search.html?q=${encodeURIComponent(t)}">${esc(t)}</a>`).join(" ")}</div></div>`;
      return;
    }
    root.innerHTML = `<div class="container"><div class="bots-loading">Searching...</div></div>`;
    let all, d;
    try {
      // (every kind's count for the chips; the chosen kind in full)
      all = await B.getJson(`/api/search?q=${encodeURIComponent(q)}&full=1`);
      d = type ? await B.getJson(`/api/search?q=${encodeURIComponent(q)}&full=1&type=${encodeURIComponent(type)}`) : all;
    } catch (e) { fail("The search didn't answer - try again in a moment."); return; }
    const total = all.groups.reduce((n, g) => n + g.total, 0);
    const chips = [`<a class="filter-chip${type ? "" : " is-active"}" href="search.html?q=${encodeURIComponent(q)}">All <span class="db-count">${total}</span></a>`]
      .concat(all.groups.map(g => `<a class="filter-chip${type === g.kind ? " is-active" : ""}" href="search.html?q=${encodeURIComponent(q)}&type=${g.kind}">${esc(g.label)} <span class="db-count">${g.total}</span></a>`));
    const body = d.groups.length ? d.groups.map(g => section(
      `${esc(g.label)}`,
      `<div class="db-cards">${g.results.map(r => resultCard(g.kind, r)).join("")}</div>
       ${g.total > g.results.length ? `<p class="db-more">Showing ${g.results.length} of ${g.total} - add a word to narrow it down.</p>` : ""}`,
      `${g.total}`)).join("")
      : empty(all.ready === false ? "Still reading the game data - try again in a moment." : `Nothing found for "${esc(q)}".`);
    root.innerHTML = `<div class="container"><div class="db-chips">${chips.join("")}</div>${body}</div>`;
  }

  // ── item.html ──────────────────────────────────────────────────────────
  async function itemPage() {
    let it;
    try { it = await B.getJson(`/api/db/item/${Number(P.get("id")) || 0}`); } catch (e) { setHero("Item", "Not found", ""); fail("No item with that id."); return; }
    // The item card as the game draws it: name and Rare/Ex badges, "[Legs]All
    // Races" (or "(Club)"), the stat text with its element icons, then the
    // level and jobs. 2026-12-06: "can we copy this format for the item pages".
    const badges = [it.rare && "Rare", it.ex && "Ex"].filter(Boolean).map(t => `<span class="xi-badge">${t}</span>`).join("");
    const kindLine = it.gear
      ? (it.skill ? `(${esc(it.skill)})` : it.slot_tag ? `[${esc(it.slot_tag)}]` : "") + esc(it.races || "All Races")
      : "";
    const statText = esc(it.description || "").replace(/\[\[(Fire|Ice|Wind|Earth|Lightning|Water|Light|Dark)\]\]/g,
      (m, el) => `<span class="xi-el xi-el--${el.toLowerCase()}" title="${el} resistance" aria-label="${el} resistance"></span>`);
    const jobsLine = it.gear && (it.level || it.jobs.length)
      ? `Lv.${it.level || 1} ${it.jobs.length >= 15 ? "All Jobs" : esc(it.jobs.join("/"))}` : "";
    document.title = `${it.name} - MimicXI`;
    hero.innerHTML = `
      <div class="container">
        <span class="eyebrow">${it.gear ? "Equipment" : "Item"}</span>
        <div class="xi-card">
          <img class="xi-icon" src="${esc(it.icon)}" alt="">
          <div class="xi-body">
            <div class="xi-top"><h1 class="xi-name">${esc(it.name)}</h1>${badges ? `<span class="xi-badges">${badges}</span>` : ""}</div>
            ${kindLine ? `<div class="xi-line">${kindLine}</div>` : ""}
            ${statText ? `<div class="xi-line xi-stats">${statText}</div>` : ""}
            ${jobsLine ? `<div class="xi-line">${jobsLine}</div>` : ""}
            ${!it.gear && it.stack > 1 ? `<div class="xi-line xi-faint">Stack: ${it.stack}</div>` : ""}
          </div>
        </div>
      </div>`;

    const drops = it.drops.length ? `
      <table class="db-table">
        <thead><tr><th>Monster</th><th>Zone</th><th>Level</th><th>Drop rate</th></tr></thead>
        <tbody>${it.drops.map(n => `<tr>
          <td><a href="${esc(n.url)}">${esc(n.name)}</a>${n.scripted ? ` <span class="gs-tag gs-tag--nm">HNM</span>` : n.nm ? ` <span class="gs-tag gs-tag--nm">NM</span>` : ""}</td>
          <td>${n.zone_id ? `<a href="zone.html?id=${n.zone_id}">${esc(n.zone)}</a>` : esc(n.zone)}</td>
          <td>${n.min === n.max ? n.min : `${n.min}-${n.max}`}</td>
          <td>${esc(CHANCE[n.chance] || n.chance || "")}</td></tr>`).join("")}</tbody>
      </table>${it.drops_more ? `<p class="db-more">...and ${it.drops_more} more.</p>` : ""}` : "";
    const fights = it.battlefields.length ? `
      <table class="db-table">
        <thead><tr><th>Battlefield</th><th>Where</th><th>Level cap</th><th>Chance</th></tr></thead>
        <tbody>${it.battlefields.map(b => `<tr>
          <td><a href="battlefields.html?q=${encodeURIComponent(b.name)}">${esc(b.name)}</a></td>
          <td>${esc(b.zone)}</td><td>${b.cap || "-"}</td><td>${b.chance}%</td></tr>`).join("")}</tbody>
      </table>` : "";
    const sources = drops || fights ? drops + fights : empty("Not dropped by any monster or battlefield - crafted, bought, or a quest reward.");

    const holders = it.holders.length
      ? `<div class="db-bots">${it.holders.map(h => `<a class="db-bot" href="bot.html?id=${h.id}">
          ${B.avatar({ name: h.name }, "db-bot-face")}
          <span class="db-bot-text"><span class="db-bot-name">${esc(h.name)}${h.worn ? ` <span class="gs-tag">worn</span>` : ""}</span>
          <span class="db-bot-sub">${esc(h.job)}${h.qty > 1 ? ` · x${h.qty}` : ""}</span></span></a>`).join("")}</div>
        ${it.holders_total > it.holders.length ? `<p class="db-more">...and ${it.holders_total - it.holders.length} more.</p>` : ""}`
      : empty("No adventurer has one yet.");
    const held = it.holders_total ? `${it.holders_total} adventurer${it.holders_total === 1 ? "" : "s"}${it.gear ? `, ${it.worn_total} wearing it` : ""}` : "";

    const bazaar = it.bazaar.listings
      ? `<p class="db-line"><a href="bazaar.html">${it.bazaar.listings} for sale in the bazaar</a>${it.bazaar.lowest ? `, from ${it.bazaar.lowest.toLocaleString()} gil` : ""}.</p>` : "";
    const vendor = it.sell ? `<p class="db-line db-faint">Sells to a vendor for ${it.sell.toLocaleString()} gil.</p>` : "";

    root.innerHTML = `<div class="container db-split">
      <div>${section("Where it comes from", sources)}</div>
      <div>${section("Who has one", holders, held)}${bazaar || vendor ? section("Market", bazaar + vendor) : ""}</div>
    </div>`;
  }

  // ── mob.html ───────────────────────────────────────────────────────────
  async function mobPage() {
    let m;
    try { m = await B.getJson(`/api/db/mob/${Number(P.get("id")) || 0}`); } catch (e) { setHero("Monster", "Not found", ""); fail("No monster with that id."); return; }
    const lv = m.min_level === m.max_level ? `Lv.${m.min_level}` : `Lv.${m.min_level}-${m.max_level}`;
    const where = m.zone ? ` in <a href="zone.html?id=${m.zone_id}">${esc(m.zone)}</a>` : "";
    setHero(m.kind === "HNM" ? "Notorious monster (HNM)" : m.notorious ? "Notorious monster" : "Monster", m.name,
      `${esc(lv)}${m.family ? ` ${esc(m.family)}` : ""}${where}`);

    const respawn = s => !s ? "-" : s >= 3600 ? `${Math.round(s / 360) / 10} h` : `${Math.round(s / 60)} min`;
    const facts = [
      ["Level", lv], ["Family", m.family || "-"], ["Job", [m.job, m.sub].filter(Boolean).join(" / ") || "-"],
      ["HP", m.hp ? m.hp.toLocaleString() : "-"], ["Respawn", respawn(m.respawn_sec)],
      ["Aggressive", m.aggressive ? "Yes" : "No"], ["Links", m.links ? "Yes" : "No"],
      ["True detection", m.true_detection ? "Yes" : "No"],
    ].concat(m.immune && m.immune.length ? [["Immune to", m.immune.join(", ")]] : []);
    const factsHtml = `<dl class="db-facts">${facts.map(([k, v]) => `<div><dt>${k}</dt><dd>${esc(String(v))}</dd></div>`).join("")}</dl>`;

    const itemRow = i => `<tr><td>${i.item_id ? `<a class="db-item" href="item.html?id=${i.item_id}"><img src="/item-icon/${i.item_id}" alt="" loading="lazy">${esc(i.name)}</a>` : esc(i.name)}</td>
      <td>${i.rate != null ? `${i.rate}%` : ""}</td></tr>`;
    const d = m.drops || {};
    const rows = (d.normal || []).map(itemRow).join("")
      + (d.groups || []).map(g => `<tr class="db-subhead"><td colspan="2">One of these (${g.rate}%)</td></tr>${g.items.map(itemRow).join("")}`).join("");
    const steal = (d.steal || []).length ? `<p class="db-line"><strong>Steal:</strong> ${d.steal.map(i => i.item_id ? `<a href="item.html?id=${i.item_id}">${esc(i.name)}</a>` : esc(i.name)).join(", ")}</p>` : "";
    const drops = rows ? `<table class="db-table"><thead><tr><th>Item</th><th>Rate</th></tr></thead><tbody>${rows}</tbody></table>${steal}` : empty("Drops nothing.") + steal;
    const elsewhere = (m.elsewhere || []).length
      ? section("Also found in", `<div class="db-cards">${m.elsewhere.map(r => resultCard("monsters", r)).join("")}</div>`) : "";
    root.innerHTML = `<div class="container db-split">
      <div>${section("Drops", drops)}</div>
      <div>${section("About it", factsHtml)}${elsewhere}</div>
    </div>`;
  }

  // ── zone.html ──────────────────────────────────────────────────────────
  async function zonePage() {
    let z;
    try { z = await B.getJson(`/api/db/zone/${Number(P.get("id")) || 0}`); } catch (e) { setHero("Zone", "Not found", ""); fail("No zone with that id."); return; }
    setHero(z.kind, z.name, `${z.adventurers.length} adventurer${z.adventurers.length === 1 ? "" : "s"} here now · ${z.monsters.length} kinds of monster`);
    const nms = z.monsters.filter(m => m.nm), rest = z.monsters.filter(m => !m.nm);
    const mobTable = list => `<table class="db-table"><thead><tr><th>Monster</th><th>Level</th><th>Drops</th></tr></thead><tbody>
      ${list.map(m => `<tr><td><a href="${esc(m.url)}">${esc(m.name)}</a>${m.kind ? ` <span class="gs-tag gs-tag--nm">${m.kind}</span>` : ""}</td>
        <td>${esc((m.sub.match(/Lv\.[\d-]+/) || [""])[0])}</td><td>${m.drops}</td></tr>`).join("")}</tbody></table>`;
    root.innerHTML = `<div class="container db-split">
      <div>
        ${nms.length ? section("Notorious monsters", mobTable(nms), nms.length) : ""}
        ${section("Monsters", rest.length ? mobTable(rest) : empty("No monster here drops anything."), rest.length)}
      </div>
      <div>
        ${section("Here now", z.adventurers.length ? botGrid(z.adventurers) : empty("Nobody's here right now."), z.adventurers.length || "")}
        ${z.battlefields.length ? section("Battlefields", `<ul class="db-list">${z.battlefields.map(b => `<li><a href="battlefields.html?q=${encodeURIComponent(b)}">${esc(b)}</a></li>`).join("")}</ul>`) : ""}
      </div>
    </div>`;
  }

  // ── story.html ─────────────────────────────────────────────────────────
  async function storyPage() {
    let s;
    try { s = await B.getJson(`/api/db/story/${encodeURIComponent(P.get("kind") || "")}/${encodeURIComponent(P.get("area") || "")}/${Number(P.get("id")) || 0}`); }
    catch (e) { setHero("Story", "Not found", ""); fail("No mission or quest like that."); return; }
    const pct = s.bots_total ? Math.round(s.done_total / s.bots_total * 1000) / 10 : 0;
    setHero(`${esc(s.line)}${s.number ? ` ${esc(s.number)}` : ""}`, s.name,
      `${s.kind === "mission" ? "Mission" : "Quest"} · completed by ${s.done_total} adventurer${s.done_total === 1 ? "" : "s"} (${pct}%)`);
    const nav = (s.prev || s.next) ? `<div class="db-prevnext">
      ${s.prev ? `<a href="${esc(s.prev.url)}">&larr; ${s.prev.number ? esc(s.prev.number) + " " : ""}${esc(s.prev.name)}</a>` : "<span></span>"}
      ${s.next ? `<a href="${esc(s.next.url)}">${s.next.number ? esc(s.next.number) + " " : ""}${esc(s.next.name)} &rarr;</a>` : ""}</div>` : "";
    root.innerHTML = `<div class="container">${nav}
      ${section("Completed by", s.adventurers.length ? botGrid(s.adventurers) : empty("No adventurer has completed this yet."), s.done_total || "")}</div>`;
  }

  const PAGES = { "search.html": searchPage, "item.html": itemPage, "mob.html": mobPage, "zone.html": zonePage, "story.html": storyPage };
  (PAGES[page] || searchPage)();
})();
