// Shared header/footer + small utilities for MimicXI site
(function () {
  // Theme F: five sections, each with one accent colour (theme.css --sc).
  const PAGES = [
    { href: "my-bots.html",    label: "My bots",     section: "my-bots" },
    { href: "bots.html",       label: "Adventurers", section: "adventurers" },
    { href: "linkshells.html", label: "Linkshells",  section: "linkshells" },
    { href: "battlefields.html", label: "Endgame",   section: "endgame" },
    { href: "index.html",      label: "World",       section: "world" },
  ];
  const SECTION_COLOUR = {
    "my-bots": "#E3B866", adventurers: "#5CAAF0", linkshells: "#A08CF0", endgame: "#F07A6A", world: "#5CC98A",
  };
  const SECTION_NAME = { "my-bots": "My bots", adventurers: "Adventurers", linkshells: "Linkshells", endgame: "Endgame", world: "World" };

  // Each section's pages, in the bar under the header.
  const SECTIONS = {
    "my-bots": [
      { href: "my-bots.html",    label: "My bots" },
      { href: "create-bot.html", label: "Create a bot" },
      { href: "account.html",    label: "Account" },
    ],
    adventurers: [
      { href: "bots.html",      label: "Directory" },
      { href: "friends.html",   label: "Friendships" },
      { href: "bazaar.html",    label: "Bazaar" },
    ],
    linkshells: [
      { href: "linkshells.html", label: "Linkshells & live raids" },
      { href: "loot-priorities.html", label: "Loot priorities" },
    ],
    endgame: [
      { href: "battlefields.html",    label: "Battlefields" },
      { href: "hunts.html",           label: "Hunt board" },
      { href: "linkshells.html",      label: "Live raids" },
      { href: "loot-priorities.html", label: "Loot priorities" },
    ],
    world: [
      { href: "index.html",        label: "Spotlight" },
      { href: "chronicle.html",    label: "Chronicle" },
      { href: "world.html",        label: "Who's online" },
      { href: "leaderboards.html", label: "Leaderboards" },
      { href: "hall-of-fame.html", label: "Hall of Fame" },
      { href: "fun-facts.html",    label: "Fun facts" },
      { href: "about.html",        label: "About" },
    ],
  };

  const PAGE_SECTION = {
    "my-bots.html":         "my-bots",
    "create-bot.html":      "my-bots",
    "account.html":         "my-bots",
    "create-character.html":"my-bots",
    "bots.html":            "adventurers",
    "bot.html":             "adventurers",
    "watch.html":           "adventurers",
    "character.html":       "adventurers",
    "friends.html":         "adventurers",
    "bazaar.html":          "adventurers",
    "linkshells.html":      "linkshells",
    "linkshell.html":       "linkshells",
    "linkshell-events.html":"linkshells",
    "loot-priorities.html": "linkshells",
    "hunts.html":           "endgame",
    "battlefields.html":    "endgame",
    "index.html":           "world",
    "spotlight.html":       "world",
    "chronicle.html":       "world",
    "world.html":           "world",
    "leaderboards.html":    "world",
    "hall-of-fame.html":    "world",
    "fun-facts.html":       "world",
    "jobs.html":            "world",
    "changes.html":         "world",
    "rules.html":           "world",
    "about.html":           "world",
    "search.html":          "world",
    "item.html":            "world",
    "mob.html":             "world",
    "zone.html":            "world",
    "story.html":           "world",
  };

  const here = (location.pathname.split("/").pop() || "index.html").toLowerCase();
  const hereSection = PAGE_SECTION[here] || "";
  if (SECTION_COLOUR[hereSection]) document.documentElement.style.setProperty("--sc", SECTION_COLOUR[hereSection]);
  document.documentElement.dataset.section = hereSection;

  function crystalMark(size) {
    const s = size || 22;
    return `
      <svg class="crystal-mark" width="${s}" height="${s}" viewBox="0 0 24 24" fill="none" xmlns="http://www.w3.org/2000/svg" aria-hidden="true">
        <defs>
          <linearGradient id="cm-grad" x1="0" y1="0" x2="0" y2="1">
            <stop offset="0" stop-color="#bfe0f5"/>
            <stop offset="1" stop-color="#5fa3cf"/>
          </linearGradient>
        </defs>
        <path d="M12 2 L20 9 L12 22 L4 9 Z" fill="url(#cm-grad)" stroke="#8cc5e8" stroke-width="0.8" stroke-linejoin="round"/>
        <path d="M12 2 L8 9 L12 22 L16 9 Z" fill="#a8d4ee" opacity="0.7"/>
        <path d="M4 9 L20 9" stroke="#8cc5e8" stroke-width="0.6"/>
        <path d="M12 2 L12 22" stroke="#ffffff" stroke-width="0.4" opacity="0.5"/>
      </svg>`;
  }

  function getUser() {
    try { return localStorage.getItem("mimic_username"); } catch (e) { return null; }
  }

  function escapeHtml(s) {
    return String(s).replace(/[&<>"']/g, c => ({
      "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;",
    }[c]));
  }

  function buildSubnavHtml() {
    const items = SECTIONS[hereSection];
    if (!items || !items.length) return "";
    const links = items.map(item => {
      const target = item.href.toLowerCase();
      const active = target === here
        || (target === "linkshells.html" && hereSection === "linkshells" && (here === "linkshell.html" || here === "linkshell-events.html"))
        || (target === "bots.html" && (here === "bot.html" || here === "watch.html" || here === "character.html"))
       ;
      return `<a href="${item.href}" class="subnav-link${active ? " is-active" : ""}">${item.label}</a>`;
    }).join("");
    // Search: the whole site - adventurers, items, monsters, missions... (search.py),
    // results as you type, Enter for the full list (search.html).
    const q = here === "search.html" ? (new URLSearchParams(location.search).get("q") || "") : "";
    return `<nav class="section-subnav" aria-label="Section navigation"><div class="section-subnav-inner">
      <span class="subnav-section">${SECTION_NAME[hereSection] || ""}</span>
      <form class="subnav-search" action="search.html" method="get" role="search" autocomplete="off">
        <input type="search" name="q" value="${escapeHtml(q)}" placeholder="Search adventurers, items, monsters, missions..." aria-label="Search the whole site" spellcheck="false" aria-autocomplete="list" aria-controls="gs-drop">
        <kbd class="gs-key" aria-hidden="true">/</kbd>
        <div class="gs-drop" id="gs-drop" role="listbox" hidden></div>
      </form>
      <div class="subnav-links">${links}</div>
    </div></nav>`;
  }

  function renderHeader() {
    const user = getUser();
    const navLinks = PAGES.map(p => {
      const active = p.section === hereSection;
      const href = p.section === "my-bots" && !user ? "signin.html" : p.href;
      return `<a href="${href}" class="nav-link ${active ? "active" : ""}" style="--nc:${SECTION_COLOUR[p.section]}">${p.label}</a>`;
    }).join("");

    document.body.insertAdjacentHTML("afterbegin", buildHeaderHtml(navLinks, user) + buildSubnavHtml());

    wireMobileNav();
    verifyAuthAndUpdate(navLinks);
  }

  function buildHeaderHtml(navLinks, user) {
    const accountActive = here === "account.html" || here === "create-character.html";
    const accountHtml = user
      ? `<a href="account.html" class="nav-account ${accountActive ? "is-active" : ""}" title="Signed in as ${escapeHtml(user)}">
           <svg class="nav-account-glyph" viewBox="0 0 24 24" aria-hidden="true">
             <path d="M12 2 L20 9 L12 22 L4 9 Z" fill="currentColor" opacity="0.9"/>
             <path d="M12 2 L8 9 L12 22 L16 9 Z" fill="#0f1424" opacity="0.25"/>
           </svg>
           <span class="acc-label">
             <span class="acc-hint">Signed in</span>
             <span class="acc-name">${escapeHtml(user)}</span>
           </span>
         </a>`
      : `<a href="signin.html" class="nav-account nav-account--signin ${here === "signin.html" ? "is-active" : ""}">
           <svg class="nav-account-glyph" viewBox="0 0 24 24" aria-hidden="true">
             <path d="M12 2 L20 9 L12 22 L4 9 Z" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linejoin="round"/>
           </svg>
           <span class="acc-label">
             <span class="acc-hint">Account</span>
             <span class="acc-name">Sign in</span>
           </span>
         </a>`;

    const worldActive = here === "world.html";
    const onlineBadge = `
      <a href="world.html" class="online-badge${worldActive ? " is-active" : ""}" id="online-badge" title="Who's online">
        <span class="online-dot" id="online-dot"></span>
        <span id="online-count-text">···</span>
      </a>
      <button type="button" class="maint-toggle" id="maint-toggle" style="display:none" title="Toggle maintenance mode">
        <svg viewBox="0 0 18 18" fill="none" aria-hidden="true" width="14" height="14">
          <path d="M9 2 C5.13 2 2 5.13 2 9s3.13 7 7 7 7-3.13 7-7-3.13-7-7-7zm0 12.6A5.6 5.6 0 1 1 9 3.4a5.6 5.6 0 0 1 0 11.2z" fill="currentColor" opacity="0.7"/>
          <path d="M9 6v4l2.5 1.5" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round"/>
        </svg>
      </button>`;

    return `
      <header class="site-header">
        <div class="inner">
          <a href="index.html" class="brand">
            <span>Mimic<span class="brand-x">XI</span></span>
          </a>
          <nav class="nav nav-desktop" aria-label="Primary">
            <div class="nav-links">${navLinks}</div>
            ${onlineBadge}
            ${accountHtml}
          </nav>
          <button type="button" class="nav-burger" aria-label="Open menu" aria-expanded="false" aria-controls="nav-drawer">
            <span></span><span></span><span></span>
          </button>
        </div>
      </header>
      <div class="nav-scrim" aria-hidden="true"></div>
      <nav class="nav-drawer" id="nav-drawer" aria-hidden="true" aria-label="Mobile menu">
        <div class="nav-drawer-inner">
          <div class="nav-links">${navLinks}</div>
          ${onlineBadge}
          ${accountHtml}
        </div>
      </nav>`;
  }

  // Source of truth: ask Flask whether the session cookie is valid.
  // If so, sync localStorage and (if needed) re-render the header.
  async function verifyAuthAndUpdate(navLinks) {
    const base = (window.MIMIC_API_BASE || "").replace(/\/$/, "");
    let serverUser = null;
    let isAdmin = false;
    try {
      // Try /api/session first (cheap). If that's not present, fall back to /api/characters.
      let r = await fetch(base + "/api/session", { credentials: "include", headers: { Accept: "application/json" } });
      if (r.ok) {
        const d = await r.json();
        if (d && d.authenticated) {
          serverUser = d.username || "Player";
          isAdmin = !!d.is_admin;
        }
      } else if (r.status === 404) {
        r = await fetch(base + "/api/characters", { credentials: "include", headers: { Accept: "application/json" } });
        if (r.ok) serverUser = getUser() || "Player";
      }
    } catch (e) {
      // Network failure / file:// — leave UI as-is.
      return;
    }

    const localUser = getUser();
    if (serverUser && serverUser !== localUser) {
      try { localStorage.setItem("mimic_username", serverUser); } catch (e) {}
    } else if (!serverUser && localUser) {
      try { localStorage.removeItem("mimic_username"); } catch (e) {}
    }
    const finalUser = serverUser || (serverUser === null ? null : localUser);

    // Only rebuild if the visible state would actually change.
    const wasShowingUser = !!localUser;
    const shouldShowUser = !!finalUser;
    if (wasShowingUser !== shouldShowUser || (shouldShowUser && finalUser !== localUser)) {
      const oldHeader = document.querySelector(".site-header");
      const oldScrim = document.querySelector(".nav-scrim");
      const oldDrawer = document.querySelector(".nav-drawer");
      if (oldHeader) oldHeader.remove();
      if (oldScrim) oldScrim.remove();
      if (oldDrawer) oldDrawer.remove();
      document.body.insertAdjacentHTML("afterbegin", buildHeaderHtml(navLinks, finalUser));
      wireMobileNav();
    }

    if (isAdmin) {
      wireMaintenanceToggle(base);
      showConsoleLink();
    }
    if (finalUser) refreshPurse();
  }

  // ── The purse (wallet.py /api/me/purse): Shards (and Clusters, once it has
  // any) beside the account link, and a red count on "My bots" for the day's
  // tasks still open. Pages that change it fire "mimic:wallet" (or a cheer).
  async function refreshPurse() {
    const base = (window.MIMIC_API_BASE || "").replace(/\/$/, "");
    let d;
    try {
      const r = await fetch(base + "/api/me/purse", { credentials: "include", headers: { Accept: "application/json" } });
      if (!r.ok) return;
      d = await r.json();
    } catch (e) { return; }
    const shards = (d.balances && d.balances.shard) || 0, clusters = (d.balances && d.balances.cluster) || 0;
    const chip = `<a href="my-bots.html" class="nav-purse" title="Crystal Shards${clusters ? " and Clusters" : ""} - earn them on My bots">
        <span class="shard-ico"></span><b>${shards.toLocaleString()}</b>${clusters ? `<span class="cluster-ico"></span><b>${clusters.toLocaleString()}</b>` : ""}</a>`;
    document.querySelectorAll(".nav-purse").forEach(x => x.remove());
    document.querySelectorAll(".nav-account").forEach(a => a.insertAdjacentHTML("beforebegin", chip));
    document.querySelectorAll(".nav-link .nav-badge").forEach(x => x.remove());
    if (d.outstanding > 0) {
      const names = { login: "visit your bots", campaign: "set a campaign", cheer: "cheer on other bots", friends: "answer friend requests", linkshells: "answer linkshell invitations" };
      const what = (d.open || []).map(k => names[k] || k).join(", ");
      document.querySelectorAll('.nav-link[href="my-bots.html"]').forEach(a =>
        a.insertAdjacentHTML("beforeend", `<span class="nav-badge" title="Still to do today: ${what}" aria-label="${d.outstanding} daily task${d.outstanding === 1 ? '' : 's'} to do"></span>`));
    }
  }
  window.MimicPurse = { refresh: refreshPurse };
  document.addEventListener("mimic:wallet", refreshPurse);
  document.addEventListener("mimic:cheered", refreshPurse);

  function wireMobileNav() {
    const burger = document.querySelector(".nav-burger");
    const drawer = document.getElementById("nav-drawer");
    const scrim = document.querySelector(".nav-scrim");
    if (!burger || !drawer) return;

    function open() {
      document.body.classList.add("nav-open");
      burger.setAttribute("aria-expanded", "true");
      drawer.setAttribute("aria-hidden", "false");
    }
    function close() {
      document.body.classList.remove("nav-open");
      burger.setAttribute("aria-expanded", "false");
      drawer.setAttribute("aria-hidden", "true");
    }
    function toggle() {
      if (document.body.classList.contains("nav-open")) close(); else open();
    }
    burger.addEventListener("click", toggle);
    scrim && scrim.addEventListener("click", close);
    drawer.addEventListener("click", e => {
      if (e.target.closest("a")) close();
    });
    // Close on Escape for keyboard users
    document.addEventListener("keydown", e => {
      if (e.key === "Escape") close();
    });
    // Reset on resize back to desktop so the drawer doesn't trap layout
    window.addEventListener("resize", () => {
      if (window.innerWidth > 860) close();
    });
  }

  function renderFooter() {
    const html = `
      <footer class="site-footer">
        <div class="inner">
          <div class="disclaimer">
            <strong style="color: var(--ink);">MimicXI</strong> is a private, non-commercial idle Final Fantasy XI world run by fans.
            Not affiliated with or endorsed by Square Enix. All trademarks belong to their respective owners.
          </div>
          <div class="footer-links">
            <a href="about.html">About</a>
            <a href="jobs.html">Jobs</a>
            <a href="changes.html">Changes</a>
            <a href="rules.html">Rules</a>
          </div>
          <div class="footer-meta">Living Idle World · Wings of the Goddess era · 75 cap</div>
        </div>
      </footer>`;
    document.body.insertAdjacentHTML("beforeend", html);
  }

  function applyServerStatus(d) {
    const ct  = document.getElementById("online-count-text");
    const dot = document.getElementById("online-dot");
    if (!ct || !dot) return;
    dot.className = "online-dot";
    if (d.mode === "maintenance") {
      ct.textContent = "Maintenance";
      dot.classList.add("is-maintenance");
    } else if (d.mode === "offline") {
      ct.textContent = "Offline";
      dot.classList.add("is-offline");
    } else {
      const n = d.count || 0;
      ct.textContent = n === 1 ? "1 online" : `${n} online`;
      if (n === 0) dot.classList.add("is-empty");
    }
    if (typeof window._onlineData !== "undefined") window._onlineData(d);
  }

  async function fetchOnline() {
    const base = (window.MIMIC_API_BASE || "").replace(/\/$/, "");
    try {
      const r = await fetch(base + "/api/server-status", { headers: { Accept: "application/json" } });
      if (!r.ok) { applyServerStatus({ mode: "offline", count: 0 }); return; }
      applyServerStatus(await r.json());
    } catch (e) {
      applyServerStatus({ mode: "offline", count: 0 });
    }
  }

  // Admins: a link to the world bot console (console.html).
  function showConsoleLink() {
    document.querySelectorAll("#maint-toggle").forEach(btn => {
      if (btn.previousElementSibling && btn.previousElementSibling.classList.contains("console-link")) return;
      btn.insertAdjacentHTML("beforebegin",
        `<a href="console.html" class="console-link" title="World bot console"
            style="font-family:var(--mono);font-size:0.75rem;color:${here === "console.html" ? "var(--crystal-amber)" : "var(--ink-soft)"};text-decoration:none;padding:0 6px">&gt;_</a>`);
    });
  }

  function wireMaintenanceToggle(base) {
    document.querySelectorAll("#maint-toggle").forEach(btn => {
      btn.style.display = "";
      btn.onclick = async () => {
        const dot = document.getElementById("online-dot");
        const currentlyMaint = dot && dot.classList.contains("is-maintenance");
        const action = currentlyMaint ? "disable maintenance mode" : "enable maintenance mode";
        if (!confirm(`Are you sure you want to ${action}?`)) return;
        try {
          const r = await fetch(base + "/api/server-status/maintenance", {
            method: "POST",
            credentials: "include",
            headers: { "Content-Type": "application/json", Accept: "application/json" },
            body: JSON.stringify({ enabled: !currentlyMaint }),
          });
          if (r.ok) fetchOnline();
        } catch (e) {}
      };
    });
  }

  // ── The news ticker: only the exceptional (ticker.py - an HNM beaten, a
  // famous drop, a server first, a level 75), under the header on every page.
  const TICKER_NEW_SEC = 15 * 60;
  const TICKER_ICON = { hnm: "&#9876;", znm: "&#9876;", znm: "&#9876;", drop: "&#10022;", first: "&#9733;", level: "&#9650;" };
  let tickerShown = "";

  function tickerAgo(ts, now) {
    const m = Math.max(0, Math.round((now - ts) / 60));
    return m < 1 ? "just now" : m < 60 ? m + "m ago" : Math.round(m / 60) + "h ago";
  }

  async function fetchTicker() {
    let d;
    try {
      const base = (window.MIMIC_API_BASE || "").replace(/\/$/, "");
      const r = await fetch(base + "/api/ticker", { headers: { Accept: "application/json" } });
      if (!r.ok) return;
      d = await r.json();
    } catch (_) { return; }
    let el = document.getElementById("news-ticker");
    if (!el) {
      el = document.createElement("div");
      el.id = "news-ticker";
      el.className = "news-ticker";
      el.hidden = true;
      el.setAttribute("aria-label", "Latest news");
      // Under the section bar when there is one, else under the header.
      const header = document.querySelector(".section-subnav") || document.querySelector(".site-header");
      if (header) header.insertAdjacentElement("afterend", el); else document.body.prepend(el);
    }
    const items = d.items || [];
    if (!items.length) { el.hidden = true; tickerShown = ""; return; }
    const one = i => {
      const fresh = d.now - i.ts < TICKER_NEW_SEC;
      return `<a class="tk-item tk-${escapeHtml(i.kind)}${fresh ? " tk-new" : ""}" href="bot.html?id=${Number(i.charid)}">`
        + `<span class="tk-icon" aria-hidden="true">${TICKER_ICON[i.kind] || "&#9670;"}</span>`
        + `${fresh ? `<span class="tk-badge">New</span>` : ""}${escapeHtml(i.text)}`
        + `<span class="tk-ago">${tickerAgo(i.ts, d.now)}</span></a>`;
    };
    const list = items.map(one).join("");
    // (only rebuilt when it changed: a rebuild restarts the scroll)
    const key = items.map(i => i.ts + ":" + i.text).join("|") + "|" + items.filter(i => d.now - i.ts < TICKER_NEW_SEC).length;
    el.hidden = false;
    if (key === tickerShown) return;
    tickerShown = key;
    // Two copies side by side: the scroll moves one width and starts again unseen.
    el.innerHTML = `<span class="tk-label">Latest</span><div class="tk-window"><div class="tk-track">`
      + `<div class="tk-run">${list}</div><div class="tk-run" aria-hidden="true">${list}</div></div></div>`;
    const track = el.querySelector(".tk-track");
    const width = el.querySelector(".tk-run").scrollWidth;
    track.style.animationDuration = Math.max(30, width / 45) + "s";  // ~45px a second, whatever the length
  }

  // bots.html?q=name (the section bar's search): fill its own search box and run it.
  function applyDirectoryQuery() {
    if (here !== "bots.html") return;
    const q = new URLSearchParams(location.search).get("q");
    const box = document.getElementById("bot-search");
    if (!q || !box) return;
    box.value = q;
    setTimeout(() => box.dispatchEvent(new Event("input", { bubbles: true })), 0);
  }

  // ── Site-wide search: a dropdown of the best of each kind as you type ──
  const GS_ICON = {
    adventurers: "&#9670;", linkshells: "&#9741;", items: "&#9635;", monsters: "&#9760;", zones: "&#9650;",
    battlefields: "&#9876;", missions: "&#9733;", quests: "&#10070;", pages: "&#8594;",
  };
  function wireSearch() {
    const form = document.querySelector(".subnav-search");
    if (!form) return;
    const box = form.querySelector("input");
    const drop = form.querySelector(".gs-drop");
    let timer = null, seq = 0, links = [], active = -1, lastQ = "";

    const close = () => { drop.hidden = true; active = -1; form.classList.remove("is-open"); };
    const paint = () => links.forEach((a, i) => a.classList.toggle("is-active", i === active));

    function row(kind, r) {
      const pic = kind === "items" ? `<img class="gs-ico" src="${escapeHtml(r.icon)}" alt="" loading="lazy">`
        : kind === "adventurers" && r.race ? `<img class="gs-ico gs-face" src="/face-icon/${r.race}/${r.face}" alt="" loading="lazy">`
        : `<span class="gs-ico gs-glyph" aria-hidden="true">${GS_ICON[kind] || "&#9670;"}</span>`;
      const extra = kind === "adventurers" && r.online ? `<span class="gs-online" title="Online"></span>`
        : (kind === "missions" || kind === "quests") && r.done ? `<span class="gs-tag">${r.done} done</span>`
        : r.kind === "NM" || r.kind === "HNM" ? `<span class="gs-tag gs-tag--nm">${r.kind}</span>` : "";
      return `<a class="gs-row" role="option" href="${escapeHtml(r.url)}">${pic}
        <span class="gs-text"><span class="gs-name">${escapeHtml(r.name)}${extra}</span>
        <span class="gs-sub">${escapeHtml(r.sub || "")}</span></span></a>`;
    }

    async function run(q) {
      const mine = ++seq;
      let d;
      try {
        const res = await fetch(`/api/search?q=${encodeURIComponent(q)}`);
        d = await res.json();
      } catch (e) { return; }
      if (mine !== seq || box.value.trim() !== q) return;
      const groups = d.groups || [];
      const all = `<a class="gs-row gs-all" role="option" href="search.html?q=${encodeURIComponent(q)}">See all results for &ldquo;${escapeHtml(q)}&rdquo;<span aria-hidden="true">&rarr;</span></a>`;
      drop.innerHTML = groups.length
        ? groups.map(g => `<div class="gs-group"><div class="gs-head"><span>${escapeHtml(g.label)}</span>${g.total > g.results.length
            ? `<a href="search.html?q=${encodeURIComponent(q)}&type=${g.kind}">${g.total} &rarr;</a>` : ""}</div>
            ${g.results.map(r => row(g.kind, r)).join("")}</div>`).join("") + all
        : `<div class="gs-empty">${d.ready === false ? "Still reading the game data - try again in a moment." : `Nothing found for &ldquo;${escapeHtml(q)}&rdquo;.`}</div>`;
      links = [...drop.querySelectorAll("a.gs-row")];
      active = -1;
      drop.hidden = false;
      form.classList.add("is-open");
    }

    box.addEventListener("input", () => {
      const q = box.value.trim();
      clearTimeout(timer);
      if (q.length < 2) { close(); lastQ = ""; return; }
      if (q === lastQ) return;
      lastQ = q;
      timer = setTimeout(() => run(q), 140);
    });
    box.addEventListener("focus", () => { if (box.value.trim().length >= 2 && drop.innerHTML) { drop.hidden = false; form.classList.add("is-open"); } });
    box.addEventListener("keydown", e => {
      if (e.key === "Escape") { close(); box.blur(); return; }
      if (drop.hidden || !links.length) return;
      if (e.key === "ArrowDown") { e.preventDefault(); active = (active + 1) % links.length; paint(); links[active].scrollIntoView({ block: "nearest" }); }
      else if (e.key === "ArrowUp") { e.preventDefault(); active = active <= 0 ? links.length - 1 : active - 1; paint(); links[active].scrollIntoView({ block: "nearest" }); }
      else if (e.key === "Enter" && active >= 0) { e.preventDefault(); location.href = links[active].href; }
    });
    document.addEventListener("click", e => { if (!form.contains(e.target)) close(); });
    // "/" anywhere (not while typing) jumps to the search.
    document.addEventListener("keydown", e => {
      if (e.key !== "/" || e.ctrlKey || e.metaKey || e.altKey) return;
      const t = e.target;
      if (t && (t.isContentEditable || /^(INPUT|TEXTAREA|SELECT)$/.test(t.tagName))) return;
      e.preventDefault();
      box.focus();
      box.select();
    });
  }

  document.addEventListener("DOMContentLoaded", () => {
    renderHeader();
    wireSearch();
    applyDirectoryQuery();
    renderFooter();
    fetchOnline();
    setInterval(fetchOnline, 30000);
    fetchTicker();
    setInterval(fetchTicker, 60000);
  });
})();
