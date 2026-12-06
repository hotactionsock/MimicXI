// Clips of the live camera's big moments (clips.py): a strip of thumbnails,
// each opening the clip in a player over the page.
//
//   MimicClips.mount(element, { charid, limit, title, empty })
//
// The strip (and its title) stay hidden while there's nothing to show,
// unless `empty` gives a line for that.
(function () {
  const esc = s => String(s == null ? "" : s).replace(/[&<>"']/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
  const LABEL = { bcnm_won: "Battlefield won", nm_defeated: "Notorious monster", level_up: "Level up" };

  function ago(ts) {
    const s = Math.max(0, Date.now() / 1000 - ts);
    if (s < 3600) return Math.max(1, Math.round(s / 60)) + "m ago";
    if (s < 86400) return Math.round(s / 3600) + "h ago";
    return Math.round(s / 86400) + "d ago";
  }

  let overlay = null;
  function play(clip) {
    if (!overlay) {
      overlay = document.createElement("div");
      overlay.className = "clip-overlay";
      overlay.innerHTML = `<div class="clip-player"><video controls autoplay playsinline></video>
        <div class="clip-player-bar"><span class="clip-player-title"></span><button type="button" class="clip-close" aria-label="Close">&times;</button></div></div>`;
      overlay.addEventListener("click", ev => {
        if (ev.target === overlay || ev.target.closest(".clip-close")) close();
      });
      document.addEventListener("keydown", ev => { if (ev.key === "Escape") close(); });
      document.body.appendChild(overlay);
    }
    const video = overlay.querySelector("video");
    video.src = clip.url;
    overlay.querySelector(".clip-player-title").innerHTML =
      `<a href="bot.html?id=${clip.charid}">${esc(clip.name)}</a> &middot; ${esc(clip.title)}`;
    overlay.classList.add("open");
    video.play().catch(() => {});
  }
  function close() {
    if (!overlay) return;
    overlay.classList.remove("open");
    const video = overlay.querySelector("video");
    video.pause();
    video.removeAttribute("src");
    video.load();
  }

  async function mount(el, opts) {
    opts = opts || {};
    const q = new URLSearchParams({ limit: opts.limit || 8 });
    if (opts.charid) q.set("charid", opts.charid);
    let clips = [];
    try {
      const r = await fetch("/api/clips?" + q, { credentials: "same-origin" });
      clips = (await r.json()).clips || [];
    } catch (_) { /* (none shown) */ }

    if (!clips.length && !opts.empty) { el.hidden = true; return; }
    el.hidden = false;
    el.innerHTML = `${opts.title ? `<h2 class="section-label">${esc(opts.title)}</h2>` : ""}
      ${clips.length ? `<div class="clip-grid">${clips.map((c, i) => `
        <button type="button" class="clip-card" data-clip="${i}" title="${esc(c.title)}">
          <span class="clip-thumb">${c.thumb ? `<img src="${esc(c.thumb)}" alt="" loading="lazy">` : ""}<span class="clip-play">&#9654;</span><span class="clip-len">${c.seconds}s</span></span>
          <span class="clip-meta"><span class="clip-kind">${esc(LABEL[c.event] || "Highlight")} &middot; ${ago(c.ts)}</span>
          <span class="clip-title">${esc(c.title)}</span></span>
        </button>`).join("")}</div>` : `<p class="feed-empty">${esc(opts.empty)}</p>`}`;
    el.querySelectorAll("[data-clip]").forEach(b => b.addEventListener("click", () => play(clips[Number(b.dataset.clip)])));
  }

  window.MimicClips = { mount, play };
})();
