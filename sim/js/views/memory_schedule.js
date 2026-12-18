/* sim/js/views/memory_schedule.js — Visual 56-bit Row Aligner, Zero-Arbiter Dual-Port & Row-Agg Lab */
(function () {
  const { mapLane } = window.RTLEngine;
  const cfgN = document.getElementById("cfgN");
  const cfgK = document.getElementById("cfgK");
  const cfgSc = document.getElementById("cfgSc");

  let loaderTrace = [];
  let ldIdx = 0;

  function pal() {
    const cs = getComputedStyle(document.documentElement);
    const g = (v, fb) => cs.getPropertyValue(v).trim() || fb;
    return {
      bg: g("--bg", "#16120c"), card: g("--card", "#211b12"), line: g("--line", "#3f3423"),
      fg: g("--fg", "#f3e8d2"), mut: g("--mut", "#b3a184"), ac: g("--ac", "#e5ab42"),
      on: g("--on", "#6fd1a6"), onbg: g("--onbg", "#173b2e"),
      pa: g("--pa", "#38bdf8"), pabg: g("--pabg", "rgba(56,189,248,0.34)"),
      pb: g("--pb", "#fb923c"), pbbg: g("--pbbg", "rgba(251,146,60,0.36)"),
      wb: g("--wb", "#4b3511"), wf: g("--wf", "#f7cf78"),
    };
  }

  // Exact RTL simulation of input_loader ST_IMAGE byte-by-byte carry alignment
  function buildLoaderTrace(N) {
    const rowWords = Math.ceil(N / 4);
    const lastNeed = ((N - 1) & 3) + 1;
    const trace = [];
    let carry = []; // array of {r, c}
    let curRow = 0, curWord = 0;
    let pixPtr = 0;
    const maxCycles = Math.min(260, N * rowWords);

    for (let cyc = 0; cyc < maxCycles && curRow < N; cyc++) {
      const rowLast = curWord === rowWords - 1;
      const need = rowLast ? lastNeed : 4;
      const isFlush = rowLast && carry.length >= lastNeed;
      let inBytes = [];
      let comb = [];
      if (isFlush) {
        comb = carry.slice();
      } else {
        for (let b = 0; b < 4; b++) {
          if (pixPtr < N * N) {
            inBytes.push({ r: Math.floor(pixPtr / N), c: pixPtr % N });
            pixPtr++;
          } else {
            inBytes.push({ pad: true });
          }
        }
        comb = carry.concat(inBytes);
      }
      const wrBytes = [];
      for (let b = 0; b < 4; b++) {
        wrBytes.push(b < need ? comb[b] : { pad: true });
      }
      const nextCarry = comb.slice(need);
      trace.push({
        cyc, curRow, curWord, unit: curRow >> 5, rowLast, need, isFlush,
        inReady: isFlush ? 0 : 1,
        carryBefore: carry.slice(), inBytes, comb, wrBytes, nextCarry,
      });
      carry = nextCarry;
      if (rowLast) { curRow++; curWord = 0; } else curWord++;
    }
    return trace;
  }

  function renderCarry() {
    const t = loaderTrace[ldIdx] || loaderTrace[0];
    if (!t) return;
    document.getElementById("ldCycPill").textContent = `Write #${t.cyc} · Row ${t.curRow} W${t.curWord}${t.isFlush ? " · FLUSH!" : ""}`;

    const fmtB = (b, cls) => b.pad
      ? `<div class="bcell pad">0x00<br/><small>pad</small></div>`
      : `<div class="bcell ${cls}">I[${b.r},${b.c}]<br/><small>row ${b.r}</small></div>`;

    document.getElementById("carryView").innerHTML = `
      <div style="display:flex;flex-wrap:wrap;gap:8px;margin-bottom:10px;">
        <span class="pill ${t.inReady ? "" : "w"}">in_ready = ${t.inReady} ${t.isFlush ? "(PAUSED FOR 1-CYCLE FLUSH!)" : "(consuming 4B in_data)"}</span>
        <span class="pill">SRAM Dest: Unit ${t.unit} · addr = {r${t.curRow & 31}, w${t.curWord}}</span>
        <span class="pill">need_bytes = ${t.need} · bmask = ${(0xf >> (4 - t.need)).toString(2).padStart(4, "0")}</span>
      </div>

      <div class="sub-grid">
        <div class="sub-box">
          <b>1. Carry Buffer Before (${t.carryBefore.length} bytes) + Input Word (${t.isFlush ? "not consumed" : "4 bytes"})</b>
          <div class="byte-strip" style="margin-top:8px;">
            ${t.carryBefore.length ? t.carryBefore.map(b => fmtB(b, "carry")).join("") : `<div class="bcell pad">carry<br/><small>empty</small></div>`}
            <span style="font-size:16px;padding:0 4px;">+</span>
            ${t.isFlush ? `<div class="bcell pad">in_data<br/><small>STALLED</small></div>` : t.inBytes.map(b => fmtB(b, "ind")).join("")}
          </div>
        </div>

        <div class="sub-box ${t.isFlush ? "lit" : "on"}">
          <b>2. Emitted Word to image_sram (row-aligned!) &rarr; Remaining Carry (${t.nextCarry.length}B)</b>
          <div class="byte-strip" style="margin-top:8px;">
            ${t.wrBytes.map(b => fmtB(b, "wr")).join("")}
            <span style="font-size:16px;padding:0 4px;">&rarr;</span>
            ${t.nextCarry.length ? t.nextCarry.map(b => fmtB(b, "carry")).join("") : `<div class="bcell pad">carry<br/><small>empty</small></div>`}
          </div>
        </div>
      </div>
    `;
  }

  function renderArbCanvas(K, sc) {
    const cv = document.getElementById("arbCanvas");
    const ctx = cv.getContext("2d");
    const P = pal();
    const W = cv.width, H = cv.height;
    ctx.fillStyle = P.bg; ctx.fillRect(0, 0, W, H);

    const Lr = sc + K - 1;
    const L = Math.ceil(Lr / 4) * 4;
    const nCyc = 24;
    document.getElementById("arbPill").textContent = `Lr=${Lr} -> L=${L} (multiple of 4), gap=${L - K} · Guaranteed <= 1 Port A & <= 1 Port B / cycle!`;

    const lx = 105, ty = 26, cw = (W - lx - 14) / nCyc, rh = 23;
    ctx.font = "600 10px ui-monospace, monospace";

    // Cycle headers
    for (let t = 0; t < nCyc; t++) {
      ctx.fillStyle = P.mut; ctx.textAlign = "center";
      ctx.fillText("t" + t, lx + t * cw + cw / 2, 16);
    }

    for (let r = 0; r < 8; r++) {
      const y = ty + r * rh;
      ctx.fillStyle = r < 4 ? P.pa : P.pb;
      ctx.textAlign = "left";
      ctx.fillText(`Lane ${r} (${r < 4 ? "Pt A" : "Pt B"})`, 10, y + 15);

      for (let t = 0; t < nCyc; t++) {
        const x = lx + t * cw;
        const n = t - r;
        let fill = P.card, stroke = P.line, txt = "", tcol = P.mut;
        if (n >= 0 && n < K * L) {
          const i = Math.floor(n / L);
          const q = n % L;
          if (q < Lr) {
            if (q % 4 === 0) {
              fill = r < 4 ? P.pabg : P.pbbg;
              stroke = r < 4 ? P.pa : P.pb;
              txt = `W${q >> 2}`;
              tcol = P.fg;
            } else {
              fill = P.bg;
              txt = `·`;
            }
          } else {
            txt = "g";
          }
        }
        ctx.fillStyle = fill; ctx.fillRect(x + 1, y + 1, cw - 2, rh - 2);
        ctx.strokeStyle = stroke; ctx.strokeRect(x + 1, y + 1, cw - 2, rh - 2);
        if (txt) {
          ctx.fillStyle = tcol; ctx.textAlign = "center";
          ctx.fillText(txt, x + cw / 2, y + 15);
        }
      }
    }
    // Divider between Port A (0..3) and Port B (4..7)
    ctx.strokeStyle = P.ac; ctx.lineWidth = 2;
    ctx.beginPath(); ctx.moveTo(8, ty + 4 * rh); ctx.lineTo(W - 8, ty + 4 * rh); ctx.stroke();
    ctx.lineWidth = 1;
  }

  function renderAggCanvas(N, K) {
    const cv = document.getElementById("aggCanvas");
    const ctx = cv.getContext("2d");
    const P = pal();
    const W = cv.width, H = cv.height;
    ctx.fillStyle = P.bg; ctx.fillRect(0, 0, W, H);

    const S = Math.max(1, N - K + 1);
    const nb = Math.ceil(S / 8);
    const nbM1 = nb - 1;
    const lastSz = S - 8 * nbM1;
    const aggAble = lastSz <= 4 && nbM1 > 0;
    const aggMax = lastSz === 1 ? 8 : (lastSz === 2 ? 4 : (lastSz <= 4 ? 2 : 1));
    const normPasses = nb;
    const aggPasses = aggAble ? Math.ceil(nbM1 / aggMax) + 1 : nb;
    const saved = normPasses - aggPasses;

    document.getElementById("aggSavePill").textContent = aggAble
      ? `S=${S}, last_sz=${lastSz} -> Packs ${Math.min(nbM1, aggMax)} tiles/pass! Bottom passes: ${normPasses} -> ${aggPasses} (saves ${saved} passes!)`
      : `S=${S}, last_sz=${lastSz} -> No bottom aggregation needed (${nb} bottom passes)`;

    const cols = [P.pa, P.on, P.pb, P.ac, "#c084fc", "#f472b6", "#2dd4bf", "#facc15"];

    // Left: Bottom Output Block Row (2D tiles)
    ctx.fillStyle = P.fg; ctx.font = "700 12px system-ui, sans-serif"; ctx.textAlign = "left";
    ctx.fillText(`Bottom Output Row (R0=${nbM1 * 8}, height=${lastSz}, ${nb} tiles):`, 16, 22);

    const cnt = aggAble ? Math.min(nbM1, aggMax) : 1;
    for (let bc = 0; bc < nb; bc++) {
      const tx = 16 + bc * 62;
      const isCorner = bc === nbM1;
      const inFirstAgg = aggAble && bc < cnt;
      const th = Math.max(20, lastSz * 16);
      ctx.fillStyle = isCorner ? P.card : (inFirstAgg ? cols[bc % cols.length] + "33" : P.card);
      ctx.strokeStyle = isCorner ? P.mut : (inFirstAgg ? cols[bc % cols.length] : P.line);
      ctx.lineWidth = inFirstAgg ? 2 : 1;
      ctx.fillRect(tx, 38, 56, th);
      ctx.strokeRect(tx, 38, 56, th);
      ctx.fillStyle = P.fg; ctx.font = "600 10px ui-monospace, monospace"; ctx.textAlign = "center";
      ctx.fillText(`bc=${bc}`, tx + 28, 38 + th / 2 - 2);
      ctx.fillStyle = P.mut;
      ctx.fillText(isCorner ? `corner` : `${lastSz}×8`, tx + 28, 38 + th / 2 + 10);
    }

    // Right: 8 PE Rows mapped via map_lane(lane, agg_h)
    const rx = 560;
    ctx.fillStyle = P.fg; ctx.font = "700 12px system-ui, sans-serif"; ctx.textAlign = "left";
    ctx.fillText(`8 PE Rows in First Bottom Pass (agg_h = ${aggAble ? lastSz : 0}):`, rx, 22);

    const activeRows = aggAble ? cnt * lastSz : lastSz;
    for (let lane = 0; lane < 8; lane++) {
      const ly = 36 + lane * 24;
      const m = mapLane(lane, aggAble ? lastSz : 0);
      const act = lane < activeRows;
      const cCol = act ? cols[m.grp % cols.length] : P.line;
      ctx.fillStyle = act ? cCol + "28" : P.card;
      ctx.strokeStyle = cCol;
      ctx.lineWidth = act ? 1.6 : 1;
      ctx.fillRect(rx, ly, 400, 20);
      ctx.strokeRect(rx, ly, 400, 20);
      ctx.fillStyle = act ? P.fg : P.mut;
      ctx.font = "600 10.5px ui-monospace, monospace";
      ctx.textAlign = "left";
      ctx.fillText(
        act
          ? `PE Row ${lane} <- Tile bc=+${m.grp} (sub_row=${m.sub}) · word = C0/4 + ${2 * m.grp} + q/4`
          : `PE Row ${lane} <- IDLE (ICG clock-gated off)`,
        rx + 8, ly + 14
      );
    }
  }

  function rebuildAll() {
    const N = Math.max(16, Math.min(64, +cfgN.value || 19));
    const K = Math.max(2, Math.min(Math.min(16, N), +cfgK.value || 3));
    const sc = Math.max(1, Math.min(8, +cfgSc.value || 8));
    cfgN.value = N; cfgK.value = K; cfgSc.value = sc;
    const S = N - K + 1;
    document.getElementById("hdrPill").textContent = `N=${N} · K=${K} · S=${S} · N%4=${N % 4} · last_sz=${((S - 1) & 7) + 1}`;
    loaderTrace = buildLoaderTrace(N);
    ldIdx = 0;
    renderCarry();
    renderArbCanvas(K, sc);
    renderAggCanvas(N, K);
  }

  [cfgN, cfgK, cfgSc].forEach(el => el.addEventListener("change", rebuildAll));
  document.getElementById("qN19").onclick = () => { cfgN.value = 19; cfgK.value = 3; cfgSc.value = 8; rebuildAll(); };
  document.getElementById("qN64K16").onclick = () => { cfgN.value = 64; cfgK.value = 16; cfgSc.value = 8; rebuildAll(); };
  document.getElementById("qN40K7").onclick = () => { cfgN.value = 40; cfgK.value = 7; cfgSc.value = 8; rebuildAll(); };
  document.getElementById("qN18K3").onclick = () => { cfgN.value = 18; cfgK.value = 3; cfgSc.value = 8; rebuildAll(); };

  document.getElementById("ldPrev").onclick = () => { if (ldIdx > 0) { ldIdx--; renderCarry(); } };
  document.getElementById("ldNext").onclick = () => { if (ldIdx < loaderTrace.length - 1) { ldIdx++; renderCarry(); } };
  document.getElementById("ldFlush").onclick = () => {
    const f = loaderTrace.findIndex((t, i) => i > ldIdx && t.isFlush);
    const any = f >= 0 ? f : loaderTrace.findIndex(t => t.isFlush);
    if (any >= 0) { ldIdx = any; renderCarry(); }
  };
  document.getElementById("themeBtn").addEventListener("click", () => setTimeout(() => {
    renderArbCanvas(+cfgK.value, +cfgSc.value);
    renderAggCanvas(+cfgN.value, +cfgK.value);
  }, 20));

  rebuildAll();
})();
