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

  const SOURCE_LABELS = { sponsor: "Chosen by its sponsor", vote: "Chosen by a public vote", gm: "Set by a game master" };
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
    let nmTimer = null;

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

    // ── Gear sets and item tags (sponsor_gear.py) ──────────────────────
    let gear = null;        // GET /sponsor/gear: items, sets, jobs, slots
    let gearJob = null;     // job whose sets are being edited (defaults to its main job)
    let gearSet = "engaged";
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

    function gearSetsHtml() {
      if (!gear) return `<p class="rel-empty">Loading its gear…</p>`;
      const job = jobInfo();
      if (!job) return "";
      if (!job.sets.some(st => st.id === gearSet)) gearSet = job.sets[0].id;
      const chosen = ((gear.sets[gearJob] || {})[gearSet]) || {};
      const weapons = gearSet === "weapons";
      const jobBit = 1 << (job.bit - 1);

      const rows = gear.slots.filter(sl => sl.weapon === weapons).map(sl => {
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
              ${fits.map(it => `<option value="${it.item_id}"${it.item_id === current ? " selected" : ""} title="${B.esc(statList(cards[it.item_id]).join("  "))}">${B.esc(it.name)}${it.level ? ` · Lv ${it.level}` : ""}</option>`).join("")}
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
        <div class="gear-slots">${rows}</div>
        ${totals.length ? `<div class="gear-totals"><span class="gear-totals-label">Set totals</span>${totals.map(s => `<span>${B.esc(s)}</span>`).join("")}</div>` : ""}`;
    }

    function itemsHtml() {
      if (!gear) return "";
      const q = itemFilter.trim().toLowerCase();
      const shown = gear.items.filter(it => !q || it.name.toLowerCase().includes(q));
      const rows = shown.map(it => `
        <li class="gear-item${it.tag ? " is-" + it.tag : ""}">
          <span class="gear-item-name">${B.esc(it.name)}${it.quantity > 1 ? ` ×${it.quantity}` : ""}${it.equipped ? ` <span class="console-meta">worn</span>` : ""}</span>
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
    function selectHtml(id, items, placeholder) {
      return `<select id="${id}" class="console-select">${placeholder ? `<option value="">${B.esc(placeholder)}</option>` : ""}${items
        .map(([value, label]) => `<option value="${B.esc(value)}">${B.esc(label)}</option>`).join("")}</select>`;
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
              ${selectHtml("sp-kind", [["level", "Level a job"], ["craft", "Raise a craft"], ["nm", "Hunt notorious monsters"], ["zone", "Train in a zone"], ["treasure", "Hunt for treasure"]])}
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
              <button type="button" class="btn btn-primary" data-act="campaign">Start</button>
              ${data.campaign ? `<button type="button" class="btn btn-ghost" data-act="campaign_clear">Call off</button>` : ""}
            </div>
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
            <summary class="sponsor-h">Career <span class="console-meta">${ctl.career ? `now: ${B.esc(ctl.career)}${ctl.second === "none" ? ", no second" : ctl.second ? ` + ${B.esc(ctl.second)}` : ""}` : "not chosen yet"} - the job it works towards for life</span></summary>
            <div class="sponsor-row">
              ${selectHtml("sp-career", jobs)} + ${selectHtml("sp-second", [["none", "no second career"], ...jobs], "second career: its choice")}
              <button type="button" class="btn btn-primary" data-act="career">Set career</button>
            </div>
            <p class="console-meta">An advanced career (PLD, DRK, BLU...) needs any job at 30 first - it levels a job that suits the career until then.</p>
          </details>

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

      const campaign = campaignHtml();
      const body = campaign + (canControl ? controlsHtml() : "");
      el.innerHTML = body ? `<h2 class="section-label">Campaign</h2>${body}` : "";

      Object.entries(kept).forEach(([id, v]) => {
        const f = el.querySelector("#" + id);
        if (f && [...(f.options || [{ value: v }])].some(o => o.value === v)) f.value = v;
      });
      if (el.querySelector("#sp-kind")) showKind(el.querySelector("#sp-kind").value);
      if (focused && el.querySelector("#" + focused)) el.querySelector("#" + focused).focus();
    }

    function showKind(kind) {
      el.querySelectorAll(".sp-fields").forEach(f => { f.hidden = f.dataset.kind !== kind; });
    }

    function value(id) {
      const f = el.querySelector("#" + id);
      return f ? f.value : "";
    }

    function payloadFor(button) {
      const act = button.dataset.act;
      if (act === "campaign") {
        const kind = value("sp-kind");
        if (kind === "level") return { action: act, kind, job: value("sp-level-job"), level: value("sp-level-to") };
        if (kind === "craft") return { action: act, kind, craft: value("sp-craft"), level: value("sp-craft-to") };
        if (kind === "nm") return nmPick
          ? { action: act, kind, count: value("sp-nm-count"), nm: nmPick.nm.id, item: nmPick.item_id }
          : { action: act, kind, count: value("sp-nm-count"), nm: 0 };
        if (kind === "treasure") return { action: act, kind, count: value("sp-tr-count"), grade: value("sp-tr-grade") };
        return { action: act, kind, zone: value("sp-zone"), hours: value("sp-zone-hours") };
      }
      if (act === "job") return { action: act, main: value("sp-main"), sub: value("sp-sub") };
      if (act === "career") return { action: act, career: value("sp-career"), second: value("sp-second") };
      if (act === "hold") return { action: act, on: button.dataset.on === "1" };
      if (act === "partywith" || act === "ban") return { action: act, other: value("sp-other") };
      if (act === "unban") return { action: act, other: button.dataset.other };
      return { action: act };
    }

    async function act(button) {
      const payload = payloadFor(button);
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
