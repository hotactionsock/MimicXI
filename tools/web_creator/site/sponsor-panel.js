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
    // take entries off).
    function listsHtml() {
      const canControl = data.mine || data.admin;
      const q = data.queue || [], w = data.wishlist || [];
      if (!q.length && !w.length) return "";
      const off = (act, attr) => canControl ? ` <button type="button" class="filter-chip" data-act="${act}" ${attr} title="Take it off">✕</button>` : "";
      return `
        <div class="story-card campaign-lists">
          ${q.length ? `<p class="campaign-list-h">Up next <span class="console-meta">(${q.length} of 3 queued)</span></p>
            <ol class="campaign-list">${q.map(e => `<li>${B.esc(e.text)}${off("queue_remove", `data-n="${e.n}"`)}</li>`).join("")}</ol>` : ""}
          ${w.length ? `<p class="campaign-list-h">Wishlist <span class="console-meta">- hunted in turn when it has no campaign</span></p>
            <ol class="campaign-list">${w.map(e => `<li><strong>${B.esc(e.name)}</strong> <span class="console-meta">from ${B.esc(e.nm)}${e.zone ? ` (${B.esc(e.zone)})` : ""}</span>${off("wish_remove", `data-item="${e.item}"`)}</li>`).join("")}</ol>` : ""}
        </div>`;
    }

    function campaignHtml() {
      const c = data.campaign;
      const sponsorLine = data.sponsor
        ? `<p class="sponsor-by"><strong>Sponsored Character</strong>${data.mine ? " (yours)" : (data.sponsor.account ? ` · ${B.esc(data.sponsor.account)}` : "")}</p>` : "";
      if (!c) {
        return sponsorLine ? `<div class="story-card campaign-card">${sponsorLine}<p class="rel-empty">No campaign right now - it follows its own plans.</p></div>` : "";
      }

      const pct = c.target ? Math.min(100, Math.round(c.current / c.target * 100)) : 0;
      const capPct = Math.min(100, Math.round(c.online_sec / c.cap_sec * 100));
      return `
        <div class="story-card campaign-card">
          ${sponsorLine}
          <p class="personality-label">${B.esc(c.text)}</p>
          <div class="campaign-bar" title="${c.current} of ${c.target}"><span style="width:${pct}%"></span></div>
          <p class="campaign-facts">
            <span>${c.current} of ${c.target}${c.kind === "zone" ? " hours" : ""}</span>
            <span>${hours(c.online_sec)}h of ${hours(c.cap_sec)}h online used${capPct >= 80 ? " - nearly out of time" : ""}</span>
            <span>${B.esc(SOURCE_LABELS[c.source] || "")}${c.started ? `, ${B.ago(c.started)}` : ""}</span>
          </p>
          ${nmTickerHtml(c)}
          ${treasureHtml(c)}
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
          <details class="sponsor-group" data-group="automaton"${groupOpen("automaton")}>
            <summary class="sponsor-h">Automaton <span class="console-meta">Puppetmaster: ${cur.role || cur.head || (cur.attachments || []).length ? "set by you" : "its own choice"} - it refits at Shamarhaan (Bastok Markets) when next free</span></summary>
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
            <div class="sponsor-row">
              <button type="button" class="btn btn-primary" data-act="automaton">Set automaton</button>
            </div>
            <p class="console-meta">No attachments chosen: it fits a kit for the role. Chosen ones are bought (if it can afford them) and fitted in order, as far as the head and frame's elemental capacity allows. Maneuvers: up to 3, kept up in that order.</p>
          </details>`;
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

    function controlsHtml() {
      const ctl = data.controls || {};
      const o = options || { jobs: [], crafts: [], zones: [], bots: [], limits: {} };
      const L = o.limits || {};
      const jobs = o.jobs.map(j => [j, j]);
      const others = o.bots.filter(b => b.charid !== charid).map(b => [b.charid, b.name]);

      const history = (data.history || []).map(h => `
            <li class="sponsor-history-item">
              <span class="console-status is-${B.esc(h.status)}">${B.esc(STATUS_LABELS[h.status] || h.status)}</span>
              <span class="sponsor-history-detail">${B.esc(h.detail)}</span>
              <span class="console-meta">${B.esc(h.account)} · ${B.esc(clock(h.ts))}</span>
              ${h.result ? `<pre class="sponsor-history-result">${B.esc(h.result)}</pre>` : ""}
            </li>`).join("");

      return `
        <div class="story-card sponsor-controls">
          <h3 class="story-label">${data.mine ? "Your controls" : "Sponsor controls (admin)"}</h3>
          ${message ? `<p class="sponsor-message">${B.esc(message)}</p>` : ""}

          <details class="sponsor-group" data-group="campaign"${groupOpen("campaign")}>
            <summary class="sponsor-h">Campaign <span class="console-meta">its big goal until done, or ${L.cap_hours || 48}h online</span></summary>
            <div class="sponsor-row">
              ${selectHtml("sp-kind", [["level", "Level a job"], ["craft", "Raise a craft"], ["nm", "Hunt notorious monsters"], ["zone", "Train in a zone"], ["treasure", "Hunt for treasure"], ["story", "Work on its story"]])}
              <span class="sp-fields" data-kind="level">${selectHtml("sp-level-job", jobs)} to level <input id="sp-level-to" class="sponsor-num" type="number" min="2" max="${L.job_level || 75}" value="30"></span>
              <span class="sp-fields" data-kind="craft" hidden>${selectHtml("sp-craft", o.crafts.map(c => [c.id, c.name]))} to <input id="sp-craft-to" class="sponsor-num" type="number" min="1" max="${L.craft_level || 30}" value="10"></span>
              <span class="sp-fields" data-kind="nm" hidden>
                ${nmPick
                  ? `get <input id="sp-nm-count" class="sponsor-num" type="number" min="1" max="${L.nm_count || 20}" value="1"> ${B.esc(nmPick.itemName)} from ${nmLabel(nmPick.nm)} <button type="button" class="filter-chip" data-nm-clear="1" title="Any NMs instead">✕</button>`
                  : `get <input id="sp-nm-search" class="console-input sp-nm-search" type="search" maxlength="40" placeholder="search an item an NM drops, e.g. bounding boots" aria-label="Search for an item an NM drops" spellcheck="false" autocomplete="off">
                     <span class="console-meta">- or beat</span> <input id="sp-nm-count" class="sponsor-num" type="number" min="1" max="${L.nm_count || 20}" value="3"> <span class="console-meta">NMs (any, best for gear)</span>`}
                <span class="sp-nm-results">${nmPick ? "" : nmResultsHtml()}</span>
              </span>
              <span class="sp-fields" data-kind="zone" hidden>${selectHtml("sp-zone", o.zones.map(z => [z.id, z.name]))} for <input id="sp-zone-hours" class="sponsor-num" type="number" min="1" max="${L.zone_hours || 24}" value="3"> h</span>
              <span class="sp-fields" data-kind="treasure" hidden>open <input id="sp-tr-count" class="sponsor-num" type="number" min="1" max="${L.caskets || 30}" value="5">
                ${selectHtml("sp-tr-grade", [["any", "caskets (any)"], ["locked", "locked caskets (brown or Gold)"], ["gold", "Gold caskets"]])}
                <span class="console-meta">grinding monsters at its level where caskets drop - limit points too at 75. A THF in the party finds far more Gold.</span></span>
              <span class="sp-fields" data-kind="story" hidden>complete <input id="sp-story-count" class="sponsor-num" type="number" min="1" max="${L.story || 10}" value="3">
                ${selectHtml("sp-story", (o.stories || []).map(st => [st.id, st.rank > 1 ? `${st.name} (nation rank ${st.rank}+)` : st.name]))}
                <span class="console-meta">one after another, no breaks between them - levelling meanwhile when the next one needs more levels. Mission battlefields are fought with a party.</span></span>
              <button type="button" class="btn btn-primary" data-act="campaign">${data.campaign ? "Start now" : "Start"}</button>
              <button type="button" class="btn btn-ghost" data-act="queue" title="Start it when the current campaign ends (up to 3 queued)">Queue</button>
              ${nmPick ? `<button type="button" class="btn btn-ghost" data-act="wish" title="Hunt for it in turn whenever it has no campaign">Add to wishlist</button>` : ""}
              ${data.campaign ? `<button type="button" class="btn btn-ghost" data-act="campaign_clear">Call off</button>` : ""}
            </div>
            <div class="sponsor-row">
              <button type="button" class="btn btn-ghost" data-act="noendgame" data-on="${ctl.noendgame ? "0" : "1"}">${ctl.noendgame ? "Allow endgame recruitment" : "Ignore endgame recruitment"}</button>
              <span class="console-meta">${ctl.noendgame
                ? "Linkshell leaders can't call it away from its campaign for endgame events."
                : "Its linkshell's leader may call it away to endgame events (NMs, Dynamis) mid-campaign."}</span>
            </div>
            ${hnmDrops ? `<div class="sponsor-row">
              ${selectHtml("sp-hnm", hnmDrops.flatMap(b => b.drops.map(d => [`${b.key}:${d.item_id}`, `${b.name}: ${d.name}`])))}
              <button type="button" class="btn btn-ghost" data-act="hnmwish">Set as priority item</button>
              <span class="console-meta">One item per boss: in its linkshell's loot council it comes first for it among those who've had the same number of HNM items (fair shares still come first).</span>
            </div>
            ${Object.keys(ctl.hnmwish || {}).length ? `<ul class="campaign-list">${Object.entries(ctl.hnmwish).map(([k, id]) => {
              const b = hnmDrops.find(x => x.key === k); const d = b && b.drops.find(x => x.item_id === id);
              return `<li>${B.esc(b ? b.name : k)}: <strong>${B.esc(d ? d.name : String(id))}</strong> <button type="button" class="btn btn-ghost" data-act="hnmwish_clear" data-boss="${B.esc(k)}">Clear</button></li>`;
            }).join("")}</ul>` : ""}` : ""}
          </details>

          <details class="sponsor-group" data-group="wishlist"${groupOpen("wishlist")}>
            <summary class="sponsor-h">Wishlist <span class="console-meta">${(data.wishlist || []).length} of 5 - gear it hunts for in turn when it has no campaign</span></summary>
            <div class="sponsor-row">
              <input id="sp-wish-search" class="console-input sp-nm-search" type="search" maxlength="40" placeholder="search an item any monster drops, e.g. shikaree ring" aria-label="Search for an item to wishlist" spellcheck="false" autocomplete="off">
            </div>
            <div class="sp-wish-results">${wishResultsHtml()}</div>
            <p class="console-meta">Pick the monster to get it from. An NM is camped for; an ordinary monster is farmed in its zone until it drops (once the bot is within a few levels of it).</p>
          </details>

          <details class="sponsor-group" data-group="jobs"${groupOpen("jobs")}>
            <summary class="sponsor-h">Jobs <span class="console-meta">${ctl.main ? `now told: ${B.esc(ctl.main)}${ctl.sub ? "/" + B.esc(ctl.sub) : ""}` : "its own choice"}</span></summary>
            <div class="sponsor-row">
              ${selectHtml("sp-main", jobs)} / ${selectHtml("sp-sub", jobs, "best support job")}
              <button type="button" class="btn btn-primary" data-act="job">Set jobs</button>
              ${ctl.main ? `<button type="button" class="btn btn-ghost" data-act="job_clear">Let it choose</button>` : ""}
            </div>
          </details>

          <details class="sponsor-group" data-group="career"${groupOpen("career")}>
            <summary class="sponsor-h">Career <span class="console-meta">${ctl.career
              ? `now: ${B.esc(ctl.career)}${ctl.mains == null ? " + its choice" : ctl.mains.length ? ` + ${B.esc(ctl.mains.join(", "))}` : ", no other mains"}${(ctl.subs || []).length ? ` · subs ${B.esc(ctl.subs.join(", "))}` : ""}`
              : "not chosen yet"} - the jobs it works towards for life</span></summary>
            <div class="sponsor-row">
              <span class="sponsor-label">Mains</span>
              ${selectHtml("sp-career", jobs, null, ctl.career)}
              ${[0, 1, 2, 3].map(i => selectHtml(`sp-main${i}`, i === 0 ? [["none", "no other mains"], ...jobs] : jobs, i === 0 ? "its choice" : "-",
                ctl.mains == null ? null : (i === 0 && !ctl.mains.length ? "none" : ctl.mains[i]))).join("")}
            </div>
            <div class="sponsor-row">
              <span class="sponsor-label">Subjobs to 37</span>
              ${[0, 1, 2, 3, 4].map(i => selectHtml(`sp-sjob${i}`, jobs, "-", (ctl.subs || [])[i])).join("")}
              <button type="button" class="btn btn-primary" data-act="career">Set career</button>
            </div>
            <p class="console-meta">The career comes first; the other mains are levelled once it reaches 30, the furthest behind first. Subjobs are kept at half its main level, up to 37. An advanced job (PLD, DRK, BLU...) needs any job at 30 first.</p>
          </details>

          ${automatonHtml(ctl.automaton || {}, o.automaton)}

          ${bazaarHtml()}

          <details class="sponsor-group" data-group="online"${groupOpen("online")}>
            <summary class="sponsor-h">Online <span class="console-meta">${data.online ? "in the world" : "resting"}${ctl.hold ? " · kept online" : ""}</span></summary>
            <div class="sponsor-row">
              ${data.online
                ? `<button type="button" class="btn btn-ghost" data-act="rest">Send to rest</button>`
                : `<button type="button" class="btn btn-primary" data-act="online">Bring online</button>`}
              <button type="button" class="btn btn-ghost" data-act="hold" data-on="${ctl.hold ? "0" : "1"}">${ctl.hold ? "Stop keeping online" : "Keep online"}</button>
            </div>
          </details>

          <details class="sponsor-group" data-group="party"${groupOpen("party")}>
            <summary class="sponsor-h">Party</summary>
            <div class="sponsor-row">
              ${selectHtml("sp-other", others, "Pick a bot…")}
              <button type="button" class="btn btn-primary" data-act="partywith">Party with</button>
              <button type="button" class="btn btn-ghost" data-act="ban">Never party with</button>
            </div>
            <div class="sponsor-row">
              <button type="button" class="btn btn-ghost" data-act="leaveparty" title="Not during a fight; it won't look for another party for 30 minutes">Leave party</button>
            </div>
            ${(ctl.bans || []).length ? `<p class="console-meta sponsor-bans">Banned: ${ctl.bans.map(b =>
              `${B.esc(b.name)} <button type="button" class="filter-chip" data-act="unban" data-other="${b.charid}">Unban</button>`).join(" ")}</p>` : ""}
          </details>

          <details class="sponsor-group" data-group="gear-sets"${groupOpen("gear-sets")}>
            <summary class="sponsor-h">Gear sets <span class="console-meta">pick what it wears per job; empty slots are its own choice</span></summary>
            ${gearSetsHtml()}
          </details>

          <details class="sponsor-group" data-group="items"${groupOpen("items")}>
            <summary class="sponsor-h">Items <span class="console-meta">junk is sold (auction house if it pays more); "do not remove" is never sold or thrown away</span></summary>
            <div class="sponsor-row">
              <input id="gi-filter" class="console-input" type="search" maxlength="40" placeholder="filter items" aria-label="Filter items" spellcheck="false" autocomplete="off">
            </div>
            <div class="gear-items-box">${itemsHtml()}</div>
          </details>

          <details class="sponsor-group" data-group="history"${groupOpen("history")}>
            <summary class="sponsor-h">History</summary>
            ${history ? `<ul class="sponsor-history">${history}</ul>` : `<p class="rel-empty">Nothing done yet.</p>`}
          </details>
        </div>`;
    }

    function render() {
      if (!data) return;
      const canControl = data.mine || data.admin;
      // Keep what the sponsor has picked or typed across the redraw.
      const kept = {};
      el.querySelectorAll("select[id], input[id]").forEach(f => { kept[f.id] = f.value; });
      const focused = document.activeElement && el.contains(document.activeElement) ? document.activeElement.id : null;

      const campaign = campaignHtml() + listsHtml();
      const body = campaign + (canControl ? controlsHtml() : "");
      el.innerHTML = body ? `<h2 class="section-label">Campaign</h2>${body}` : "";

      Object.entries(kept).forEach(([id, v]) => {
        const f = el.querySelector("#" + id);
        if (f && [...(f.options || [{ value: v }])].some(o => o.value === v)) f.value = v;
      });
      if (el.querySelector("#sp-kind")) showKind(el.querySelector("#sp-kind").value);
      autoCapacity();
      if (focused && el.querySelector("#" + focused)) el.querySelector("#" + focused).focus();
    }

    function showKind(kind) {
      el.querySelectorAll(".sp-fields").forEach(f => { f.hidden = f.dataset.kind !== kind; });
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
          <details class="sponsor-group" data-group="bazaar"${groupOpen("bazaar")}>
            <summary class="sponsor-h">Bazaar <span class="console-meta">${z.requests.length ? `${z.requests.length} request${z.requests.length === 1 ? "" : "s"} waiting` : "augmented gear"} - <a href="bazaar.html">browse</a></span></summary>
            <p class="console-meta">Ask it to buy a piece from the <a href="bazaar.html">bazaar page</a> (up to 3 at a time). Augmented pieces you mark Junk are listed there first.</p>
            ${reqs ? `<ul class="campaign-list">${reqs}</ul>` : `<p class="rel-empty">No requests.</p>`}
            ${past ? `<ul class="campaign-list">${past}</ul>` : ""}
            ${listed ? `<div class="sponsor-label">Up for sale</div><ul class="campaign-list">${listed}</ul>` : ""}
            ${bought ? `<div class="sponsor-label">Bought lately</div><ul class="campaign-list">${bought}</ul>` : ""}
          </details>`;
    }

    function payloadFor(button) {
      const act = button.dataset.act;
      if (act === "bazaar_cancel") return { action: act, n: button.dataset.n };
      if (act === "wish") return { action: act, nm: nmPick && nmPick.nm.id, item: nmPick && nmPick.item_id };
      if (act === "queue_remove") return { action: act, n: button.dataset.n };
      if (act === "wish_remove") return { action: act, item: button.dataset.item };
      if (act === "campaign" || act === "queue") {
        const kind = value("sp-kind");
        if (kind === "level") return { action: act, kind, job: value("sp-level-job"), level: value("sp-level-to") };

        if (kind === "craft") return { action: act, kind, craft: value("sp-craft"), level: value("sp-craft-to") };
        if (kind === "nm") return nmPick
          ? { action: act, kind, count: value("sp-nm-count"), nm: nmPick.nm.id, item: nmPick.item_id }
          : { action: act, kind, count: value("sp-nm-count"), nm: 0 };
        if (kind === "treasure") return { action: act, kind, count: value("sp-tr-count"), grade: value("sp-tr-grade") };
        if (kind === "story") return { action: act, kind, count: value("sp-story-count"), story: value("sp-story") };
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
      fastUntil = Date.now() + FAST_FOR_MS;
      await refresh();
    }

    // Which control groups are open (Campaign by default), kept per viewer.
    const GROUPS_KEY = "mimic.sponsorGroups";
    let openGroups;
    try { openGroups = new Set(JSON.parse(localStorage.getItem(GROUPS_KEY)) || ["campaign"]); }
    catch (e) { openGroups = new Set(["campaign"]); }
    function groupOpen(key) { return openGroups.has(key) ? " open" : ""; }

    // toggle doesn't bubble: listen in the capture phase.
    el.addEventListener("toggle", ev => {
      const g = ev.target.dataset && ev.target.dataset.group;
      if (!g) return;
      if (ev.target.open) openGroups.add(g); else openGroups.delete(g);
      try { localStorage.setItem(GROUPS_KEY, JSON.stringify([...openGroups])); } catch (e) { /* not kept */ }
    }, true);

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
      if (ev.target.id === "sp-kind") showKind(ev.target.value);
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
