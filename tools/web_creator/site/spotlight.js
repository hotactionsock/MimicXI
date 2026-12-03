// Live Spotlight controller (mounted on index.html)
(function () {
  const bar = document.getElementById("sp-bar");
  const frame = document.getElementById("sp-frame");
  const video = document.getElementById("sp-video");
  const stage = document.getElementById("sp-stage");
  if (!bar || !frame || !video || !stage) return;

  const B = window.MimicBots;
  const SHOW_SEC = 120, RECENT_MAX = 6, REFRESH_SEC = 30;
  let list = [], current = null, shownAt = 0, paused = false;
  let cam = null, hls = null, mapView = false, note = "";
  const CAM_POLL_SEC = 5;
  const live = () => !!(cam && cam.stream && cam.live && cam.on);
  const recent = [];

  async function fetchList() {
    try { list = (await B.getJson("/api/chronicle/spotlight")).bots || []; } catch (_) { list = []; }
  }

  function pickNext() {
    return list.find(b => !recent.includes(b.charid) && (!current || b.charid !== current.charid))
      || list.find(b => !current || b.charid !== current.charid) || list[0];
  }

  const shownHtml = new WeakMap();
  function setHtml(el, html) {
    if (!el || shownHtml.get(el) === html) return;
    shownHtml.set(el, html);
    el.innerHTML = html;
  }

  function show(bot) {
    if (!bot) {
      setHtml(bar, `<div class="bots-loading">It's quiet out there right now. Checking again shortly...</div>`);
      return;
    }
    current = bot; shownAt = Date.now();
    recent.unshift(bot.charid); recent.length = Math.min(recent.length, RECENT_MAX);
    frame.hidden = false;
    stage.hidden = !live() || mapView;
    const src = `watch.html?id=${bot.charid}&embed=1`;
    if (frame.dataset.src !== src) { frame.dataset.src = src; frame.src = src; }
    drawBar();
    drawQueue();
  }

  function drawBar() {
    const b = current;
    if (!b) return;
    if (live()) {
      const by = cam.on.held ? "paused here by staff" : cam.on.by === "sponsor" ? "picked by a sponsor" : cam.on.by === "admin" ? "picked by staff" : "the director's pick";
      setHtml(bar, `
      ${B.avatar(b, "sp-av")}
      <div class="sp-who">
        <div class="sp-live">Live camera</div>
        <div class="sp-name"><a href="bot.html?id=${b.charid}">${B.esc(b.name)}</a></div>
        <div class="sp-sub">${b.level ? `Lv ${b.level} ` : ""}${B.esc(b.job || "")}${b.zone ? ` · ${B.esc(b.zone)}` : ""}</div>
        <div class="sp-why">${b.reason ? `${B.esc(b.reason)} · ` : ""}<span class="sp-by">${by}</span></div>
        ${note ? `<div class="sp-note">${B.esc(note)}</div>` : ""}
      </div>
      <div class="sp-actions">
        ${cam.can_hold ? `<button type="button" class="filter-chip" id="sp-cam-hold" title="${cam.on.held ? "Let the director carry on" : "Keep the camera on this bot - no time limit, until resumed or it logs off"}">${cam.on.held ? "&#9654; Resume director" : "&#10074;&#10074; Pause here"}</button>` : ""}
        ${cam.can_pick && !cam.on.held ? `<button type="button" class="filter-chip" id="sp-cam-next"${cam.pick_wait ? ` disabled title="You can move the camera again in ${cam.pick_wait}s"` : ` title="Skip to the director's next pick"`}>${cam.pick_wait ? `Next in ${cam.pick_wait}s` : "Next &rarr;"}</button>` : ""}
        <button type="button" class="filter-chip" id="sp-mapview">${mapView ? "&#9654; Camera" : "Map view"}</button>
        ${B.followButton(b.charid)}
        <a class="btn btn-ghost" href="watch.html?id=${b.charid}">Full view</a>
      </div>`);
      return;
    }
    setHtml(bar, `
      ${B.avatar(b, "sp-av")}
      <div class="sp-who">
        <div class="sp-eyebrow">${paused ? "Paused on" : "Now watching"}</div>
        <div class="sp-name"><a href="bot.html?id=${b.charid}">${B.esc(b.name)}</a></div>
        <div class="sp-sub">Lv ${b.level} ${B.esc(b.job)} · ${B.esc(b.zone)}</div>
        <div class="sp-why">${B.esc(b.reason)} · <time data-ts="${b.ts}">${B.ago(b.ts)}</time></div>
      </div>
      <div class="sp-actions">
        <button type="button" class="filter-chip" id="sp-pause">${paused ? "&#9654; Resume" : "&#10074;&#10074; Stay here"}</button>
        <button type="button" class="filter-chip" id="sp-skip">Next &rarr;</button>
        ${B.followButton(b.charid)}
        <a class="btn btn-ghost" href="watch.html?id=${b.charid}">Full view</a>
      </div>`);
  }

  function drawQueue() {
    const next = list.filter(b => !current || b.charid !== current.charid).slice(0, 6);
    const canCam = live() && cam.can_pick;
    const canQueue = live() && cam.can_queue;
    const lined = new Set(((cam && cam.up_next) || []).map(u => u.charid));
    drawStaff();
    setHtml(document.getElementById("sp-queue"), next.map(b => `
      <div class="sp-q-wrap">
        <button type="button" class="sp-q" data-show="${b.charid}">
          ${B.avatar(b, "follow-av")}
          <span><span class="sp-q-name">${B.esc(b.name)}</span> <span class="sp-sub">Lv ${b.level} ${B.esc(b.job)}</span>
          <span class="sp-q-why">${B.esc(b.reason)}</span></span>
        </button>
        ${canCam || canQueue ? `<div class="sp-cam-row">
          ${canCam ? `<button type="button" class="filter-chip sp-cam-btn" data-cam="${b.charid}"${cam.pick_wait ? " disabled" : ""}>&#127909; Put on camera</button>` : ""}
          ${canQueue && !lined.has(b.charid) ? `<button type="button" class="filter-chip sp-cam-btn" data-upnext="${b.charid}" title="The director's next cut takes it">+ Up next</button>` : ""}
          ${cam.can_hold ? `<button type="button" class="filter-chip sp-cam-btn" data-hold="${b.charid}" title="Put it on camera and stay there - no time limit">&#10074;&#10074; Pause on camera</button>` : ""}
        </div>` : ""}
      </div>`).join("") || `<p class="feed-empty">Nobody else is up to much.</p>`);
  }

  function drawStaff() {
    const el = document.getElementById("sp-staff");
    if (!el) return;
    const items = (live() && cam.up_next) || [];
    const canQueue = live() && cam.can_queue;
    el.hidden = !items.length && !canQueue;
    if (el.hidden) { setHtml(el, ""); return; }
    const keep = el.querySelector("input");
    const typed = keep ? keep.value : "";
    const focused = keep && document.activeElement === keep;
    const html = `
      <span class="sp-staff-label">${items.length ? "Lined up for the camera:" : "Line up a bot for the camera:"}</span>
      ${items.map((u, i) => `<span class="sp-staff-item${u.online ? "" : " off"}" title="${u.online ? "" : "Offline - passed over until it's back"}">
        ${i + 1}. <a href="bot.html?id=${u.charid}">${B.esc(u.name)}</a>
        ${canQueue ? `<button type="button" data-unqueue="${u.charid}" aria-label="Take ${B.esc(u.name)} off the list">&times;</button>` : ""}
      </span>`).join("")}
      ${canQueue ? `<form id="sp-staff-add"><input name="name" placeholder="Bot name" autocomplete="off" aria-label="Bot name">
        <button type="submit" class="filter-chip sp-cam-btn">+ Add</button></form>
        ${items.length ? `<button type="button" class="filter-chip sp-cam-btn" id="sp-staff-clear">Clear</button>` : ""}` : ""}`;
    if (shownHtml.get(el) === html) return;
    setHtml(el, html);
    const input = el.querySelector("input");
    if (input) { input.value = typed; if (focused) input.focus(); }
  }

  async function upNext(method, path, payload) {
    try {
      const r = await fetch("/api/spotlight/camera/upnext" + (path || ""), { method, credentials: "same-origin",
        headers: { "Content-Type": "application/json" }, body: payload ? JSON.stringify(payload) : undefined });
      const body = await r.json().catch(() => ({}));
      if (r.ok) { if (cam) cam.up_next = body.up_next || []; note = ""; }
      else note = body.error || "Couldn't change the list.";
    } catch (_) { note = "Couldn't change the list."; }
    drawBar(); drawQueue();
    if (note) setTimeout(() => { note = ""; if (live()) drawBar(); }, 6000);
  }

  document.addEventListener("submit", ev => {
    if (!ev.target.closest("#sp-staff-add")) return;
    ev.preventDefault();
    const input = ev.target.querySelector("input");
    const name = input.value.trim();
    if (!name) return;
    input.value = "";
    upNext("POST", "", { name });
  });

  async function pickCamera(charid) {
    note = "Moving the camera...";
    drawBar();
    try {
      const r = await fetch(charid ? "/api/spotlight/camera" : "/api/spotlight/camera/next", { method: "POST", credentials: "same-origin",
        headers: { "Content-Type": "application/json" }, body: JSON.stringify(charid ? { charid } : {}) });
      const body = await r.json().catch(() => ({}));
      note = r.ok ? "The camera is on its way - a few seconds." : (body.error || "Couldn't move the camera.");
    } catch (_) { note = "Couldn't move the camera."; }
    await pollCamera();
    setTimeout(() => { note = ""; if (live()) drawBar(); }, 8000);
  }

  async function holdCamera(charid) {
    note = charid ? "Pausing the camera..." : "Handing back to the director...";
    drawBar();
    try {
      const r = await fetch("/api/spotlight/camera/hold", { method: charid ? "POST" : "DELETE", credentials: "same-origin",
        headers: { "Content-Type": "application/json" }, body: charid ? JSON.stringify({ charid }) : undefined });
      const body = await r.json().catch(() => ({}));
      note = r.ok ? (charid ? "Paused - the camera stays on this bot." : "The director has the camera again.") : (body.error || "Couldn't change the camera.");
    } catch (_) { note = "Couldn't change the camera."; }
    await pollCamera();
    setTimeout(() => { note = ""; if (live()) drawBar(); }, 8000);
  }

  document.addEventListener("click", ev => {
    if (ev.target.closest("#sp-mapview")) { mapView = !mapView; show(current); return; }
    if (ev.target.closest("#sp-cam-hold")) { holdCamera(cam.on.held ? null : cam.on.charid); return; }
    const holdBtn = ev.target.closest("[data-hold]");
    if (holdBtn) { holdCamera(Number(holdBtn.dataset.hold)); return; }
    if (ev.target.closest("#sp-cam-next")) { pickCamera(null); return; }
    const addBtn = ev.target.closest("[data-upnext]");
    if (addBtn) { upNext("POST", "", { charid: Number(addBtn.dataset.upnext) }); return; }
    const offBtn = ev.target.closest("[data-unqueue]");
    if (offBtn) { upNext("DELETE", "/" + Number(offBtn.dataset.unqueue)); return; }
    if (ev.target.closest("#sp-staff-clear")) { upNext("DELETE", ""); return; }
    const camBtn = ev.target.closest("[data-cam]");
    if (camBtn) { pickCamera(Number(camBtn.dataset.cam)); return; }
    if (ev.target.closest("#sp-pause")) { paused = !paused; if (!paused) shownAt = Date.now(); drawBar(); return; }
    if (ev.target.closest("#sp-skip")) { show(pickNext()); return; }
    const q = ev.target.closest("[data-show]");
    if (q) {
      if (live()) { location.href = `watch.html?id=${q.dataset.show}`; return; }
      const bot = list.find(b => b.charid === Number(q.dataset.show));
      if (bot) { show(bot); window.scrollTo({ top: bar.offsetTop - 90, behavior: "smooth" }); }
    }
  });

  let lastFetch = 0;
  async function tick() {
    const nowMs = Date.now();
    if (nowMs - lastFetch >= REFRESH_SEC * 1000) {
      lastFetch = nowMs;
      await fetchList();
      if (current) {
        const fresh = list.find(b => b.charid === current.charid);
        if (fresh) { current = fresh; drawBar(); }
      }
      drawQueue();
    }
    if (live()) {
      const on = cam.on;
      let shown = list.find(b => b.charid === on.charid)
        || { charid: on.charid, name: on.name, level: on.level, job: on.job || "", zone: on.zone || "", race: on.race, face: on.face, reason: "" };
      if (on.reason) shown = Object.assign({}, shown, { reason: on.reason });
      if (!current || current.charid !== on.charid) show(shown);
      const span = Math.max(1, (on.until || on.since) - on.since);
      const done = on.held ? 1 : Math.min(1, Math.max(0, (Date.now() / 1000 - on.since) / span));
      document.getElementById("sp-timer").style.width = done * 100 + "%";
      return;
    }
    if (!current) { show(pickNext()); }
    else if (!paused && nowMs - shownAt >= SHOW_SEC * 1000) { show(pickNext()); }
    const left = paused || !current ? 0 : Math.min(1, (nowMs - shownAt) / (SHOW_SEC * 1000));
    document.getElementById("sp-timer").style.width = (paused ? 100 : left * 100) + "%";
  }

  function startVideo(url) {
    if (video.dataset.src === url) return;
    video.dataset.src = url;
    if (hls) { hls.destroy(); hls = null; }
    if (window.Hls && window.Hls.isSupported()) {
      hls = new window.Hls({ liveSyncDurationCount: 3, maxLiveSyncPlaybackRate: 1.5 });
      hls.loadSource(url);
      hls.attachMedia(video);
      hls.on(window.Hls.Events.ERROR, (_, data) => {
        if (data.fatal) { setTimeout(() => { video.dataset.src = ""; startVideo(url); }, 4000); }
      });
    } else if (video.canPlayType("application/vnd.apple.mpegurl")) {
      video.src = url;
    }
    video.play().catch(() => {});
  }

  async function pollCamera() {
    const was = live();
    try { cam = await B.getJson("/api/spotlight/camera"); } catch (_) { cam = null; }
    if (live()) {
      startVideo(cam.stream);
      if (!was) { current = null; mapView = false; }
    } else if (was) {
      if (hls) { hls.destroy(); hls = null; }
      video.removeAttribute("src"); video.dataset.src = ""; stage.hidden = true;
      current = null;
    }
    drawQueue();
    if (live() && current) drawBar();
  }

  const capsEl = document.getElementById("sp-caps"), cardEl = document.getElementById("sp-card");
  const CAP_MAX = 3, CAP_SHOW_MS = 6000, CARD_SHOW_MS = 7000;
  const PLAIN = /^.+ (hits|misses) .+?(for \d+ points? of damage)?\.$|^.+ takes 0 points? of damage\.$/i;
  let capSeen = new Set(), capQueue = [], skew = 0, card = null, cardFor = null;

  function screenTime() {
    const lag = hls && isFinite(hls.latency) && hls.latency > 0 ? hls.latency : 6;
    return Date.now() / 1000 + skew - lag - 1;
  }

  async function pollCaptions() {
    if (!live() || mapView) return;
    let d;
    try { d = await B.getJson("/api/spotlight/camera/log"); } catch (_) { return; }
    skew = d.now - Date.now() / 1000;
    for (const l of d.lines || []) {
      const key = d.charid + ":" + l.s;
      if (capSeen.has(key)) continue;
      capSeen.add(key);
      if (!PLAIN.test(l.text)) capQueue.push(l);
    }
    if (capSeen.size > 2000) capSeen = new Set([...capSeen].slice(-500));
    const on = cam && cam.on;
    if (on && cardFor !== on.charid + ":" + on.since) {
      cardFor = on.charid + ":" + on.since;
      const sub = [on.level ? `Lv ${on.level}${on.job ? " " + B.esc(on.job) : ""}` : "", on.zone ? B.esc(on.zone) : ""].filter(Boolean).join(" &middot; ");
      const why = on.reason || (on.by === "sponsor" ? "Picked by a sponsor" : on.by === "admin" ? "Picked by staff" : "");
      card = { at: on.since, html: `<div class="sp-card-name">${B.esc(on.name || "")}</div>${sub ? `<div class="sp-card-sub">${sub}</div>` : ""}${why ? `<div class="sp-card-why">${B.esc(why)}</div>` : ""}` };
      capQueue = capQueue.filter(l => l.ts >= on.since);
    }
  }

  function drawCaptions() {
    if (!live() || mapView) { capQueue = []; capsEl.textContent = ""; cardEl.classList.remove("show"); return; }
    const now = screenTime();
    if (card && card.at <= now) {
      cardEl.innerHTML = card.html;
      cardEl.classList.add("show");
      setTimeout(() => cardEl.classList.remove("show"), CARD_SHOW_MS);
      capsEl.textContent = "";
      card = null;
    }
    capQueue.sort((a, b) => a.ts - b.ts);
    while (capQueue.length && capQueue[0].ts <= now) {
      const l = capQueue.shift();
      if (now - l.ts > 8) continue;
      const el = document.createElement("div");
      el.className = "sp-cap " + (l.cls || "");
      el.textContent = l.text;
      capsEl.appendChild(el);
      while (capsEl.children.length > CAP_MAX) capsEl.firstChild.remove();
      setTimeout(() => { el.classList.add("gone"); setTimeout(() => el.remove(), 700); }, CAP_SHOW_MS);
    }
  }

  const fullBtn = document.getElementById("sp-full");
  if (fullBtn) {
    fullBtn.addEventListener("click", () => {
      if (document.fullscreenElement) { document.exitFullscreen(); return; }
      if (stage.requestFullscreen) stage.requestFullscreen().catch(() => {});
      else if (video.webkitEnterFullscreen) video.webkitEnterFullscreen();
    });
  }

  setInterval(pollCaptions, 2000);
  setInterval(drawCaptions, 250);

  const comingEl = document.getElementById("sp-coming"), comingWrap = document.getElementById("sp-coming-wrap");
  let coming = null;
  function agoShort(ts, now) {
    const m = Math.max(0, Math.round((now - ts) / 60));
    return m < 1 ? "now" : m < 60 ? m + "m" : Math.round(m / 60) + "h";
  }
  function drawComing() {
    if (!comingEl || !comingWrap) return;
    const groups = (coming && coming.groups) || [];
    comingWrap.hidden = !groups.length;
    if (!groups.length) return;
    const canCam = cam && cam.can_pick && live(), canQueue = cam && cam.can_queue;
    const lined = new Set(((cam && cam.up_next) || []).map(u => u.charid));
    const onId = cam && cam.on && cam.on.charid;
    setHtml(comingEl, groups.map(g => `
      <div class="sp-cg"><h3>${B.esc(g.heading)}</h3><ul>${g.items.map(i => `
        <li class="sp-ci">
          <div class="sp-ci-top"><a href="watch.html?id=${i.charid}">${B.esc(i.name)}</a>
            <span class="sp-ci-where">${B.esc(i.zone || "")}</span>
            <span class="sp-ci-ago">${i.charid === onId ? "on camera" : agoShort(i.since, coming.now)}</span></div>
          <div class="sp-ci-text">${B.esc(i.text || "")}</div>
          ${(canCam || canQueue) && i.charid !== onId ? `<div class="sp-cam-row">
            ${canCam ? `<button type="button" class="filter-chip sp-cam-btn" data-cam="${i.charid}"${cam.pick_wait ? " disabled" : ""}>&#127909; Put on camera</button>` : ""}
            ${canQueue && !lined.has(i.charid) ? `<button type="button" class="filter-chip sp-cam-btn" data-upnext="${i.charid}">+ Up next</button>` : ""}
          </div>` : ""}
        </li>`).join("")}</ul>${g.more ? `<div class="sp-cg-more">and ${g.more} more</div>` : ""}</div>`).join(""));
  }
  async function loadComing() {
    try { coming = await B.getJson("/api/spotlight/coming-up"); } catch (_) { return; }
    drawComing();
  }
  loadComing();
  setInterval(loadComing, 30000);
  setInterval(drawComing, 5000);

  const clipsEl = document.getElementById("sp-clips");
  const loadClips = () => clipsEl && window.MimicClips && window.MimicClips.mount(clipsEl, { limit: 8, title: "Highlights" });
  loadClips();
  setInterval(loadClips, 60000);

  const start = Number(new URLSearchParams(location.search).get("id"));
  pollCamera();
  setInterval(pollCamera, CAM_POLL_SEC * 1000);
  fetchList().then(() => {
    lastFetch = Date.now();
    show(list.find(b => b.charid === start) || pickNext());
    setInterval(tick, 1000);
  });
})();
