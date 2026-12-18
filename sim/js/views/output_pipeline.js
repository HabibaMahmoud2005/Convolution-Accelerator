/* sim/js/views/output_pipeline.js — 33-Bit Quantization Bit-Proof, Ping-Pong Canvas & Live Backpressure FIFO */
(function () {
  const { ConvAccelSim } = window.RTLEngine;
  const { PRESETS } = window.SimPresets;

  const inAcc = document.getElementById("inAcc");
  const inM = document.getElementById("inM");
  const inS = document.getElementById("inS");
  const presetSel = document.getElementById("presetSel");
  const stallToggle = document.getElementById("stallToggle");
  const btnPlay = document.getElementById("btnPlay");

  Object.entries(PRESETS).forEach(([k, v]) => {
    const o = document.createElement("option"); o.value = k; o.textContent = v.label; presetSel.appendChild(o);
  });
  presetSel.value = "p2_agg";

  let sim = null;
  let playTimer = null;

  function pal() {
    const cs = getComputedStyle(document.documentElement);
    const g = (v, fb) => cs.getPropertyValue(v).trim() || fb;
    return {
      bg: g("--bg", "#16120c"), card: g("--card", "#211b12"), line: g("--line", "#3f3423"),
      fg: g("--fg", "#f3e8d2"), mut: g("--mut", "#b3a184"), ac: g("--ac", "#e5ab42"),
      on: g("--on", "#6fd1a6"), onbg: g("--onbg", "#173b2e"),
      pa: g("--pa", "#38bdf8"), pb: g("--pb", "#fb923c"), wb: g("--wb", "#4b3511"), wf: g("--wf", "#f7cf78"),
      vis: g("--vis", "#dc2626"),
    };
  }

  // ---- Part 1: 33-bit Quantization Bit Visualizer ----
  function renderBitProof() {
    const acc = BigInt(Math.max(0, Math.min(16646400, +inAcc.value || 0)));
    const M = BigInt(Math.max(1, Math.min(255, +inM.value || 1)));
    const s = Math.max(0, Math.min(31, +inS.value || 0));
    const bias = s === 0 ? 0n : (1n << BigInt(s - 1));
    const prod = acc * M;
    const sum33 = prod + bias;
    const bit32 = Number((sum33 >> 32n) & 1n);
    const shifted = sum33 >> BigInt(s);
    const sat = shifted > 255n;
    const outPix = sat ? 255 : Number(shifted);
    const exactFloat = Number(prod) / Math.pow(2, s);
    const buggy32 = Number(((sum33 & 0xffffffffn) >> BigInt(s)) > 255n ? 255n : ((sum33 & 0xffffffffn) >> BigInt(s)));

    document.getElementById("quantResPill").textContent =
      `Exact: ${exactFloat.toFixed(4)} -> Output Pixel = ${outPix}${sat ? " (CLAMPED 255)" : ""}${bit32 ? " · BIT[32]=1!" : ""}`;

    let bitsHtml = "";
    for (let b = 32; b >= 0; b--) {
      const val = Number((sum33 >> BigInt(b)) & 1n);
      let cls = "bit-cell";
      if (b === 32 && val) cls += " b32";
      else if (b < s) cls += " drop";
      else if (b >= s + 8) cls += val ? " sat" : " drop";
      else cls += " kept";
      bitsHtml += `<div class="${cls}" title="bit ${b}${b < s ? ' (shifted out)' : (b >= s+8 ? ' (saturation OR-tree)' : ' (kept 8-bit pixel)')}"><small style="display:block;font-size:8px;opacity:0.7">${b}</small>${val}</div>`;
    }

    document.getElementById("bitProof").innerHTML = `
      <div class="sub-grid">
        <div class="sub-box">
          <b>Stage 1 (dadda_mul_24x8):</b> prod_r = <code>${acc} × ${M} = ${prod} (0x${prod.toString(16).toUpperCase().padStart(8,"0")})</code><br/>
          <b>Precomputed job_bias (controller):</b> <code>${s === 0 ? "0" : `2^${s-1} = ${bias} (0x${bias.toString(16).toUpperCase()})`}</code>
        </div>
        <div class="sub-box ${bit32 ? "lit" : "on"}">
          <b>Stage 2 (kogge_stone_32 + cout):</b> s1_scaled [32:0] = <code>0x${sum33.toString(16).toUpperCase().padStart(9,"0")}</code> (<b>cout = ${bit32}</b>)<br/>
          ${bit32 ? `<b>PROOF:</b> Dropping bit[32] would wrongly give <b>${buggy32}</b> instead of <b>${outPix}</b>!` : `<b>Shifter:</b> >> ${s} = ${shifted} &rarr; clamp[255] = <b>${outPix}</b>`}
        </div>
      </div>
      <div class="mut" style="font-size:11px;margin-top:4px;">
        33-Bit <code>s1_scaled[32:0]</code>: <span style="color:var(--wf)">Gold = bit[32] carry-out</span> · <span style="color:var(--on)">Green = kept pixel [s+7:s]</span> · <span style="color:var(--vis)">Red = saturation bits &ge; 256</span> · Faded = shifted out
      </div>
      <div class="bit-strip">${bitsHtml}</div>
    `;
  }

  // ---- Part 2: Live Ping-Pong SRAM & Backpressure FIFO ----
  function stopPlay() {
    if (playTimer) { clearInterval(playTimer); playTimer = null; }
    btnPlay.textContent = "▶ Play";
  }

  function initSim() {
    stopPlay();
    sim = new ConvAccelSim(PRESETS[presetSel.value].jobs, { overlapped: false, stallOutPct: stallToggle.checked ? 100 : 0 });
    renderLive();
  }

  function stepLive() {
    sim.stallOutPct = stallToggle.checked ? 100 : 0;
    sim.step();
  }

  function renderLive() {
    const P = pal();
    const c = sim.ctrl, os = sim.os, sa = sim.telemetry.sramAct;
    document.getElementById("cycPill").textContent = `Cycle ${sim.cycle}`;
    document.getElementById("ppStatePill").textContent = `wr_half=${c.wbr & 1} · rd_half=${(os.rd_row >> 3) & 1} · freed=${c.freed}`;

    // Draw 16x16 Output SRAM Canvas
    const cv = document.getElementById("osramCanvas");
    const ctx = cv.getContext("2d");
    const W = cv.width, H = cv.height;
    ctx.fillStyle = P.bg; ctx.fillRect(0, 0, W, H);
    const lx = 34, ty = 8, cw = (W - lx - 10) / 16, ch = (H - 16) / 16;

    for (let r = 0; r < 16; r++) {
      ctx.fillStyle = r < 8 ? P.pa : P.pb;
      ctx.font = "600 9px ui-monospace, monospace";
      ctx.textAlign = "right";
      ctx.fillText("r" + r, lx - 5, ty + r * ch + ch * 0.72);
      for (let w = 0; w < 16; w++) {
        const val = sim.osram[r * 16 + w];
        const isWr = sa.oW && r === (((c.wbr & 1) << 3) | ((~c.pv) & 7));
        const isRd = sa.oR && r === os.rd_row && w === os.rd_word;
        ctx.fillStyle = isRd ? P.pb : (isWr ? P.on : (val !== 0 ? P.wb : P.card));
        ctx.fillRect(lx + w * cw + 1, ty + r * ch + 1, cw - 2, ch - 2);
        ctx.strokeStyle = isRd ? "#fff" : P.line;
        ctx.strokeRect(lx + w * cw + 1, ty + r * ch + 1, cw - 2, ch - 2);
      }
    }
    // Red divider between Half 0 and Half 1
    ctx.strokeStyle = P.vis; ctx.lineWidth = 2;
    ctx.beginPath(); ctx.moveTo(4, ty + 8 * ch); ctx.lineTo(W - 4, ty + 8 * ch); ctx.stroke();

    // Credit & FIFO view
    const inFlight = os.count + os.st1_v + os.rd_en;
    const creditOk = inFlight <= 3;
    document.getElementById("creditPill").textContent = `credit: ${os.count}+${os.st1_v}+${os.rd_en}=${inFlight} (${creditOk ? "<= 3 OK" : "HALTED!"})`;

    document.getElementById("streamerSvg").innerHTML = `
      <svg viewBox="0 0 460 76" style="width:100%;height:auto;display:block;border-radius:8px;background:${P.bg};border:1px solid ${P.line};">
        <rect x="8" y="14" width="96" height="48" rx="6" fill="${os.rd_en ? P.pabg : P.card}" stroke="${os.rd_en ? P.pa : P.line}"/>
        <text x="56" y="34" fill="${P.fg}" font-size="10" font-weight="700" text-anchor="middle">st0: rd_en=${os.rd_en}</text>
        <text x="56" y="50" fill="${P.mut}" font-size="9.5" text-anchor="middle">r${os.rd_row} w${os.rd_word}</text>

        <rect x="122" y="14" width="96" height="48" rx="6" fill="${os.st1_v ? P.wb : P.card}" stroke="${os.st1_v ? P.ac : P.line}"/>
        <text x="170" y="34" fill="${P.fg}" font-size="10" font-weight="700" text-anchor="middle">st1_v=${os.st1_v}</text>
        <text x="170" y="50" fill="${P.mut}" font-size="9.5" text-anchor="middle">vb=${os.st1_vb}B</text>

        <rect x="236" y="14" width="100" height="48" rx="6" fill="${P.card}" stroke="${P.pb}"/>
        <text x="286" y="34" fill="${P.fg}" font-size="10" font-weight="700" text-anchor="middle">Carry (${os.carry_len}B)</text>
        <text x="286" y="50" fill="${P.ac}" font-size="9.5" text-anchor="middle">0x${os.carry_data.toString(16).toUpperCase().padStart(6,"0")}</text>

        <rect x="354" y="14" width="98" height="48" rx="6" fill="${stallToggle.checked ? P.vis + '33' : (os.count ? P.onbg : P.card)}" stroke="${stallToggle.checked ? P.vis : (os.count ? P.on : P.line)}"/>
        <text x="403" y="34" fill="${P.fg}" font-size="10" font-weight="700" text-anchor="middle">out_valid=${os.count > 0 ? 1 : 0}</text>
        <text x="403" y="50" fill="${stallToggle.checked ? P.vis : P.on}" font-size="9.5" font-weight="700" text-anchor="middle">out_ready=${stallToggle.checked ? 0 : 1}</text>
      </svg>`;

    let fh = "";
    for (let i = 0; i < 4; i++) {
      const idx = (os.rd_ptr + i) & 3;
      const used = i < os.count;
      fh += `<div class="fslot ${used ? "used" : ""}"><b>${i === 0 ? "HEAD [0]" : `Slot [${i}]`}</b><br/>${used ? "0x" + os.fifo[idx].data.toString(16).toUpperCase().padStart(8, "0") : "empty"}${used && os.fifo[idx].last ? " (LAST)" : ""}</div>`;
    }
    document.getElementById("fifoSlots").innerHTML = fh;

    const sent = sim.tbOutWords.reduce((a, b) => a + b.length, 0);
    const exp = sim.jobs.reduce((a, j) => a + j.gold.outWords.length, 0);
    document.getElementById("backpressureInfo").innerHTML =
      `<b>Streamed:</b> ${sent} / ${exp} words (mismatches: <b>${sim.tbMismatches}</b>) · <b>pend blocks:</b> ${os.pend}<br/>` +
      (stallToggle.checked
        ? `<span style="color:var(--wf)"><b>BACKPRESSURE ACTIVE:</b> Toggle Play or Step +1 — watch FIFO fill to 4/4, credit drop to 0, and SRAM reads pause cleanly with ZERO dropped pixels!</span>`
        : `Toggle <b>FORCE out_ready = 0</b> above while playing to watch credit-based backpressure in action.`);
  }

  [inAcc, inM, inS].forEach(el => el.addEventListener("input", renderBitProof));
  document.getElementById("qExtreme").onclick = () => { inAcc.value = 16646400; inM.value = 255; inS.value = 31; renderBitProof(); };
  document.getElementById("qHalf").onclick    = () => { inAcc.value = 6;        inM.value = 3;   inS.value = 2;  renderBitProof(); };
  document.getElementById("qClamp").onclick   = () => { inAcc.value = 4000;     inM.value = 77;  inS.value = 9;  renderBitProof(); };

  presetSel.addEventListener("change", initSim);
  stallToggle.addEventListener("change", renderLive);
  document.getElementById("btnReset").onclick = initSim;
  document.getElementById("btnStep").onclick = () => { stopPlay(); stepLive(); renderLive(); };
  document.getElementById("btnJumpOut").onclick = () => {
    stopPlay();
    for (let i = 0; i < 4000 && !sim.isFinished(); i++) { stepLive(); if (sim.os.pend > 0 || sim.os.count > 0) break; }
    renderLive();
  };
  btnPlay.onclick = () => {
    if (playTimer) { stopPlay(); return; }
    btnPlay.textContent = "⏸ Pause";
    playTimer = setInterval(() => {
      if (sim.isFinished()) { stopPlay(); return; }
      stepLive(); renderLive();
    }, 140);
  };
  document.getElementById("themeBtn").addEventListener("click", () => setTimeout(renderLive, 20));

  renderBitProof();
  initSim();
})();
