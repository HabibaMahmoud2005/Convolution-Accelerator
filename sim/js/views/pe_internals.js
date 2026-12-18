/* sim/js/views/pe_internals.js — Visual PE Schematic, 24-Bit Dadda CSA Dot-Matrix & ICG Waveform Lab */
(function () {
  const { ConvAccelSim } = window.RTLEngine;
  const { PRESETS } = window.SimPresets;
  const params = new URLSearchParams(window.location.search);

  const srcMode = document.getElementById("srcMode");
  const presetSel = document.getElementById("presetSel");
  const sandBar = document.getElementById("sandBar");
  const btnPlay = document.getElementById("btnPlay");

  Object.entries(PRESETS).forEach(([k, v]) => {
    const o = document.createElement("option"); o.value = k; o.textContent = v.label; presetSel.appendChild(o);
  });
  if (params.get("preset") && PRESETS[params.get("preset")]) presetSel.value = params.get("preset");

  let selR = Number(params.get("r") || 0);
  let selC = Number(params.get("c") || 0);
  let sim = null;
  let playTimer = null;
  let waveHist = [];
  let accClkTotal = 0, accClkOn = 0;

  const hex24 = v => "0x" + ((v >>> 0) & 0xffffff).toString(16).toUpperCase().padStart(6, "0");
  function csa24(a, b, c) {
    const s = (a ^ b ^ c) & 0xffffff;
    const cout = (((a & b) | ((a ^ b) & c)) << 1) & 0xffffff;
    return [s, cout];
  }

  function pal() {
    const cs = getComputedStyle(document.documentElement);
    const g = (v, fb) => cs.getPropertyValue(v).trim() || fb;
    return {
      bg: g("--bg", "#16120c"), card: g("--card", "#211b12"), line: g("--line", "#3f3423"),
      fg: g("--fg", "#f3e8d2"), mut: g("--mut", "#b3a184"), ac: g("--ac", "#e5ab42"),
      on: g("--on", "#6fd1a6"), onbg: g("--onbg", "#173b2e"),
      pa: g("--pa", "#38bdf8"), pb: g("--pb", "#fb923c"), wb: g("--wb", "#4b3511"), wf: g("--wf", "#f7cf78"),
    };
  }

  function stopPlay() {
    if (playTimer) { clearInterval(playTimer); playTimer = null; }
    btnPlay.textContent = "▶ Play";
  }

  function recordWave() {
    const p = sim.pes[selR][selC];
    const pipeEn = sim.telemetry.arrayClkEn ? 1 : 0;
    const kValid = p.lastKValid ? 1 : 0;
    const drain = p.lastDrain ? 1 : 0;
    const accEn = pipeEn && (kValid || drain) ? 1 : 0;
    accClkTotal++;
    if (accEn) accClkOn++;
    waveHist.push({ cyc: sim.cycle, pipeEn, kValid, drain, accEn, dir: p.director });
    if (waveHist.length > 28) waveHist.shift();
  }

  function stepOnce() {
    sim.step();
    recordWave();
  }

  function initSim(targetCyc) {
    stopPlay();
    sim = new ConvAccelSim(PRESETS[presetSel.value].jobs, { overlapped: params.get("mode") === "overlapped" });
    waveHist = []; accClkTotal = 0; accClkOn = 0;
    const n = Math.min(Number(targetCyc || 0), 25000);
    for (let i = 0; i < n && !sim.isFinished(); i++) stepOnce();
    if (n === 0) recordWave();
    render();
  }

  function getProbeState() {
    if (srcMode.value === "sandbox") {
      const x = Math.max(0, Math.min(255, +document.getElementById("sbX").value || 0));
      const w = Math.max(0, Math.min(255, +document.getElementById("sbW").value || 0));
      const accIn = Math.max(0, Math.min(16646400, +document.getElementById("sbAcc").value || 0));
      const kValid = document.getElementById("sbKv").checked ? 1 : 0;
      const pipeEn = document.getElementById("sbPipe").checked ? 1 : 0;
      const accOut = kValid ? ((accIn + x * w) & 0xffffff) : accIn;
      return {
        x, w, accIn, accOut, kValid, kEnd: 0, drain: 0, pipeEn,
        dir: 0, busIn: kValid ? ((0xff << 16) | (1 << 15) | w) >>> 0 : 0xff0000,
        busOut: kValid ? ((0xff << 16) | (1 << 15) | w) >>> 0 : 0xff0000,
      };
    }
    const p = sim.pes[selR][selC];
    const tag = (p.lastBusIn >>> 16) & 0xff;
    const vld = (p.lastBusIn >>> 15) & 1;
    const end = (p.lastBusIn >>> 14) & 1;
    const w = p.lastBusIn & 0xff;
    const kValid = (tag === 0xff && vld === 1) ? 1 : 0;
    const pipeEn = sim.telemetry.arrayClkEn ? 1 : 0;
    const accIn = (pipeEn && kValid && !p.lastDrain) ? ((p.acc - p.lastXIn * w) & 0xffffff) : p.acc;
    return {
      x: p.lastXIn, w, accIn, accOut: p.acc, kValid, kEnd: (tag === 0xff && end === 1) ? 1 : 0,
      drain: p.lastDrain ? 1 : 0, pipeEn, dir: p.director, busIn: p.lastBusIn, busOut: p.bus_out,
    };
  }

  function renderMiniArr() {
    let h = "";
    for (let r = 0; r < 8; r++) {
      for (let c = 0; c < 8; c++) {
        const p = sim.pes[r][c];
        let cls = "mini-pe";
        if (r === selR && c === selC) cls += " sel";
        if (p.lastDrain) cls += " drn";
        else if (p.lastMac) cls += " mac";
        else if (p.director !== 0) cls += " cnt";
        h += `<div class="${cls}" data-r="${r}" data-c="${c}" title="PE(${r},${c}) acc=${p.acc} dir=${p.director}">${r},${c}</div>`;
      }
    }
    const el = document.getElementById("miniArr");
    el.innerHTML = h;
    el.querySelectorAll(".mini-pe").forEach(d => {
      d.addEventListener("click", () => {
        selR = +d.dataset.r; selC = +d.dataset.c;
        render();
      });
    });
  }

  function renderSchematic(st) {
    const P = pal();
    const accEn = st.pipeEn && (st.kValid || st.drain);
    const macWire = st.kValid ? P.on : P.line;
    const drnWire = st.drain ? P.ac : P.line;
    const clkReg = st.pipeEn ? P.pa : P.line;
    const clkAcc = accEn ? P.ac : P.line;

    document.getElementById("peSvgWrap").innerHTML = `
      <svg viewBox="0 0 680 235" style="width:100%;height:auto;display:block;border-radius:8px;background:${P.bg};border:1px solid ${P.line};">
        <defs><marker id="pa" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto-start-reverse"><path d="M0 0 L10 5 L0 10z" fill="${P.ac}"/></marker></defs>
        <!-- Inputs -->
        <rect x="12" y="24" width="98" height="40" rx="6" fill="${P.card}" stroke="${st.kValid ? P.pa : P.line}" stroke-width="1.6"/>
        <text x="61" y="41" fill="${P.mut}" font-size="10" text-anchor="middle">x_in [7:0]</text>
        <text x="61" y="57" fill="${P.fg}" font-size="12" font-weight="700" text-anchor="middle">${st.x}</text>

        <rect x="12" y="86" width="98" height="50" rx="6" fill="${P.card}" stroke="${st.kValid ? P.ac : P.line}" stroke-width="1.6"/>
        <text x="61" y="103" fill="${P.mut}" font-size="10" text-anchor="middle">bus_in [23:0]</text>
        <text x="61" y="118" fill="${P.ac}" font-size="10.5" font-weight="700" text-anchor="middle">${hex24(st.busIn)}</text>
        <text x="61" y="131" fill="${P.mut}" font-size="9" text-anchor="middle">kv=${st.kValid} end=${st.kEnd} w=${st.w}</text>

        <!-- Operand Isolation Gate -->
        <rect x="142" y="24" width="108" height="56" rx="7" fill="${st.kValid ? P.onbg : P.card}" stroke="${macWire}" stroke-width="1.6"/>
        <text x="196" y="42" fill="${st.kValid ? P.on : P.mut}" font-size="10" font-weight="700" text-anchor="middle">Operand Isolation</text>
        <text x="196" y="57" fill="${P.fg}" font-size="10" text-anchor="middle">${st.kValid ? `mul=${st.x}×${st.w}` : "MUTED (0, 0, 0)"}</text>
        <text x="196" y="71" fill="${P.mut}" font-size="9" text-anchor="middle">gated by k_valid</text>

        <!-- Fused Dadda CSA + KS24 -->
        <rect x="282" y="18" width="142" height="68" rx="8" fill="${st.kValid ? P.wb : P.card}" stroke="${st.kValid ? P.ac : P.line}" stroke-width="1.8"/>
        <text x="353" y="38" fill="${P.wf}" font-size="11" font-weight="700" text-anchor="middle">dadda_mac_8x8_24</text>
        <text x="353" y="54" fill="${P.fg}" font-size="10" text-anchor="middle">4-Stage CSA + KS24</text>
        <text x="353" y="71" fill="${P.on}" font-size="10.5" font-weight="700" text-anchor="middle">res = ${hex24(st.kValid ? (st.accIn + st.x * st.w) : 0)}</text>

        <!-- ACC Register + u_acc_cg -->
        <rect x="456" y="18" width="110" height="68" rx="8" fill="${accEn ? P.onbg : P.card}" stroke="${clkAcc}" stroke-width="1.8"/>
        <text x="511" y="37" fill="${P.fg}" font-size="11" font-weight="700" text-anchor="middle">acc [23:0]</text>
        <text x="511" y="54" fill="${P.ac}" font-size="11" font-weight="700" text-anchor="middle">${st.accOut}</text>
        <text x="511" y="72" fill="${accEn ? P.on : P.mut}" font-size="9.5" text-anchor="middle">u_acc_cg: ${accEn ? "ON" : "GATED"}</text>

        <!-- 4-bit Director FSM -->
        <rect x="142" y="114" width="148" height="58" rx="7" fill="${st.dir || st.drain ? P.wb : P.card}" stroke="${st.drain ? P.ac : (st.dir ? P.pa : P.line)}" stroke-width="1.6"/>
        <text x="216" y="133" fill="${P.fg}" font-size="10.5" font-weight="700" text-anchor="middle">4-Bit Director FSM</text>
        <text x="216" y="149" fill="${P.ac}" font-size="11" font-weight="700" text-anchor="middle">dir = ${st.dir.toString(2).padStart(4,"0")} (${st.dir}/15)</text>
        <text x="216" y="163" fill="${P.mut}" font-size="9" text-anchor="middle">${st.drain ? "DRAIN NOW -> acc->bus!" : (st.dir ? "counting to 1111" : "IDLE")}</text>

        <!-- Vertical Drain Mux & bus_out Reg -->
        <rect x="342" y="114" width="224" height="58" rx="8" fill="${st.drain ? P.wb : P.card}" stroke="${drnWire}" stroke-width="1.8"/>
        <text x="454" y="133" fill="${P.fg}" font-size="10.5" font-weight="700" text-anchor="middle">bus_out [23:0] &amp; x_out [7:0]</text>
        <text x="454" y="149" fill="${P.wf}" font-size="10.5" text-anchor="middle">bus_out=${hex24(st.busOut)} · x_out=${st.x}</text>
        <text x="454" y="163" fill="${st.pipeEn ? P.pa : P.mut}" font-size="9.5" text-anchor="middle">u_reg_cg (36 FFs): ${st.pipeEn ? "ACTIVE (pipe_en=1)" : "GATED OFF"}</text>

        <!-- Depth-1 ICG Banner -->
        <rect x="12" y="190" width="654" height="32" rx="6" fill="${P.card}" stroke="${P.line}" stroke-width="1"/>
        <text x="339" y="210" fill="${P.mut}" font-size="10.5" text-anchor="middle">
          Depth-1 Parallel ICGs (root clk &rarr; dlclkp_4, zero nesting): u_reg_cg [pipe_en=${st.pipeEn}] &nbsp;|&nbsp; u_acc_cg [pipe_en &amp;&amp; (k_valid || drain) = ${accEn ? 1 : 0}]
        </text>

        <!-- Wires -->
        <path d="M110 44 L140 44" stroke="${macWire}" stroke-width="1.8" marker-end="url(#pa)"/>
        <path d="M110 105 L128 105 L128 62 L140 62" stroke="${macWire}" stroke-width="1.5" fill="none"/>
        <path d="M110 120 L140 135" stroke="${st.kEnd ? P.ac : P.line}" stroke-width="1.5"/>
        <path d="M250 52 L280 52" stroke="${macWire}" stroke-width="1.8" marker-end="url(#pa)"/>
        <path d="M424 52 L454 52" stroke="${macWire}" stroke-width="1.8" marker-end="url(#pa)"/>
        <path d="M511 86 L511 112" stroke="${drnWire}" stroke-width="1.8" marker-end="url(#pa)"/>
        <path d="M290 143 L340 143" stroke="${drnWire}" stroke-width="1.8" marker-end="url(#pa)"/>
      </svg>`;
  }

  function renderDaddaCanvas(st) {
    const cv = document.getElementById("daddaCanvas");
    const ctx = cv.getContext("2d");
    const P = pal();
    const W = cv.width, H = cv.height;
    ctx.fillStyle = P.bg; ctx.fillRect(0, 0, W, H);

    const a = st.kValid ? st.x : 0;
    const b = st.kValid ? st.w : 0;
    const accIn = st.kValid ? st.accIn : 0;
    const pp = Array.from({ length: 8 }, (_, i) => ((b >> i) & 1) ? ((a << i) & 0xffffff) : 0);
    const [s1a, c1a] = csa24(pp[0], pp[1], pp[2]);
    const [s1b, c1b] = csa24(pp[3], pp[4], pp[5]);
    const [s1c, c1c] = csa24(pp[6], pp[7], accIn);
    const [s2a, c2a] = csa24(s1a, c1a, s1b);
    const [s2b, c2b] = csa24(c1b, s1c, c1c);
    const [s3, c3] = csa24(s2a, c2a, s2b);
    const [s4, c4] = csa24(s3, c3, c2b);
    const res = (s4 + c4) & 0xffffff;

    document.getElementById("macEqPill").textContent = st.kValid
      ? `${a} × ${b} + ${accIn} = ${res} (${hex24(res)})`
      : `MUTED (Operand Isolation active -> 0 switching)`;

    // Draw bit column header (bit 23 .. bit 0)
    const lx = 155, colW = 33;
    ctx.font = "600 10px ui-monospace, monospace";
    ctx.textAlign = "center";
    for (let bit = 23; bit >= 0; bit--) {
      const cx = lx + (23 - bit) * colW + colW / 2;
      ctx.fillStyle = P.mut;
      ctx.fillText("b" + bit, cx, 16);
    }

    const stages = [
      { name: "Inputs (9 rows: p0..p7+acc)", rows: [...pp, accIn], col: P.pa, y: 26, h: 74 },
      { name: "CSA Stage 1 (9 -> 6 rows)",   rows: [s1a, c1a, s1b, c1b, s1c, c1c], col: P.on, y: 108, h: 52 },
      { name: "CSA Stage 2 (6 -> 4 rows)",   rows: [s2a, c2a, s2b, c2b], col: P.pb, y: 168, h: 38 },
      { name: "CSA Stage 3 (4 -> 3 rows)",   rows: [s3, c3, c2b], col: P.ac, y: 214, h: 32 },
      { name: "CSA Stage 4 (3 -> 2 rows)",   rows: [s4, c4], col: P.wf, y: 254, h: 26 },
      { name: "Kogge-Stone 24 (5 lvls)",     rows: [res], col: P.on, y: 288, h: 28 },
    ];

    stages.forEach(sg => {
      ctx.fillStyle = P.card;
      ctx.fillRect(8, sg.y, W - 16, sg.h);
      ctx.strokeStyle = P.line;
      ctx.strokeRect(8, sg.y, W - 16, sg.h);

      ctx.fillStyle = P.fg;
      ctx.textAlign = "left";
      ctx.font = "600 10px ui-monospace, monospace";
      ctx.fillText(sg.name, 14, sg.y + sg.h / 2 + 4);

      const n = sg.rows.length;
      const dy = Math.min(8, (sg.h - 8) / Math.max(1, n));
      for (let bit = 23; bit >= 0; bit--) {
        const cx = lx + (23 - bit) * colW + colW / 2;
        for (let r = 0; r < n; r++) {
          const val = (sg.rows[r] >>> bit) & 1;
          const cy = sg.y + 7 + r * dy;
          ctx.beginPath();
          ctx.arc(cx, cy, n === 1 ? 4.2 : 2.7, 0, Math.PI * 2);
          ctx.fillStyle = val ? sg.col : P.line;
          ctx.fill();
        }
      }
    });
  }

  function renderWaveCanvas() {
    const cv = document.getElementById("waveCanvas");
    const ctx = cv.getContext("2d");
    const P = pal();
    const W = cv.width, H = cv.height;
    ctx.fillStyle = P.bg; ctx.fillRect(0, 0, W, H);

    const savedPct = accClkTotal > 0 ? Math.round((1 - accClkOn / accClkTotal) * 100) : 100;
    document.getElementById("icgPctPill").textContent = `ACC Clock Gated Off: ${savedPct}% of cycles`;

    const lx = 135, cw = (W - lx - 14) / 28;
    const tracks = [
      { lbl: "clk (root)",         color: P.mut,  fn: () => 1, isClk: true },
      { lbl: "pipe_en",            color: P.pa,   fn: h => h.pipeEn },
      { lbl: "reg_clk (u_reg_cg)", color: P.pa,   fn: h => h.pipeEn, isGclk: true },
      { lbl: "k_valid || drain",   color: P.on,   fn: h => (h.kValid || h.drain) ? 1 : 0 },
      { lbl: "acc_clk (u_acc_cg)", color: P.ac,   fn: h => h.accEn, isGclk: true },
      { lbl: "director [3:0]",     color: P.pb,   isBus: true },
    ];

    tracks.forEach((tr, ti) => {
      const y0 = 18 + ti * 31;
      const hi = y0 + 4, lo = y0 + 20;
      ctx.fillStyle = P.fg;
      ctx.font = "600 10px ui-monospace, monospace";
      ctx.textAlign = "left";
      ctx.fillText(tr.lbl, 10, y0 + 16);

      ctx.strokeStyle = tr.color;
      ctx.lineWidth = 1.6;
      ctx.beginPath();
      waveHist.forEach((h, i) => {
        const x = lx + i * cw;
        if (tr.isBus) {
          ctx.fillStyle = h.dir === 15 ? P.wb : (h.dir > 0 ? P.card : P.bg);
          ctx.fillRect(x + 1, hi, cw - 2, lo - hi);
          ctx.strokeStyle = h.dir === 15 ? P.ac : P.line;
          ctx.strokeRect(x + 1, hi, cw - 2, lo - hi);
          ctx.fillStyle = h.dir === 15 ? P.wf : P.mut;
          ctx.textAlign = "center";
          ctx.fillText(h.dir ? h.dir.toString(16).toUpperCase() : "0", x + cw / 2, y0 + 16);
        } else if (tr.isClk || tr.isGclk) {
          const en = tr.fn(h);
          if (i === 0) ctx.moveTo(x, lo);
          if (en) {
            ctx.lineTo(x, lo); ctx.lineTo(x + cw * 0.15, lo);
            ctx.lineTo(x + cw * 0.15, hi); ctx.lineTo(x + cw * 0.55, hi);
            ctx.lineTo(x + cw * 0.55, lo); ctx.lineTo(x + cw, lo);
          } else {
            ctx.lineTo(x + cw, lo);
          }
        } else {
          const v = tr.fn(h) ? hi : lo;
          if (i === 0) ctx.moveTo(x, v);
          else { ctx.lineTo(x, v); }
          ctx.lineTo(x + cw, v);
        }
      });
      if (!tr.isBus) ctx.stroke();
    });
  }

  function render() {
    const isSb = srcMode.value === "sandbox";
    sandBar.style.display = isSb ? "flex" : "none";
    document.getElementById("lblPreset").style.display = isSb ? "none" : "inline-flex";
    document.getElementById("cycPill").textContent = isSb ? "Interactive Sandbox" : `Cycle ${sim.cycle}`;

    renderMiniArr();
    const st = getProbeState();
    document.getElementById("isoPill").textContent = st.kValid ? "Operand Isolation: ACTIVE" : "Operand Isolation: MUTED (0W switching)";
    document.getElementById("peSummary").innerHTML =
      `<b>Selected: PE(${selR}, ${selC})</b><br/>` +
      `acc = <b>${st.accOut}</b> (${hex24(st.accOut)})<br/>` +
      `dir = <b>${st.dir.toString(2).padStart(4,"0")}</b> · x=${st.x} · w=${st.w}`;
    renderSchematic(st);
    renderDaddaCanvas(st);
    renderWaveCanvas();
  }

  srcMode.addEventListener("change", () => { stopPlay(); render(); });
  presetSel.addEventListener("change", () => initSim(0));
  ["sbX", "sbW", "sbAcc", "sbKv", "sbPipe"].forEach(id => document.getElementById(id).addEventListener("input", render));
  document.getElementById("sbMax").addEventListener("click", () => {
    document.getElementById("sbX").value = 255;
    document.getElementById("sbW").value = 255;
    document.getElementById("sbAcc").value = 0xfd0300;
    document.getElementById("sbKv").checked = true;
    render();
  });
  document.getElementById("btnReset").addEventListener("click", () => initSim(0));
  document.getElementById("btnStep").addEventListener("click", () => { stopPlay(); stepOnce(); render(); });
  document.getElementById("btnNextMac").addEventListener("click", () => {
    stopPlay();
    for (let i = 0; i < 4000 && !sim.isFinished(); i++) { stepOnce(); if (sim.pes[selR][selC].lastMac) break; }
    render();
  });
  document.getElementById("btnNextDrain").addEventListener("click", () => {
    stopPlay();
    for (let i = 0; i < 4000 && !sim.isFinished(); i++) { stepOnce(); if (sim.pes[selR][selC].lastDrain) break; }
    render();
  });
  btnPlay.addEventListener("click", () => {
    if (playTimer) { stopPlay(); return; }
    btnPlay.textContent = "⏸ Pause";
    playTimer = setInterval(() => {
      if (sim.isFinished()) { stopPlay(); return; }
      stepOnce(); render();
    }, 140);
  });
  document.getElementById("themeBtn").addEventListener("click", () => setTimeout(render, 20));

  initSim(params.get("cyc") || 0);
})();
