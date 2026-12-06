// Bot page: its campaign (everyone), and - for its sponsor and admins - the
// controls and the history of what they've done (sponsors.py).
//
//   MimicSponsorPanel.mount(element, charid)
//
// Lives outside the profile, which bot.html re-renders every few seconds, so
// a half-filled form isn't wiped.
(function () {
  const B = window.MimicBots;
  const SLOW_MS = 20000;   // campaign progress
  const FAST_MS = 2500;    // while an action waits for the map server
  const FAST_FOR_MS = 45000;

  function apiBase() {
    return (window.MIMIC_API_BASE || "").replace(/\/$/, "");
  }

  async function post(path, body) {
    const r = await fetch(apiBase() + path, {
      method: "POST",
      credentials: "include",
      headers: { "Content-Type": "application/json", Accept: "application/json" },
      body: JSON.stringify(body),
    });
    let data = {};
    try { data = await r.json(); } catch (e) {}
    return { ok: r.ok, status: r.status, body: data };
  }

  function hours(sec) {
    const h = sec / 3600;
    return h < 10 ? h.toFixed(1).replace(/\.0$/, "") : Math.round(h).toString();
  }

  function clock(ts) {
    return ts ? new Date(ts * 1000).toLocaleString([], { month: "short", day: "numeric", hour: "2-digit", minute: "2-digit" }) : "";
  }

  const SOURCE_LABELS = { sponsor: "Chosen by its sponsor", vote: "Chosen by a public vote", gm: "Set by a game master", self: "Its own idea - a gear upgrade it wants" };
  const STATUS_LABELS = { pending: "waiting", running: "running", done: "done", failed: "failed", saved: "saved" };

  function mount(el, charid) {
    let data = null;
    let options = null;
    let timer = null;
    let fastUntil = 0;
    let message = "";
    // NM hunt: search an item an NM drops, then pick the NM to get it from.
    let nmResults = [];   // item search hits: { item_id, name, nms: [{ id, name, zone, min, max, chance }] }
    let nmPick = null;    // { item_id, itemName, nm } - null = any NMs, best for gear
    let hnmDrops = null;  // endgame bosses' drops, for the loot council pick (/api/endgame/drops)
    let nmTimer = null;
    let wishResults = []; // wishlist search hits (any monster): { item_id, name, nms: [{ id, name, zone, min, max, chance, nm }], more }
    let wishTimer = null;

    const CHANCE_LABEL = { always: "always", very_common: "very common", common: "common", uncommon: "uncommon",
                           rare: "rare", very_rare: "very rare", super_rare: "super rare", ultra_rare: "ultra rare" };

    function nmLabel(n) {
      return `${B.esc(n.name)} <span class="console-meta">${B.esc(n.zone)} · Lv ${n.min === n.max ? n.min : n.min + "-" + n.max}` +
             `${n.chance ? " · " + B.esc(CHANCE_LABEL[n.chance] || n.chance) : ""}</span>`;
    }

    function nmResultsHtml() {
      return nmResults.map(it => `
        <div class="sp-nm-item"><strong>${B.esc(it.name)}</strong> from
          ${it.nms.map(n => `<button type="button" class="filter-chip sp-nm-hit" data-nm="${n.id}" data-item="${it.item_id}">${nmLabel(n)}</button>`).join(" ")}
        </div>`).join("");
    }

    function wishResultsHtml() {
      return wishResults.map(it => `
        <div class="sp-nm-item"><strong>${B.esc(it.name)}</strong> from
          ${it.nms.map(n => `<button type="button" class="filter-chip" data-wish-mob="${n.id}" data-item="${it.item_id}" title="Add to the wishlist">${nmLabel(n)}${n.nm ? ` <span class="console-meta">NM</span>` : ""}</button>`).join(" ")}
          ${it.more ? `<span class="console-meta">+${it.more} more</span>` : ""}
        </div>`).join("");
    }

    // ── Gear sets and item tags (sponsor_gear.py) ──────────────────────
    let gear = null;        // GET /sponsor/gear: items, sets, jobs, slots
    let gearJob = null;     // job whose sets are being edited (defaults to its main job)
    let gearSet = "engaged";
    let bazaarData = null;  // GET /api/bots/<id>/bazaar: its requests, listings, buys
    let itemFilter = "";
    let gearLoading = false;
    let cards = {};         // item id -> its stats card (/api/character/<id>/item-cards, as the watch page's hover cards)

    async function loadGear() {
      if (gearLoading) return;
      gearLoading = true;
      try {
        const [g, c] = await Promise.all([
          B.getJson(`/api/bots/${charid}/sponsor/gear`),
          B.getJson(`/api/character/${charid}/item-cards`).catch(() => null),
        ]);
        gear = g;
        gearJob = gearJob || gear.main_job || (gear.jobs[0] && gear.jobs[0].job);
        if (c && c.cards) {
          cards = {};
          for (const card of Object.values(c.cards)) {
            if (!cards[card.item_id]) cards[card.item_id] = card;  // (the first copy's augments, if several)
          }
        }
      } catch (e) { /* shown as unavailable */ }
      gearLoading = false;
      render();
    }

    function jobInfo() {
      return gear && gear.jobs.find(j => j.job === gearJob);
    }

    // Stats as the game prints them: "DEF:22", "HP+15", "\"Store TP\"+3".
    function statText(key, value) {
      const k = /\s/.test(key) && !/^".*"$/.test(key) ? `"${key}"` : key;
      if (value === "" || value == null) return k;
      return /^[+-]/.test(value) ? `${k}${value}` : `${k}:${value}`;
    }
    function statList(card) {
      if (!card) return [];
      const own = Object.entries(card.stats || {}).map(([k, v]) => statText(k, v));
      const augs = (card.augments || []).flatMap(a => Object.entries(a).map(([k, v]) => statText(k, v) + " (aug)"));
      return own.concat(augs);
    }

    // The set's stats added up (weapon damage and delay aside - per weapon).
    const NOT_SUMMED = new Set(["DMG", "Delay"]);
    function setTotals(itemIds) {
      const sums = new Map();  // "key|unit" -> total
      for (const id of itemIds) {
        const card = cards[id];
        if (!card) continue;
        const all = [card.stats || {}].concat(card.augments || []);
        for (const stats of all) {
          for (const [k, v] of Object.entries(stats)) {
            const m = /^([+-]?)(\d+(?:\.\d+)?)(%?)$/.exec(String(v).trim());
            if (!m || NOT_SUMMED.has(k)) continue;
            const key = k + "|" + m[3];
            sums.set(key, (sums.get(key) || 0) + (m[1] === "-" ? -1 : 1) * Number(m[2]));
          }
        }
      }
      return [...sums.entries()].filter(([, v]) => v !== 0).map(([key, v]) => {
        const [k, unit] = key.split("|");
        const n = Math.round(v * 10) / 10;
        return k === "DEF" ? `DEF:${n}` : `${/\s/.test(k) ? `"${k}"` : k}${n > 0 ? "+" : ""}${n}${unit}`;
      });
    }

    // An item's augments for a label: " [STR+3 Acc+2]"; copies with
    // different augments: " [2 augmented copies]".
    function augText(it) {
      const a = it.augments || [];
      if (!a.length) return "";
      if (a.length > 1) return ` [${a.length} augmented copies]`;
      return ` [${Object.entries(a[0]).map(([k, v]) => k + v).join(" ")}]`;
    }

    function gearSetsHtml() {
      if (!gear) return `<p class="rel-empty">Loading its gear…</p>`;
      const job = jobInfo();
      if (!job) return "";
      if (!job.sets.some(st => st.id === gearSet)) gearSet = job.sets[0].id;
      const chosen = ((gear.sets[gearJob] || {})[gearSet]) || {};
      const weapons = gearSet === "weapons";
      const jobBit = 1 << (job.bit - 1);
      // Weapons in any set but Weapon skill (a weapon swap zeroes TP): the
      // Weapons set is what it wields by default; another set's weapons go on
      // when it switches to that set with under 100 TP.
      const slotShown = sl => weapons ? sl.weapon : (gearSet === "ws" ? !sl.weapon : true);

      const rows = gear.slots.filter(slotShown).map(sl => {
        const fits = gear.items.filter(it => (it.slots & (1 << sl.id)) && (it.jobs & jobBit))
          .sort((a, b) => b.level - a.level || a.name.localeCompare(b.name));
        const current = chosen[String(sl.id)];
        const missing = current && !fits.some(it => it.item_id === current);
        const stats = current && !missing ? statList(cards[current]) : [];
        return `
          <label class="gear-slot">
            <span class="gear-slot-name">${B.esc(sl.name)}</span>
            <select class="console-select gear-slot-pick" data-gear-slot="${sl.id}">
              <option value="0">Its own choice</option>
              ${missing ? `<option value="${current}" selected>(no longer owned)</option>` : ""}
              ${fits.map(it => `<option value="${it.item_id}"${it.item_id === current ? " selected" : ""} title="${B.esc(statList(cards[it.item_id]).join("  "))}">${B.esc(it.name)}${it.level ? ` · Lv ${it.level}` : ""}${augText(it)}</option>`).join("")}
            </select>
            ${current && !missing ? `<span class="gear-slot-stats">${stats.length ? stats.map(s => `<span>${B.esc(s)}</span>`).join("") : `<span class="console-meta">no stats listed</span>`}</span>` : ""}
          </label>`;
      }).join("");
      const totals = setTotals(Object.values(chosen).filter(id => gear.items.some(it => it.item_id === id)));

      return `
        <div class="sponsor-row">
          <select id="gs-job" class="console-select" aria-label="Job">${gear.jobs.map(j =>
            `<option value="${j.job}"${j.job === gearJob ? " selected" : ""}>${j.job}${j.job === gear.main_job ? " (now)" : ""}</option>`).join("")}</select>
          <select id="gs-set" class="console-select" aria-label="Set">${job.sets.map(st =>
            `<option value="${st.id}"${st.id === gearSet ? " selected" : ""}>${B.esc(st.name)}</option>`).join("")}</select>
        </div>
        ${weapons ? `<p class="console-meta">Its weapons for this job, worn by default.</p>`
          : gearSet === "ws" ? `<p class="console-meta">No weapons here: changing main, sub or ranged resets TP, so the weapon skill would be lost.</p>`
          : `<p class="console-meta">Weapons here go on when it switches to this set with under 100 TP (changing main, sub or ranged resets TP); ammo any time. Empty: its Weapons set.</p>`}
        <div class="gear-slots">${rows}</div>
        ${totals.length ? `<div class="gear-totals"><span class="gear-totals-label">Set totals</span>${totals.map(s => `<span>${B.esc(s)}</span>`).join("")}</div>` : ""}`;
    }

    function itemsHtml() {
      if (!gear) return "";
      const q = itemFilter.trim().toLowerCase();
      const shown = gear.items.filter(it => !q || it.name.toLowerCase().includes(q));
      const rows = shown.map(it => `
        <li class="gear-item${it.tag ? " is-" + it.tag : ""}">
          <span class="gear-item-name">${B.esc(it.name)}${it.quantity > 1 ? ` ×${it.quantity}` : ""}${it.equipped ? ` <span class="console-meta">worn</span>` : ""}${(it.augments || []).map(a => ` <span class="bz-aug">${B.esc(Object.entries(a).map(([k, v]) => k + v).join(" "))}</span>`).join("")}</span>
          <span class="console-meta gear-item-bags">${B.esc(it.bags.join(", "))}</span>
          <span class="gear-item-tags">
            <button type="button" class="filter-chip${it.tag === "junk" ? " is-active" : ""}" data-tag="junk" data-item="${it.item_id}" title="Sell it: auction house if that pays more, else a vendor">Junk</button>
            <button type="button" class="filter-chip${it.tag === "keep" ? " is-active" : ""}" data-tag="keep" data-item="${it.item_id}" title="Never sell, list or throw away">Do not remove</button>
          </span>
        </li>`).join("");
      return `<ul class="gear-items">${rows || `<li class="rel-empty">Nothing matches.</li>`}</ul>`;
    }

    async function saveGear(body) {
      const r = await post(`/api/bots/${charid}/sponsor/gear`, body);
      message = r.ok ? `${r.body.detail}${data.online ? " - it'll look over its gear now." : " - applies when it logs in."}`
        : (r.body.error || `That didn't work (HTTP ${r.status}).`);
      if (r.ok) {
        document.dispatchEvent(new CustomEvent("mimic:gear-changed", { detail: { source: "panel" } }));
        if (body.kind === "tag") {
          const it = gear.items.find(i => i.item_id === body.item);
          if (it) it.tag = body.tag === "none" ? null : body.tag;
        } else {
          const sets = gear.sets[body.job] = gear.sets[body.job] || {};
          const set = sets[body.set] = sets[body.set] || {};
          if (body.item) set[String(body.slot)] = body.item; else delete set[String(body.slot)];
        }
        fastUntil = Date.now() + FAST_FOR_MS;
      }
      render();
    }

    // ── Everyone: the campaign ──────────────────────────────────────────
    // An NM hunt's live status: up / someone else's / due in mm:ss (ticking
    // down here between refreshes) / not on a timer - and its partner's.
    function countdown(due) {
      const left = Math.round(due - Date.now() / 1000);
      if (left <= 0) return "any moment now";
      const h = Math.floor(left / 3600), m = Math.floor(left % 3600 / 60), s = left % 60;
      return "due in " + (h ? `${h}h ${String(m).padStart(2, "0")}m` : `${m}:${String(s).padStart(2, "0")}`);
    }

    function nmStateHtml(name, st) {
      const who = `<strong>${B.esc(name)}</strong>`;
      if (st.state === "up") return `<span class="nm-state is-up">${who} is up</span>`;
      if (st.state === "claimed") return `<span class="nm-state is-claimed">${who} is up - someone else has it</span>`;
      if (st.state === "timer" && st.due) return `<span class="nm-state is-timer">${who} <span data-due="${st.due}">${countdown(st.due)}</span></span>`;
      if (st.state === "no_timer") return `<span class="nm-state is-wait">${who} not on a timer</span>`;
      return `<span class="nm-state">${who} - not seen yet</span>`;
    }

    function nmTickerHtml(c) {
      const nm = c.nm;
      if (!nm) return "";
      const partner = nm.partner ? ` <span class="console-meta">·</span> ${nmStateHtml(nm.partner.name, nm.partner)}` +
        (nm.state === "no_timer" ? ` <span class="console-meta">(its turn - killing it can bring ${B.esc(c.nm_name || "the NM")} up next)</span>` : "") : "";
      return `<p class="campaign-nm">${nmStateHtml(c.nm_name || "The NM", nm)}${partner}
        <span class="console-meta"> · checked ${B.ago(nm.at)}</span></p>`;
    }

    setInterval(() => {
      el.querySelectorAll("[data-due]").forEach(s => { s.textContent = countdown(Number(s.dataset.due)); });
    }, 1000);

    // A treasure hunt's haul so far: Gold caskets and limit points.
    function treasureHtml(c) {
      const t = c.treasure;
      if (!t) return "";
      const bits = [];
      if (t.grade !== "gold") bits.push(`${t.gold} Gold casket${t.gold === 1 ? "" : "s"}`);
      if (t.limit_points > 0) bits.push(`${t.limit_points.toLocaleString()} limit points (${(t.limit_points / 10000).toFixed(1)} merits)`);
      return bits.length ? `<p class="campaign-facts"><span>Haul so far: ${bits.map(B.esc).join(" · ")}</span></p>` : "";
    }

    // Queued campaigns and the wishlist (everyone sees them; its sponsor can
    // take entries off) - inside the campaign card.
    function listsHtml() {
      const canControl = data.mine || data.admin;
      const q = data.queue || [], w = data.wishlist || [];
      if (!q.length && !w.length) return "";
      const off = (act, attr) => canControl ? ` <button type="button" class="filter-chip" data-act="${act}" ${attr} title="Take it off">✕</button>` : "";
      return `
          <div class="campaign-lists">
          ${q.length ? `<p class="campaign-list-h">Up next <span class="console-meta">(${q.length} of 3 queued)</span></p>
            <ol class="campaign-list">${q.map(e => `<li>${B.esc(e.text)}${off("queue_remove", `data-n="${e.n}"`)}</li>`).join("")}</ol>` : ""}
          ${w.length ? `<p class="campaign-list-h">Wishlist <span class="console-meta">- hunted in turn when it has no campaign</span></p>
            <ol class="campaign-list">${w.map(e => `<li><strong>${B.esc(e.name)}</strong> <span class="console-meta">from ${B.esc(e.nm)}${e.zone ? ` (${B.esc(e.zone)})` : ""}</span>${off("wish_remove", `data-item="${e.item}"`)}</li>`).join("")}</ol>` : ""}
          </div>`;
    }

    // The campaign kinds, as cards to pick from (worldbots_campaign.lua; a
    // farm is set from the wishlist).
    const KIND_CARDS = [
      { key: "level", icon: "⚔️", name: "Level a job", line: "EXP until a job reaches a level" },
      { key: "merits", icon: "⭐", name: "Merit points", line: "Limit points at level 75" },
      { key: "nm", icon: "🐉", name: "Hunt NMs", line: "Camp notorious monsters, or one NM's drop" },
      { key: "treasure", icon: "🧰", name: "Treasure", line: "Open caskets where they drop" },
      { key: "story", icon: "📜", name: "Story", line: "Missions or quests, one after another" },
      { key: "craft", icon: "🔨", name: "Raise a craft", line: "Synthesis until a craft reaches a level" },
      { key: "gather", icon: "⛏️", name: "Gather", line: "HELM trips - mining, logging and more" },
      { key: "fish", icon: "🎣", name: "Fishing", line: "Fishing trips, catch after catch" },
      { key: "gil", icon: "💰", name: "Earn gil", line: "Loot and materials, sold at the AH" },
      { key: "zone", icon: "🗺️", name: "Train in a zone", line: "Stay and fight in one zone" },
    ];
    const KIND_ICON = Object.fromEntries(KIND_CARDS.map(k => [k.key, k.icon]));
    KIND_ICON.farm = "🎯";
    const UNITS = { zone: " hours", merits: " merit points", gather: " items", fish: " fish", treasure: " caskets", gil: " gil" };
    const num = n => Number(n || 0).toLocaleString();

    function campaignHtml() {
      const c = data.campaign;
      const canControl = data.mine || data.admin;
      const sponsorLine = data.sponsor
        ? `<p class="sponsor-by"><strong>Sponsored Character</strong>${data.mine ? " (yours)" : (data.sponsor.account ? ` · ${B.esc(data.sponsor.account)}` : "")}</p>` : "";
      const lists = listsHtml();
      if (!c) {
        return sponsorLine || lists ? `<div class="story-card campaign-card">${sponsorLine}
          <p class="rel-empty">No campaign right now - it follows its own plans.</p>${lists}</div>` : "";
      }

      const pct = c.target ? Math.min(100, Math.round(c.current / c.target * 100)) : 0;
      const capPct = Math.min(100, Math.round(c.online_sec / c.cap_sec * 100));
      return `
        <div class="story-card campaign-card">
          ${sponsorLine}
          <div class="campaign-now">
            <span class="campaign-icon" aria-hidden="true">${KIND_ICON[c.kind] || "🏁"}</span>
            <p class="personality-label">${B.esc(c.text)}</p>
            ${canControl ? `<button type="button" class="btn btn-ghost campaign-off" data-act="campaign_clear">Call off</button>` : ""}
          </div>
          <div class="campaign-bar" title="${c.current} of ${c.target}"><span style="width:${pct}%"></span></div>
          <p class="campaign-facts">
            <span><strong>${num(c.current)}</strong> of ${num(c.target)}${UNITS[c.kind] || ""} (${pct}%)</span>
            <span>${hours(c.online_sec)}h of ${hours(c.cap_sec)}h online used${capPct >= 80 ? " - nearly out of time" : ""}</span>
            <span>${B.esc(SOURCE_LABELS[c.source] || "")}${c.started ? `, ${B.ago(c.started)}` : ""}</span>
          </p>
          ${nmTickerHtml(c)}
          ${treasureHtml(c)}
          ${lists}
        </div>`;
    }

    // Sponsor / admin: a new campaign - pick a kind (cards), then fill in
    // its few fields; start it now or queue it.
    let pickedKind = null;
    function kindFieldsHtml(kind) {
      const o = options || { jobs: [], crafts: [], zones: [], limits: {} };
      const L = o.limits || {};
      const jobs = o.jobs.map(j => [j, j]);
      const n = (id, min, max, val) => `<input id="${id}" class="sponsor-num" type="number" min="${min}" max="${max}" value="${val}">`;
      const hint = t => `<p class="console-meta sp-step-hint">${t}</p>`;
      switch (kind) {
        case "level": return `<div class="sponsor-row">${selectHtml("sp-level-job", jobs)} to level ${n("sp-level-to", 2, L.job_level || 75, 30)}</div>
          ${hint("A job it hasn't got yet is unlocked first. Parties are fine - it levels with others as usual.")}`;
        case "merits": return `<div class="sponsor-row">earn ${n("sp-merit-count", 1, L.merits || 30, 5)} merit points</div>
          ${hint(`Needs level ${L.merit_level || 75}. It parties and fights at its level; every 10,000 limit points is a merit point (spent as it earns them).`)}`;
        case "craft": return `<div class="sponsor-row">${selectHtml("sp-craft", o.crafts.map(c => [c.id, c.name]))} to ${n("sp-craft-to", 1, L.craft_level || 100, 10)}</div>
          ${hint("It becomes its main craft. Sessions need gil for materials; it levels between them.")}`;
        case "nm": return `<div class="sponsor-row">
            ${nmPick
              ? `get ${n("sp-nm-count", 1, L.nm_count || 20, 1)} ${B.esc(nmPick.itemName)} from ${nmLabel(nmPick.nm)} <button type="button" class="filter-chip" data-nm-clear="1" title="Any NMs instead">✕</button>`
              : `<input id="sp-nm-search" class="console-input sp-nm-search" type="search" maxlength="40" placeholder="search an item an NM drops, e.g. bounding boots" aria-label="Search for an item an NM drops" spellcheck="false" autocomplete="off">
                 <span class="console-meta">or beat</span> ${n("sp-nm-count", 1, L.nm_count || 20, 3)} <span class="console-meta">NMs (any)</span>`}
            <span class="sp-nm-results">${nmPick ? "" : nmResultsHtml()}</span></div>
          ${hint("Done alone - it leaves its party. Search an item to camp the NM that drops it until it has one.")}`;
        case "treasure": return `<div class="sponsor-row">open ${n("sp-tr-count", 1, L.caskets || 30, 5)}
            ${selectHtml("sp-tr-grade", [["any", "caskets (any)"], ["locked", "locked caskets (brown or Gold)"], ["gold", "Gold caskets"]])}</div>
          ${hint("Grinds monsters at its level where caskets drop - limit points too at 75. A THF in the party finds far more Gold.")}`;
        case "story": return `<div class="sponsor-row">complete ${n("sp-story-count", 1, L.story || 10, 3)}
            ${selectHtml("sp-story", (o.stories || []).map(st => [st.id, st.rank > 1 ? `${st.name} (nation rank ${st.rank}+)` : st.name]))}</div>
          ${hint("One after another, no breaks - levelling meanwhile when the next one needs more levels. Mission battlefields are fought with a party.")}`;
        case "gather": return `<div class="sponsor-row">gather ${n("sp-gather-count", 1, L.gather || 99, 30)} items by
            ${selectHtml("sp-gather-helm", [["any", "any means (HELM or digging)"], ["mining", "mining"], ["logging", "logging"], ["harvesting", "harvesting"], ["excavation", "excavation"]])}</div>
          ${hint("Trip after trip to gathering points it can reach safely (level 15+); a full bag goes to the Auction House first.")}`;
        case "fish": return `<div class="sponsor-row">catch ${n("sp-fish-count", 1, L.fish || 99, 20)} fish</div>
          ${hint("Fishing trips one after another (level 10+). Its skill grows as it fishes.")}`;
        case "gil": return `<div class="sponsor-row">earn ${n("sp-gil-amount", L.gil_min || 1000, L.gil_max || 10000000, 50000)} gil</div>
          ${hint("Counts what comes in - loot and Auction House sales; spending doesn't set it back. It levels, with a gathering trip every 45 minutes or so.")}`;
        case "zone": return `<div class="sponsor-row">${selectHtml("sp-zone", o.zones.map(z => [z.id, z.name]))} for ${n("sp-zone-hours", 1, L.zone_hours || 24, 3)} hours</div>
          ${hint("Counts only the hours it spends there. Done alone.")}`;
      }
      return "";
    }

    function newCampaignHtml() {
      const L = (options && options.limits) || {};
      const k = KIND_CARDS.find(x => x.key === pickedKind);
      return `
        <div class="story-card sp-new">
          <h3 class="story-label">New campaign <span class="console-meta">its big goal until done, or ${L.cap_hours || 48}h online</span></h3>
          <div class="sp-kinds">${KIND_CARDS.map(x => `
            <button type="button" class="sp-kind${x.key === pickedKind ? " is-on" : ""}" data-kind-pick="${x.key}" aria-pressed="${x.key === pickedKind}">
              <span class="sp-kind-icon" aria-hidden="true">${x.icon}</span>
              <span class="sp-kind-name">${B.esc(x.name)}</span>
              <span class="sp-kind-line">${B.esc(x.line)}</span>
            </button>`).join("")}
          </div>
          ${k ? `
          <div class="sp-step">
            <p class="sp-step-h">${k.icon} ${B.esc(k.name)}</p>
            ${kindFieldsHtml(k.key)}
            <div class="sponsor-row sp-step-actions">
              <button type="button" class="btn btn-primary" data-act="campaign">${data.campaign ? "Start now" : "Start"}</button>
              ${data.campaign ? `<button type="button" class="btn btn-ghost" data-act="queue" title="Start it when the current campaign ends (up to 3 queued)">Queue next</button>` : ""}
              ${k.key === "nm" && nmPick ? `<button type="button" class="btn btn-ghost" data-act="wish" title="Hunt for it in turn whenever it has no campaign">Add to wishlist</button>` : ""}
              <button type="button" class="btn btn-ghost" data-kind-pick="">Cancel</button>
            </div>
          </div>` : `<p class="console-meta">Pick one to set it up.</p>`}
        </div>`;
    }

    // ── Sponsor / admin: controls ───────────────────────────────────────
    function selectHtml(id, items, placeholder, selected) {
      return `<select id="${id}" class="console-select">${placeholder ? `<option value="">${B.esc(placeholder)}</option>` : ""}${items
        .map(([value, label]) => `<option value="${B.esc(value)}"${selected != null && String(selected) === String(value) ? " selected" : ""}>${B.esc(label)}</option>`).join("")}</select>`;
    }

    // Puppetmaster: its automaton - role, head, frame, maneuvers, attachments
    // (worldbots_pets.lua; empty = its own choice). The capacity line adds up
    // what the chosen attachments cost against the head and frame's elements.
    function automatonHtml(cur, A) {
      if (!A) return "";
      const roles = A.roles.map(r => [r, r[0].toUpperCase() + r.slice(1)]);
      const heads = A.heads.map(h => [h.enum, h.name]);
      const frames = A.frames.map(f => [f.enum, f.name]);
      const mans = A.maneuvers.map(m => [m, m]);
      const atts = A.attachments.map(a => [a.id, `${a.name} (${a.elements.map((n, i) => n ? A.elements[i] + " " + n : "").filter(Boolean).join(", ")})`]);
      const chosenMan = (cur.maneuvers || []).map(n => A.maneuvers[n - 1]);
      return `
            <div class="sponsor-row">
              <span class="sponsor-label">Body</span>
              ${selectHtml("sp-auto-role", roles, "role: its choice", cur.role)}
              ${selectHtml("sp-auto-head", heads, "head: by role", cur.head)}
              ${selectHtml("sp-auto-frame", frames, "frame: by role", cur.frame)}
            </div>
            <div class="sponsor-row">
              <span class="sponsor-label">Maneuvers</span>
              ${[0, 1, 2].map(i => selectHtml(`sp-auto-man${i}`, mans, "-", chosenMan[i])).join("")}
            </div>
            <div class="sponsor-row sp-auto-atts">
              <span class="sponsor-label">Attachments</span>
              ${Array.from({ length: 12 }, (_, i) => selectHtml(`sp-auto-att${i}`, atts, "-", (cur.attachments || [])[i])).join("")}
            </div>
            <p class="console-meta sp-auto-capacity" id="sp-auto-capacity"></p>
            <div class="sponsor-row sp-ctl-actions">
              <button type="button" class="btn btn-primary" data-act="automaton">Set automaton</button>
            </div>
            <p class="console-meta">No attachments chosen: it fits a kit for the role. Chosen ones are bought (if it can afford them) and fitted in order, as far as the head and frame's elemental capacity allows. Maneuvers: up to 3, kept up in that order.</p>`;
    }

    // What the chosen attachments cost against the head + frame's capacity.
    function autoCapacity() {
      const A = options && options.automaton;
      const box = el.querySelector("#sp-auto-capacity");
      if (!A || !box) return;
      const head = A.heads.find(h => String(h.enum) === value("sp-auto-head"));
      const frame = A.frames.find(f => String(f.enum) === value("sp-auto-frame"));
      if (!head || !frame) { box.textContent = "Pick a head and frame to see their elemental capacity."; return; }
      const left = head.elements.map((n, i) => n + frame.elements[i]);
      for (let i = 0; i < 12; i++) {
        const a = A.attachments.find(x => String(x.id) === value(`sp-auto-att${i}`));
        if (a) a.elements.forEach((n, j) => { left[j] -= n; });
      }
      box.innerHTML = "Capacity left: " + left.map((n, i) => `<span${n < 0 ? ' class="is-over"' : ""}>${A.elements[i]} ${n}</span>`).join(" · ") +
        (left.some(n => n < 0) ? " - over: the last attachments won't all fit" : "");
    }

    // Sponsor / admin: the bot's other controls - tiles in a few groups, each
    // showing what's set now; one opens at a time, under its group.
    const CTL_KEY = "mimic.sponsorCtl";
    let openCtl = null;
    try { openCtl = localStorage.getItem(CTL_KEY) || null; } catch (e) { /* not kept */ }

    function controlSections() {
      const ctl = data.controls || {};
      const o = options || { jobs: [], crafts: [], zones: [], bots: [], limits: {} };
      const jobs = o.jobs.map(j => [j, j]);
      const others = o.bots.filter(b => b.charid !== charid).map(b => [b.charid, b.name]);
      const plural = (n, w) => `${n} ${w}${n === 1 ? "" : "s"}`;
      const auto = ctl.automaton || {};
      const hnm = Object.keys(ctl.hnmwish || {}).length;
      const picked = gear ? Object.values(gear.sets || {}).reduce((n, sets) =>
        n + Object.values(sets || {}).reduce((m, slots) => m + Object.values(slots || {}).filter(Boolean).length, 0), 0) : 0;
      const tagged = t => gear ? gear.items.filter(it => it.tag === t).length : 0;
      const hist = data.history || [];

      const history = hist.map(h => `
            <li class="sponsor-history-item">
              <span class="console-status is-${B.esc(h.status)}">${B.esc(STATUS_LABELS[h.status] || h.status)}</span>
              <span class="sponsor-history-detail">${B.esc(h.detail)}</span>
              <span class="console-meta">${B.esc(h.account)} · ${B.esc(clock(h.ts))}</span>
              ${h.result ? `<pre class="sponsor-history-result">${B.esc(h.result)}</pre>` : ""}
            </li>`).join("");

      return [
        { group: "Jobs", items: [
          { key: "jobs", icon: "🎭", name: "Jobs", set: !!ctl.main,
            status: ctl.main ? `${ctl.main}${ctl.sub ? "/" + ctl.sub : ""}` : "Its own choice",
            about: "The main and support job it must play. A level campaign's job comes first.",
            body: () => `
            <div class="sponsor-row">
              <span class="sponsor-label">Main / support</span>
              ${selectHtml("sp-main", jobs, null, ctl.main)} / ${selectHtml("sp-sub", jobs, "best support job", ctl.sub)}
            </div>
            <div class="sponsor-row sp-ctl-actions">
              <button type="button" class="btn btn-primary" data-act="job">Set jobs</button>
              ${ctl.main ? `<button type="button" class="btn btn-ghost" data-act="job_clear">Let it choose</button>` : ""}
            </div>` },
          { key: "career", icon: "🧭", name: "Career", set: !!ctl.career,
            status: ctl.career ? `${ctl.career}${ctl.mains == null ? " + its choice" : ctl.mains.length ? " + " + ctl.mains.join(", ") : " only"}` : "Not chosen yet",
            about: "The jobs it works towards for life. The career comes first; the other mains are levelled once it reaches 30, the furthest behind first. Subjobs are kept at half its main level, up to 37. An advanced job (PLD, DRK, BLU...) needs any job at 30 first.",
            body: () => `
            <div class="sponsor-row">
              <span class="sponsor-label">Career</span>
              ${selectHtml("sp-career", jobs, null, ctl.career)}
            </div>
            <div class="sponsor-row">
              <span class="sponsor-label">Other mains</span>
              ${[0, 1, 2, 3].map(i => selectHtml(`sp-main${i}`, i === 0 ? [["none", "no other mains"], ...jobs] : jobs, i === 0 ? "its choice" : "-",
                ctl.mains == null ? null : (i === 0 && !ctl.mains.length ? "none" : ctl.mains[i]))).join("")}
            </div>
            <div class="sponsor-row">
              <span class="sponsor-label">Subjobs to 37</span>
              ${[0, 1, 2, 3, 4].map(i => selectHtml(`sp-sjob${i}`, jobs, "-", (ctl.subs || [])[i])).join("")}
            </div>
            <div class="sponsor-row sp-ctl-actions">
              <button type="button" class="btn btn-primary" data-act="career">Set career</button>
            </div>` },
          o.automaton && ((gear && gear.jobs.some(j => j.job === "PUP")) || auto.role || auto.head || (auto.attachments || []).length) ? { key: "automaton", icon: "🤖", name: "Automaton", set: !!(auto.role || auto.head || (auto.attachments || []).length),
            status: auto.role || auto.head || (auto.attachments || []).length
              ? [auto.role, (auto.attachments || []).length ? plural(auto.attachments.length, "attachment") : null].filter(Boolean).join(" · ") || "Set by you"
              : "Its own choice",
            about: "Puppetmaster only. It refits at Shamarhaan (Bastok Markets) when next free.",
            body: () => automatonHtml(auto, o.automaton) } : null,
        ] },
        { group: "Gear", items: [
          { key: "gear-sets", icon: "🛡️", name: "Gear sets", set: picked > 0,
            status: !gear ? "Loading..." : picked ? `${plural(picked, "slot")} picked` : "Its own choice",
            about: "Pick what it wears per job and set. Empty slots are its own choice.",
            body: () => gearSetsHtml() },
          { key: "items", icon: "🎒", name: "Items", set: tagged("junk") + tagged("keep") > 0,
            status: !gear ? "Loading..." : `${tagged("junk")} junk · ${tagged("keep")} kept`,
            about: "Junk is sold (Auction House if it pays more); \"Do not remove\" is never sold or thrown away.",
            body: () => `
            <div class="sponsor-row">
              <input id="gi-filter" class="console-input" type="search" maxlength="40" placeholder="filter items" aria-label="Filter items" spellcheck="false" autocomplete="off">
            </div>
            <div class="gear-items-box">${itemsHtml()}</div>` },
          { key: "wishlist", icon: "✨", name: "Wishlist", set: (data.wishlist || []).length > 0,
            status: `${(data.wishlist || []).length} of 5 wished for`,
            about: "Gear it hunts for in turn when it has no campaign. An NM is camped for; an ordinary monster is farmed in its zone until it drops (once the bot is within a few levels of it).",
            body: () => `
            <div class="sponsor-row">
              <input id="sp-wish-search" class="console-input sp-nm-search" type="search" maxlength="40" placeholder="search an item any monster drops, e.g. shikaree ring" aria-label="Search for an item to wishlist" spellcheck="false" autocomplete="off">
            </div>
            <div class="sp-wish-results">${wishResultsHtml()}</div>` },
          bazaarData ? { key: "bazaar", icon: "🏷️", name: "Bazaar", set: bazaarData.requests.length > 0,
            status: bazaarData.requests.length ? `${plural(bazaarData.requests.length, "request")} waiting` : "No requests",
            about: `Ask it to buy augmented pieces from the <a href="bazaar.html">bazaar page</a> (up to 3 at a time). Pieces you mark Junk are listed there first.`,
            body: () => bazaarHtml() } : null,
        ] },
        { group: "Daily life", items: [
          { key: "online", icon: data.online ? "🟢" : "💤", name: "Online", set: !!ctl.hold,
            status: `${data.online ? "Online" : "Resting"}${ctl.hold ? " · kept on" : ""}`,
            about: "Bring it online or send it to rest. Kept online, its play session doesn't end (as long as few bots are held).",
            body: () => `
            <div class="sponsor-row sp-ctl-actions">
              ${data.online
                ? `<button type="button" class="btn btn-ghost" data-act="rest">Send to rest</button>`
                : `<button type="button" class="btn btn-primary" data-act="online">Bring online</button>`}
              <button type="button" class="btn btn-ghost" data-act="hold" data-on="${ctl.hold ? "0" : "1"}">${ctl.hold ? "Stop keeping online" : "Keep online"}</button>
            </div>` },
          { key: "party", icon: "👥", name: "Party", set: (ctl.bans || []).length > 0,
            status: (ctl.bans || []).length ? `${plural(ctl.bans.length, "bot")} banned` : "Parties freely",
            about: "Send it to party with another bot, or make sure it never does.",
            body: () => `
            <div class="sponsor-row">
              ${selectHtml("sp-other", others, "Pick a bot...")}
              <button type="button" class="btn btn-primary" data-act="partywith">Party with</button>
              <button type="button" class="btn btn-ghost" data-act="ban">Never party with</button>
            </div>
            <div class="sponsor-row">
              <button type="button" class="btn btn-ghost" data-act="leaveparty" title="Not during a fight; it won't look for another party for 30 minutes">Leave party</button>
              <span class="console-meta">Not during a fight; it won't look for another for 30 minutes.</span>
            </div>
            ${(ctl.bans || []).length ? `<div class="sponsor-row"><span class="sponsor-label">Banned</span>${ctl.bans.map(b =>
              `<span class="sp-chip">${B.esc(b.name)} <button type="button" class="filter-chip" data-act="unban" data-other="${b.charid}" title="Unban">✕</button></span>`).join("")}</div>` : ""}` },
          { key: "endgame", icon: "🐲", name: "Endgame", set: !!ctl.noendgame || hnm > 0,
            status: `${ctl.noendgame ? "Ignores" : "Answers"} LS calls${hnm ? ` · ${hnm} priority` : ""}`,
            about: "Linkshell endgame events, and the HNM drops it wants most.",
            body: () => `
            <div class="sponsor-row">
              <button type="button" class="btn btn-ghost" data-act="noendgame" data-on="${ctl.noendgame ? "0" : "1"}">${ctl.noendgame ? "Allow endgame recruitment" : "Ignore endgame recruitment"}</button>
              <span class="console-meta">${ctl.noendgame
                ? "Linkshell leaders can't call it away from its campaign for endgame events."
                : "Its linkshell's leader may call it away to endgame events (NMs, Dynamis) mid-campaign."}</span>
            </div>
            ${hnmDrops ? `<div class="sponsor-row">
              <span class="sponsor-label">Priority item</span>
              ${selectHtml("sp-hnm", hnmDrops.flatMap(b => b.drops.map(d => [`${b.key}:${d.item_id}`, `${b.name}: ${d.name}`])))}
              <button type="button" class="btn btn-ghost" data-act="hnmwish">Set</button>
            </div>
            <p class="console-meta">One item per boss: in its linkshell's loot council it comes first for it among those who've had the same number of HNM items (fair shares still come first).</p>
            ${hnm ? `<ul class="campaign-list">${Object.entries(ctl.hnmwish).map(([k, id]) => {
              const b = hnmDrops.find(x => x.key === k); const d = b && b.drops.find(x => x.item_id === id);
              return `<li>${B.esc(b ? b.name : k)}: <strong>${B.esc(d ? d.name : String(id))}</strong> <button type="button" class="filter-chip" data-act="hnmwish_clear" data-boss="${B.esc(k)}" title="Clear">✕</button></li>`;
            }).join("")}</ul>` : ""}` : ""}` },
          { key: "history", icon: "🕘", name: "History", set: false,
            status: hist.length ? `Last: ${B.ago(hist[0].ts)}` : "Nothing yet",
            about: "What you've asked it to do, and how it went.",
            body: () => history ? `<ul class="sponsor-history">${history}</ul>` : `<p class="rel-empty">Nothing done yet.</p>` },
        ] },
      ].map(g => ({ group: g.group, items: g.items.filter(Boolean) }));
    }

    function controlsHtml() {
      const groups = controlSections();
      const tile = t => `
              <button type="button" class="sp-ctl${t.key === openCtl ? " is-on" : ""}${t.set ? " is-set" : ""}" data-ctl="${t.key}" aria-expanded="${t.key === openCtl}">
                <span class="sp-ctl-icon" aria-hidden="true">${t.icon}</span>
                <span class="sp-ctl-name">${B.esc(t.name)}</span>
                <span class="sp-ctl-status">${B.esc(t.status)}</span>
              </button>`;
      return `
        <div class="story-card sponsor-controls">
          <h3 class="story-label">${data.mine ? "Bot controls" : "Bot controls (admin)"} <span class="console-meta">highlighted: set by you</span></h3>
          ${groups.map(g => {
            const open = g.items.find(t => t.key === openCtl);
            return `
          <div class="sp-ctl-group">
            <p class="sp-ctl-group-h">${B.esc(g.group)}</p>
            <div class="sp-ctls">${g.items.map(tile).join("")}</div>
            ${open ? `
            <div class="sp-ctl-panel" data-panel="${open.key}">
              <div class="sp-ctl-panel-h">
                <p class="sp-step-h">${open.icon} ${B.esc(open.name)}</p>
                <button type="button" class="filter-chip" data-ctl="" title="Close">✕</button>
              </div>
              <p class="console-meta sp-ctl-about">${open.about}</p>
              ${open.body()}
            </div>` : ""}
          </div>`;
          }).join("")}
        </div>`;
    }

    function render() {
      if (!data) return;
      const canControl = data.mine || data.admin;
      // Keep what the sponsor has picked or typed across the redraw.
      const kept = {};
      el.querySelectorAll("select[id], input[id]").forEach(f => { kept[f.id] = f.value; });
      const focused = document.activeElement && el.contains(document.activeElement) ? document.activeElement.id : null;

      const msg = canControl && message ? `<p class="sponsor-message">${B.esc(message)}</p>` : "";
      const body = campaignHtml() + (canControl ? newCampaignHtml() + controlsHtml() : "");
      el.innerHTML = body ? `<h2 class="section-label">Campaign</h2>${msg}${body}` : "";

      Object.entries(kept).forEach(([id, v]) => {
        const f = el.querySelector("#" + id);
        if (f && [...(f.options || [{ value: v }])].some(o => o.value === v)) f.value = v;
      });
      autoCapacity();
      if (focused && el.querySelector("#" + focused)) el.querySelector("#" + focused).focus();
    }

    function value(id) {
      const f = el.querySelector("#" + id);
      return f ? f.value : "";
    }

    // The augmented bazaar: its requests (bought on its next Auction Counter
    // visit, gil permitting), what it has up for sale, and what it bought.
    function bazaarHtml() {
      const z = bazaarData;
      if (!z) return "";
      const gil = n => `${Number(n).toLocaleString()} gil`;
      const reqs = z.requests.map(r => `
        <li>${r.item ? `<strong>${B.esc(r.item.name)}</strong> for ${gil(r.item.price)}` : `listing #${r.listing} <span class="console-meta">(gone)</span>`}
          <span class="console-meta">- up to ${gil(r.max_price)}${r.note ? ` · ${B.esc(r.note.replace(/^.*?: /, ""))}` : " · waiting for its next Auction Counter visit"}</span>
          <button type="button" class="filter-chip" data-act="bazaar_cancel" data-n="${r.n}" title="Cancel this request">✕</button></li>`).join("");
      const past = (z.past_requests || []).slice(0, 5).map(r => `
        <li class="console-meta">${B.esc(r.name || "a piece")} - ${B.esc(r.status)}${r.closed_at ? ` ${B.ago(r.closed_at)}` : ""}</li>`).join("");
      const listed = z.listed.map(l => `<li>${B.esc(l.name)} <span class="console-meta">${gil(l.price)}${l.junk ? " · your junk" : ""}</span></li>`).join("");
      const bought = z.bought.slice(0, 5).map(l => `<li>${B.esc(l.name)} <span class="console-meta">${gil(l.price)} · ${B.ago(l.closed_at)}</span></li>`).join("");
      return `
            <p class="sponsor-label">Requests</p>
            ${reqs ? `<ul class="campaign-list">${reqs}</ul>` : `<p class="rel-empty">No requests - <a href="bazaar.html">browse the bazaar</a>.</p>`}
            ${past ? `<ul class="campaign-list">${past}</ul>` : ""}
            ${listed ? `<p class="sponsor-label">Up for sale</p><ul class="campaign-list">${listed}</ul>` : ""}
            ${bought ? `<p class="sponsor-label">Bought lately</p><ul class="campaign-list">${bought}</ul>` : ""}`;
    }

    function payloadFor(button) {
      const act = button.dataset.act;
      if (act === "bazaar_cancel") return { action: act, n: button.dataset.n };
      if (act === "wish") return { action: act, nm: nmPick && nmPick.nm.id, item: nmPick && nmPick.item_id };
      if (act === "queue_remove") return { action: act, n: button.dataset.n };
      if (act === "wish_remove") return { action: act, item: button.dataset.item };
      if (act === "campaign" || act === "queue") {
        const kind = pickedKind;
        if (kind === "level") return { action: act, kind, job: value("sp-level-job"), level: value("sp-level-to") };

        if (kind === "craft") return { action: act, kind, craft: value("sp-craft"), level: value("sp-craft-to") };
        if (kind === "nm") return nmPick
          ? { action: act, kind, count: value("sp-nm-count"), nm: nmPick.nm.id, item: nmPick.item_id }
          : { action: act, kind, count: value("sp-nm-count"), nm: 0 };
        if (kind === "treasure") return { action: act, kind, count: value("sp-tr-count"), grade: value("sp-tr-grade") };
        if (kind === "story") return { action: act, kind, count: value("sp-story-count"), story: value("sp-story") };
        if (kind === "merits") return { action: act, kind, count: value("sp-merit-count") };
        if (kind === "gather") return { action: act, kind, count: value("sp-gather-count"), helm: value("sp-gather-helm") };
        if (kind === "fish") return { action: act, kind, count: value("sp-fish-count") };
        if (kind === "gil") return { action: act, kind, amount: value("sp-gil-amount") };
        return { action: act, kind, zone: value("sp-zone"), hours: value("sp-zone-hours") };
      }
      if (act === "job") return { action: act, main: value("sp-main"), sub: value("sp-sub") };
      if (act === "automaton") return { action: act, role: value("sp-auto-role"), head: value("sp-auto-head"), frame: value("sp-auto-frame"),
        maneuvers: [0, 1, 2].map(i => value(`sp-auto-man${i}`)).filter(Boolean),
        attachments: Array.from({ length: 12 }, (_, i) => value(`sp-auto-att${i}`)).filter(Boolean) };
      if (act === "career") return { action: act, career: value("sp-career"),
        mains: [0, 1, 2, 3].map(i => value(`sp-main${i}`)), subs: [0, 1, 2, 3, 4].map(i => value(`sp-sjob${i}`)) };
      if (act === "hold" || act === "noendgame") return { action: act, on: button.dataset.on === "1" };
      if (act === "hnmwish") { const [boss, item] = (value("sp-hnm") || ":").split(":"); return { action: act, boss, item }; }
      if (act === "hnmwish_clear") return { action: "hnmwish", boss: button.dataset.boss, item: 0 };
      if (act === "partywith" || act === "ban") return { action: act, other: value("sp-other") };
      if (act === "unban") return { action: act, other: button.dataset.other };
      return { action: act };
    }

    async function act(button) {
      return sendAction(payloadFor(button), button);
    }

    async function sendAction(payload, button) {
      if (payload.action === "campaign" && data.campaign &&
          !confirm(`Replace the current campaign ("${data.campaign.text}")?`)) return;
      if ((payload.action === "partywith" || payload.action === "ban") && !payload.other) {
        message = "Pick a bot first.";
        render();
        return;
      }

      button.disabled = true;
      const r = await post(`/api/bots/${charid}/sponsor/actions`, payload);
      message = r.ok
        ? (r.body.saved ? `${r.body.detail} - saved; it applies when ${data.online ? "the server picks it up" : "the bot logs in"}.` : `${r.body.detail} - sent to the server.`)
        : (r.body.error || `That didn't work (HTTP ${r.status}).`);
      if (r.ok && (payload.action === "campaign" || payload.action === "queue")) { pickedKind = null; nmPick = null; }
      fastUntil = Date.now() + FAST_FOR_MS;
      await refresh();
    }

    // A refresh's redraw: skipped when nothing changed, and held back while a
    // drop-down or text box in the panel is in use - rebuilding the panel
    // closed an open selection box every tick. Drawn once focus leaves it.
    let lastDrawn = "", pendingDraw = false;
    function renderSoon() {
      const key = JSON.stringify([data, message, options ? 1 : 0]);
      if (key === lastDrawn) return;
      const active = document.activeElement;
      if (active && el.contains(active) && /^(SELECT|INPUT|TEXTAREA)$/.test(active.tagName)) {
        pendingDraw = true;
        return;
      }
      lastDrawn = key;
      pendingDraw = false;
      render();
    }

    el.addEventListener("focusout", () => {
      // After focus has moved on (to something outside the panel, or nowhere).
      setTimeout(() => { if (pendingDraw) renderSoon(); }, 0);
    });

    async function refresh() {
      clearTimeout(timer);
      try {
        data = await B.getJson(`/api/bots/${charid}/sponsor`);
        if (data.mine || data.admin) {
          try { bazaarData = await B.getJson(`/api/bots/${charid}/bazaar`); } catch (e) { /* kept */ }
          if (!hnmDrops) {
            try { hnmDrops = (await B.getJson(`/api/endgame/drops`)).bosses || null; } catch (e) { /* later */ }
          }
        }
        if ((data.mine || data.admin) && !options) {
          options = await B.getJson("/api/sponsor/options");
        }
        if ((data.mine || data.admin) && !gear) loadGear();
        renderSoon();
      } catch (e) { /* try again next time */ }

      const waiting = data && (data.history || []).some(h => h.status === "pending" || h.status === "running");
      timer = setTimeout(refresh, waiting || Date.now() < fastUntil ? FAST_MS : SLOW_MS);
    }

    el.addEventListener("change", ev => {
      if (/^sp-auto-/.test(ev.target.id)) autoCapacity();
      if (ev.target.id === "gs-job") { gearJob = ev.target.value; render(); }
      if (ev.target.id === "gs-set") { gearSet = ev.target.value; render(); }
      if (ev.target.dataset && ev.target.dataset.gearSlot !== undefined) {
        saveGear({ kind: "set", job: gearJob, set: gearSet, slot: Number(ev.target.dataset.gearSlot), item: Number(ev.target.value) });
      }
    });
    // NM search: matches any part of the name, ignoring case ("leaping").
    el.addEventListener("input", ev => {
      if (ev.target.id === "gi-filter") {
        itemFilter = ev.target.value;
        const box = el.querySelector(".gear-items-box");
        if (box) box.innerHTML = itemsHtml();
        return;
      }
      if (ev.target.id === "sp-wish-search") {
        clearTimeout(wishTimer);
        const wq = ev.target.value.trim();
        wishTimer = setTimeout(async () => {
          try {
            wishResults = wq.length < 2 ? [] : (await B.getJson(`/api/sponsor/drops?q=${encodeURIComponent(wq)}`)).items || [];
          } catch (e) { wishResults = []; }
          const box = el.querySelector(".sp-wish-results");
          if (box) box.innerHTML = wq.length >= 2 && !wishResults.length ? `<span class="console-meta">Nothing drops an item called that.</span>` : wishResultsHtml();
        }, 250);
        return;
      }
      if (ev.target.id !== "sp-nm-search") return;
      clearTimeout(nmTimer);
      const q = ev.target.value.trim();
      nmTimer = setTimeout(async () => {
        try {
          nmResults = q.length < 2 ? [] : (await B.getJson(`/api/sponsor/nmdrops?q=${encodeURIComponent(q)}`)).items || [];
        } catch (e) { nmResults = []; }
        const box = el.querySelector(".sp-nm-results");
        if (box) box.innerHTML = q.length >= 2 && !nmResults.length ? `<span class="console-meta">No NM drops an item called that.</span>` : nmResultsHtml();
      }, 250);
    });
    el.addEventListener("click", ev => {
      const ctlTile = ev.target.closest("[data-ctl]");
      if (ctlTile) {
        const key = ctlTile.dataset.ctl;
        openCtl = key && key !== openCtl ? key : null;
        try { if (openCtl) localStorage.setItem(CTL_KEY, openCtl); else localStorage.removeItem(CTL_KEY); } catch (e) { /* not kept */ }
        render();
        const panel = openCtl && el.querySelector(".sp-ctl-panel");
        if (panel) panel.scrollIntoView({ block: "nearest", behavior: "smooth" });
        return;
      }
      const pick = ev.target.closest("[data-kind-pick]");
      if (pick) {
        pickedKind = pick.dataset.kindPick && pick.dataset.kindPick !== pickedKind ? pick.dataset.kindPick : null;
        render();
        const step = pickedKind && el.querySelector(".sp-step");
        if (step) {
          const first = step.querySelector("select, input");
          if (first) first.focus({ preventScroll: true });
          step.scrollIntoView({ block: "nearest", behavior: "smooth" });
        }
        return;
      }
      const wishHit = ev.target.closest("[data-wish-mob]");
      if (wishHit) {
        wishResults = [];
        const s = el.querySelector("#sp-wish-search");
        if (s) s.value = "";
        sendAction({ action: "wish", nm: wishHit.dataset.wishMob, item: wishHit.dataset.item }, wishHit);
        return;
      }
      const hit = ev.target.closest("[data-nm]");
      if (hit) {
        const it = nmResults.find(i => String(i.item_id) === hit.dataset.item);
        const nm = it && it.nms.find(n => String(n.id) === hit.dataset.nm);
        nmPick = nm ? { item_id: it.item_id, itemName: it.name, nm } : null;
        nmResults = [];
        render();
        return;
      }
      const tagButton = ev.target.closest("[data-tag]");
      if (tagButton) {
        const item = Number(tagButton.dataset.item);
        const it = gear && gear.items.find(i => i.item_id === item);
        const tag = it && it.tag === tagButton.dataset.tag ? "none" : tagButton.dataset.tag; // click again to clear
        saveGear({ kind: "tag", item, tag });
        return;
      }
      if (ev.target.closest("[data-nm-clear]")) {
        nmPick = null;
        render();
        return;
      }
      const button = ev.target.closest("[data-act]");
      if (button) act(button);
    });

    // The live view's item menu changed a tag or set: reload ours.
    document.addEventListener("mimic:gear-changed", ev => {
      if (ev.detail && ev.detail.source === "panel") return;
      if (gear) { gearLoading = false; loadGear(); }
    });

    refresh();
  }

  window.MimicSponsorPanel = { mount };
})();
