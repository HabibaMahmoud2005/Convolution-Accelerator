/* docs/journey/assets/app.js — Golden Obsidian Engineering Document Journey */
(function () {
  const DATA = window.JOURNEY_DATA;
  if (!DATA) {
    document.getElementById("stepsList").innerHTML =
      "<p style='color:#f87171'>Missing journey_data.js — run <code>make docs</code> from repo root.</p>";
    return;
  }

  function escHtml(s) {
    return String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
  }

  function renderInline(text) {
    const stash = [];
    const put = (html) => {
      const i = stash.length;
      stash.push(html);
      return `\u0000${i}\u0000`;
    };
    let t = text;
    t = t.replace(/``\s*([^`]*`[^`]*|.+?)\s*``/g, (_, c) => put(`<code>${escHtml(c.trim())}</code>`));
    t = t.replace(/`([^`]+)`/g, (_, c) => put(`<code>${escHtml(c)}</code>`));
    t = t.replace(/(?<!\$)\$(?!\$)([^$\n]+?)(?<!\$)\$(?!\$)/g, (_, m) => put(`<code>${escHtml(m)}</code>`));
    t = t.replace(/\[([^\]]+)\]\(([^)]+)\)/g, (_, lbl, url) => put(`<a href="${escHtml(url)}" target="_blank">${escHtml(lbl)}</a>`));
    t = escHtml(t);
    t = t.replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>");
    t = t.replace(/(?<!\*)\*([^*]+)\*(?!\*)/g, "<em>$1</em>");
    t = t.replace(/\u0000(\d+)\u0000/g, (_, idx) => stash[Number(idx)]);
    return t;
  }

  function renderMarkdown(md) {
    const lines = md.split(/\r?\n/);
    const html = [];
    let i = 0, inUl = false, inOl = false;
    const closeLists = () => {
      if (inUl) { html.push("</ul>"); inUl = false; }
      if (inOl) { html.push("</ol>"); inOl = false; }
    };
    while (i < lines.length) {
      const s = lines[i].trim();
      if (!s) { closeLists(); i++; continue; }
      if (/^-{3,}$/.test(s)) { closeLists(); html.push("<hr style='border:0;border-top:1px solid #2a303c;margin:16px 0'>"); i++; continue; }
      if (s.startsWith("```")) {
        closeLists();
        const buf = []; i++;
        while (i < lines.length && !lines[i].trim().startsWith("```")) { buf.push(escHtml(lines[i])); i++; }
        i++;
        html.push(`<pre><code>${buf.join("\n")}</code></pre>`);
        continue;
      }
      if (s.startsWith("$$")) {
        closeLists();
        let body = s.slice(2);
        if (body.endsWith("$$")) { body = body.slice(0, -2); i++; }
        else {
          const buf = [body]; i++;
          while (i < lines.length && !lines[i].trim().endsWith("$$")) { buf.push(lines[i]); i++; }
          if (i < lines.length) { buf.push(lines[i].trim().slice(0, -2)); i++; }
          body = buf.join("\n");
        }
        html.push(`<div class="math-block">${escHtml(body.trim())}</div>`);
        continue;
      }
      const hm = s.match(/^(#{1,4})\s+(.*)$/);
      if (hm) { closeLists(); html.push(`<h${hm[1].length}>${renderInline(hm[2])}</h${hm[1].length}>`); i++; continue; }
      if (s.startsWith(">")) {
        closeLists();
        const q = [];
        while (i < lines.length && lines[i].trim().startsWith(">")) { q.push(lines[i].trim().replace(/^>\s?/, "")); i++; }
        html.push(`<blockquote>${renderInline(q.join(" "))}</blockquote>`);
        continue;
      }
      if (s.startsWith("|") && i + 1 < lines.length && /^\|[\s:|-]+\|?$/.test(lines[i + 1].trim())) {
        closeLists();
        const rows = [];
        while (i < lines.length && lines[i].trim().startsWith("|")) {
          rows.push(lines[i].trim().replace(/^\||\|$/g, "").split("|").map(c => c.trim()));
          i++;
        }
        let tbl = "<table><thead><tr>" + rows[0].map(c => `<th>${renderInline(c)}</th>`).join("") + "</tr></thead><tbody>";
        for (let r = 2; r < rows.length; r++) {
          tbl += "<tr>" + rows[r].map(c => `<td>${renderInline(c)}</td>`).join("") + "</tr>";
        }
        tbl += "</tbody></table>";
        html.push(tbl);
        continue;
      }
      const ul = s.match(/^[-*]\s+(.*)$/);
      if (ul) {
        if (inOl) { html.push("</ol>"); inOl = false; }
        if (!inUl) { html.push("<ul>"); inUl = true; }
        html.push(`<li>${renderInline(ul[1])}</li>`); i++; continue;
      }
      const ol = s.match(/^\d+\.\s+(.*)$/);
      if (ol) {
        if (inUl) { html.push("</ul>"); inUl = false; }
        if (!inOl) { html.push("<ol>"); inOl = true; }
        html.push(`<li>${renderInline(ol[1])}</li>`); i++; continue;
      }
      closeLists();
      html.push(`<p>${renderInline(s)}</p>`); i++;
    }
    closeLists();
    return html.join("\n");
  }

  // Step 0 -> Step 5 Card Definitions
  const STEP_META = [
    {
      num: 0,
      stageIdx: 0,
      title: "Start Here — System Overview & Quick Start",
      desc: "Convolution spec, end-to-end 5-stage pipeline, 6 KB SRAM budget, top-level ports (conv_accel.v), and locked job lifecycle.",
      handoff: "Handoff \u2192 Step 1: Unpacking & row-aligning 32-bit input streams into 6 KB SRAM",
    },
    {
      num: 1,
      stageIdx: 1,
      title: "Stage 1 — Input Subsystem (Loader, SRAMs & Feeders)",
      desc: "Row-aligned 4 KB image SRAM, zero-arbiter Port A/B dual-port read schedule, 1-word kernel prefetch (kbuf), and 2c column skew chain.",
      handoff: "Handoff \u2192 Step 2: Skewed pixel & weight waves arriving at PE(r,c) @ s+4+n+r+2c",
    },
    {
      num: 2,
      stageIdx: 2,
      title: "Stage 2 — 8\u00d78 Systolic Core, Dadda MAC & Clock Gating",
      desc: "64 identical Output-Stationary PEs, 8'hFF bus tagging, self-timed 4-bit Director drain, fused 9-row Dadda CSA + Kogge-Stone 24, and depth-1 ICGs.",
      handoff: "Handoff \u2192 Step 3: Lockstep 24-bit sums draining into the 4-lane output pipeline",
    },
    {
      num: 3,
      stageIdx: 3,
      title: "Stage 3 — Output Pipeline, Ping-Pong SRAM & Streamer",
      desc: "5-bit mux_director (8\u21924), 2-stage 33-bit scaler (dadda_mul_24x8 + KS32 + job_bias), saturating shifter, 1 KB ping-pong SRAM, and 4-entry credit FIFO.",
      handoff: "Handoff \u2192 Step 4: Coordinating pass overlap, row aggregation & multi-job preload",
    },
    {
      num: 4,
      stageIdx: 4,
      title: "Stage 4 — Controller, Optimizations & Overlapped Bonus",
      desc: "Option 1 Pass Overlap (GAP_END=10), Early Phase 3 (N>32), Bottom-Row Aggregation (map_lane), and +define+OVERLAPPED multi-job preloading.",
      handoff: "Handoff \u2192 Step 5: Oral-defense Q&A drill, CLI shortcuts & 1:1 hardware simulator",
    },
    {
      num: 5,
      stageIdx: -1,
      title: "Team Reference, CLI Shortcuts & Oral Defense Drill",
      desc: "Complete 15-question Oral Defense Q&A bank covering every subsystem, one-command Makefile cheatsheet (make unit/rtl/gls/metrics/check-sub), and master LaTeX book.",
      handoff: "Journey Complete \u2713 Ready for LibreLane signoff & Monday 21 Dec oral defense",
    },
  ];

  // Render Step 0..5 Cards
  const stepsEl = document.getElementById("stepsList");
  stepsEl.innerHTML = STEP_META.map((m) => {
    if (m.stageIdx >= 0) {
      return `
        <article class="step-card">
          <div class="step-badge"><span>STEP</span><strong>${m.num}</strong></div>
          <div class="step-body">
            <h2>${escHtml(m.title)}</h2>
            <p>${escHtml(m.desc)}</p>
            <div class="handoff">${escHtml(m.handoff)}</div>
          </div>
          <div class="step-actions">
            <button class="act-btn" data-open-stage="${m.stageIdx}" data-tab="flow">
              <span>&#128196; Read Step ${m.num} Flow</span>
              <span class="tag">FLOW &middot; PDF</span>
            </button>
            <button class="act-btn" data-open-stage="${m.stageIdx}" data-tab="code">
              <span>&#129513; Code Walkthrough</span>
              <span class="tag muted">RTL &middot; PDF</span>
            </button>
          </div>
        </article>`;
    }
    return `
      <article class="step-card">
        <div class="step-badge"><span>STEP</span><strong>${m.num}</strong></div>
        <div class="step-body">
          <h2>${escHtml(m.title)}</h2>
          <p>${escHtml(m.desc)}</p>
          <div class="handoff">${escHtml(m.handoff)}</div>
        </div>
        <div class="step-actions">
          <button class="act-btn" id="btnOpenQA">
            <span>&#127891; Oral Defense Q&amp;A (15)</span>
            <span class="tag">DRILL</span>
          </button>
          <button class="act-btn" id="btnOpenShortcuts">
            <span>&#9889; CLI Shortcuts Cheatsheet</span>
            <span class="tag muted">MAKE</span>
          </button>
        </div>
      </article>`;
  }).join("");

  // Render Bottom 4 Architecture Reference Cards
  const refEl = document.getElementById("refGrid");
  refEl.innerHTML = DATA.arch_refs.map((doc, idx) => `
    <button class="ref-card" data-open-arch="${idx}">
      <div>
        <h3>${escHtml(doc.title)}</h3>
        <p>${escHtml(doc.sub)}</p>
      </div>
      <div class="ref-links">
        <span class="ref-pill">READ</span>
        <span class="ref-pill">TEX / PDF</span>
      </div>
    </button>
  `).join("");

  // Modal Controller
  const backdrop = document.getElementById("modalBackdrop");
  const mTitle = document.getElementById("modalTitle");
  const mTools = document.getElementById("modalTools");
  const mBody = document.getElementById("modalBody");

  function closeModal() {
    backdrop.classList.remove("open");
  }

  function openStageModal(stageIdx, tab) {
    const st = DATA.stages[stageIdx];
    const flowPdf = "pdf/" + st.flow_file.replace(".md", ".pdf");
    const codePdf = "pdf/" + st.code_file.replace(".md", ".pdf");
    const flowTex = "tex/" + st.flow_file.replace(".md", ".tex");

    mTitle.textContent = `Step ${stageIdx} — ${st.short}`;
    mTools.innerHTML = `
      <div class="tab-group">
        <button class="tab-btn ${tab === "flow" ? "active" : ""}" data-mtab="flow">Flow</button>
        <button class="tab-btn ${tab === "code" ? "active" : ""}" data-mtab="code">Code</button>
        <button class="tab-btn ${tab === "split" ? "active" : ""}" data-mtab="split">Split</button>
        <button class="tab-btn ${tab === "qa" ? "active" : ""}" data-mtab="qa">Q&amp;A</button>
      </div>
      <a class="small-btn" href="${escHtml(tab === "code" ? codePdf : flowPdf)}" target="_blank">Open PDF</a>
      <a class="small-btn" href="${escHtml(flowTex)}" target="_blank">.tex</a>
      <button class="small-btn" id="btnCloseModal">&times; Close</button>
    `;

    if (tab === "flow") {
      mBody.innerHTML = `<div class="md">${renderMarkdown(st.flow_md)}</div>`;
    } else if (tab === "code") {
      mBody.innerHTML = `<div class="md">${renderMarkdown(st.code_md)}</div>`;
    } else if (tab === "split") {
      mBody.innerHTML = `
        <div class="split-grid">
          <div class="split-col md">${renderMarkdown(st.flow_md)}</div>
          <div class="split-col md">${renderMarkdown(st.code_md)}</div>
        </div>`;
    } else {
      mBody.innerHTML = `<div class="qa-list">
        ${st.qa.map(item => `<div class="qa-item"><h4>Q: ${escHtml(item.q)}</h4><p>${escHtml(item.a)}</p></div>`).join("")}
      </div>`;
    }

    mTools.querySelectorAll(".tab-btn").forEach(b => {
      b.addEventListener("click", () => openStageModal(stageIdx, b.dataset.mtab));
    });
    document.getElementById("btnCloseModal").addEventListener("click", closeModal);
    mBody.scrollTop = 0;
    backdrop.classList.add("open");
  }

  function openArchModal(archIdx) {
    const doc = DATA.arch_refs[archIdx];
    const texRel = doc.pdf.replace("/pdf/", "/tex/").replace(".pdf", ".tex");
    mTitle.textContent = doc.title;
    mTools.innerHTML = `
      <a class="small-btn" href="${escHtml(doc.pdf)}" target="_blank">Open PDF</a>
      <a class="small-btn" href="${escHtml(texRel)}" target="_blank">.tex</a>
      <a class="small-btn" href="${escHtml(doc.rel)}" target="_blank">.md</a>
      <button class="small-btn" id="btnCloseModal">&times; Close</button>
    `;
    mBody.innerHTML = `<div class="md">${renderMarkdown(doc.md)}</div>`;
    document.getElementById("btnCloseModal").addEventListener("click", closeModal);
    mBody.scrollTop = 0;
    backdrop.classList.add("open");
  }

  function openAllQA() {
    mTitle.textContent = "Complete Oral Defense Q&A Bank (All 5 Stages)";
    mTools.innerHTML = `
      <a class="small-btn" href="pdf/journey_master.pdf" target="_blank">Open Master PDF</a>
      <a class="small-btn" href="tex/journey_master.tex" target="_blank">Master .tex Book</a>
      <button class="small-btn" id="btnCloseModal">&times; Close</button>
    `;
    const allItems = DATA.stages.flatMap((st, idx) =>
      st.qa.map(item => `<div class="qa-item"><h4>[Step ${idx} &middot; ${escHtml(st.short)}] ${escHtml(item.q)}</h4><p>${escHtml(item.a)}</p></div>`)
    );
    mBody.innerHTML = `<div class="qa-list">${allItems.join("")}</div>`;
    document.getElementById("btnCloseModal").addEventListener("click", closeModal);
    mBody.scrollTop = 0;
    backdrop.classList.add("open");
  }

  function openShortcuts() {
    mTitle.textContent = "CLI Shortcuts & Makefile Cheatsheet";
    mTools.innerHTML = `<button class="small-btn" id="btnCloseModal">&times; Close</button>`;
    mBody.innerHTML = `<div class="md">${renderMarkdown(DATA.shortcuts_md || "Run `make help` from repo root.")}</div>`;
    document.getElementById("btnCloseModal").addEventListener("click", closeModal);
    mBody.scrollTop = 0;
    backdrop.classList.add("open");
  }

  // Event Bindings
  stepsEl.querySelectorAll("[data-open-stage]").forEach(btn => {
    btn.addEventListener("click", () => openStageModal(Number(btn.dataset.openStage), btn.dataset.tab));
  });
  refEl.querySelectorAll("[data-open-arch]").forEach(btn => {
    btn.addEventListener("click", () => openArchModal(Number(btn.dataset.openArch)));
  });
  document.getElementById("btnOpenQA").addEventListener("click", openAllQA);
  document.getElementById("btnOpenShortcuts").addEventListener("click", openShortcuts);

  backdrop.addEventListener("click", (e) => { if (e.target === backdrop) closeModal(); });
  document.addEventListener("keydown", (e) => { if (e.key === "Escape") closeModal(); });
})();
