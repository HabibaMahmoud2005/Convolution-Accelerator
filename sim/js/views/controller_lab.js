/* sim/js/views/controller_lab.js — Interactive GAP_END Collision Proof & Base vs. Overlapped Gantt */
(function () {
  const { ConvAccelSim, GATE_SEEDS } = window.RTLEngine;
  const { makeJob } = window.SimPresets;

  const gapRange = document.getElementById("gapRange");
  const tRange = document.getElementById("tRange");
  const btnPlayGap = document.getElementById("btnPlayGap");
  let animTimer = null;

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

  // ---- Part 1: Exact PE(r,c) Drain vs. Next-Pass First-Weight Collision Math ----
  // Pass p end packet leaves col 0 at cycle E (t = 0):
  //   End packet reaches PE(r, c) at t_end(r, c) = r + 2*c
  //   Director loads seed(c) + r, drains when director == 15 -> t_drain(r, c) = (r + 2*c) + (15 - (seed(c) + r)) = 15 + 2*c - seed(c)
  //   (Notice cols 0..3: seed=1,3,5,7 -> t_drain = 14 for ALL rows! Wait: with registered bus_in->director:
  //    at cycle E+r+2c PE sees end, loads dir=seed+r; after (15 - seed - r) cycles, at E + 15 + 2c - seed, director==15 -> drain_now!
  //    Wait: in PE(0,0), seed=1 -> drain_now at E + 14? Let's match exact controller/pe formula:
  //    End packet on w_in[0] at E -> PE(0,0) samples it at E+1 edge (loads dir=1) -> dir hits 15 at E+15 -> drains at E+15!
  //    In general: PE(r,c) loads dir=seed(c)+r on edge E + 1 + r + 2*c; drains on edge E + 16 + 2*c - seed(c)!
  //    New pass starts at start' = E + GAP_END + 2 -> first weight on w_in[0] at start' + 4 -> sampled by PE(r,c) at start' + 4 + r + 2*c!)
  function evalGap(gapEnd) {
    const startPrime = gapEnd + 2; // registered start_pass after since_end >= GAP_END
    let totalClashes = 0;
    let minMargin = 99;
    const map = [];
    for (let r = 0; r < 8; r++) {
      const row = [];
      for (let c = 0; c < 8; c++) {
        const seed = GATE_SEEDS[c];
        const tEnd = 1 + r + 2 * c;           // Pass p end packet sampled
        const tDrain = 16 + 2 * c - seed;     // Pass p drain_now edge (cols 0..3: E+15; cols 4..7: E+23!)
        const tNew = startPrime + 4 + r + 2 * c; // Pass p+1 first weight sampled
        const margin = tNew - tDrain;
        if (margin < minMargin) minMargin = margin;
        if (margin <= 0) totalClashes++;
        row.push({ tEnd, tDrain, tNew, margin });
      }
      map.push(row);
    }
    return { startPrime, totalClashes, minMargin, map };
  }

  function renderGapLab() {
    const gapEnd = +gapRange.value;
    const t = +tRange.value;
    document.getElementById("gapVal").textContent = gapEnd;
    document.getElementById("tVal").textContent = `E + ${t}`;

    const info = evalGap(gapEnd);
    const sp = document.getElementById("safePill");
    if (info.totalClashes === 0) {
      sp.textContent = `GAP_END = ${gapEnd} · SAFE (min margin +${info.minMargin} cyc)`;
      sp.style.borderColor = "var(--on)";
    } else {
      sp.textContent = `GAP_END = ${gapEnd} · CLASH! (${info.totalClashes} PEs collide, min margin ${info.minMargin})`;
      sp.style.borderColor = "var(--vis)";
    }
    document.getElementById("clashSummary").textContent =
      `start' = E+${info.startPrime} · Colliding PEs: ${info.totalClashes}/64 · Min Margin: ${info.minMargin >= 0 ? "+" : ""}${info.minMargin} cyc`;

    let html = "";
    for (let r = 0; r < 8; r++) {
      for (let c = 0; c < 8; c++) {
        const pe = info.map[r][c];
        let cls = "gpe";
        let lbl = "idle";
        const newArrived = t >= pe.tNew;
        const oldStillHolding = t >= pe.tEnd && t <= pe.tDrain;
        if (pe.margin <= 0 && t >= pe.tNew && t <= pe.tDrain) {
          cls += " clash"; lbl = "CLASH!";
        } else if (t === pe.tDrain) {
          cls += " drain"; lbl = "DRAIN";
        } else if (newArrived) {
          cls += pe.margin <= 0 ? " clash" : " neww";
          lbl = pe.margin <= 0 ? "MIXED!" : (t === pe.tNew ? "NEW W0" : "Pass p+1");
        } else if (oldStillHolding) {
          cls += " hold"; lbl = `dir..${pe.tDrain - t}`;
        }
        html += `<div class="${cls}" title="PE(${r},${c}): drain @ E+${pe.tDrain}, new W0 @ E+${pe.tNew}, margin=${pe.margin}">
          <div style="opacity:0.7">(${r},${c})</div>
          <div><b>${lbl}</b></div>
          <div style="font-size:9px;opacity:0.75">D:${pe.tDrain} N:${pe.tNew}</div>
        </div>`;
      }
    }
    document.getElementById("gapGrid").innerHTML = html;
  }

  // ---- Part 2: Exact 1:1 Base vs. Overlapped Batch Gantt ----
  function runBatchCompare(jobs, title) {
    const simBase = new ConvAccelSim(jobs, { overlapped: false });
    const resBase = simBase.runUntilDone(60000);
    const simOvl = new ConvAccelSim(jobs, { overlapped: true });
    const resOvl = simOvl.runUntilDone(60000);

    const saved = resBase.batchCycles - resOvl.batchCycles;
    const pct = ((saved / Math.max(1, resBase.batchCycles)) * 100).toFixed(1);

    document.getElementById("ganttMetrics").innerHTML = `
      <div class="mt"><span>Base Batch Total (ready only when idle)</span><b>${resBase.batchCycles.toLocaleString()} cyc</b><small>Jobs: [${resBase.jobCycles.join(", ")}]</small></div>
      <div class="mt good"><span>Overlapped Batch Total (+define+OVERLAPPED)</span><b>${resOvl.batchCycles.toLocaleString()} cyc</b><small>Gold mismatches: ${resOvl.mismatches}</small></div>
      <div class="mt good"><span>Batch Cycles Saved</span><b>−${saved.toLocaleString()} cyc (${pct}%)</b><small>${title}</small></div>
    `;

    // Draw aligned Gantt canvas
    const cv = document.getElementById("ganttCanvas");
    const ctx = cv.getContext("2d");
    const P = pal();
    const W = cv.width, H = cv.height;
    ctx.fillStyle = P.bg; ctx.fillRect(0, 0, W, H);

    const maxC = Math.max(resBase.batchCycles, resOvl.batchCycles, 1);
    const lx = 125, bw = W - lx - 30;
    const xOf = cyc => lx + (cyc / maxC) * bw;
    const jobCols = [P.pa, P.on, P.pb, P.ac];

    // Section labels
    ctx.font = "700 11px ui-monospace, monospace"; ctx.textAlign = "left";
    ctx.fillStyle = P.fg; ctx.fillText("BASE BUILD", 12, 36);
    ctx.fillStyle = P.mut; ctx.font = "500 9.5px ui-monospace, monospace"; ctx.fillText("(ready in IDLE)", 12, 50);

    ctx.font = "700 11px ui-monospace, monospace";
    ctx.fillStyle = P.ac; ctx.fillText("OVERLAPPED", 12, 138);
    ctx.fillStyle = P.mut; ctx.font = "500 9.5px ui-monospace, monospace"; ctx.fillText("(+OVERLAPPED)", 12, 152);

    // Draw Base job bars (sequential)
    const baseAcc0 = simBase.tbAcceptCycles[0];
    simBase.jobs.forEach((j, idx) => {
      const a = simBase.tbAcceptCycles[idx] - baseAcc0;
      const d = simBase.tbDoneCycles[idx] - baseAcc0;
      const y = 20 + idx * 26;
      const x1 = xOf(a), x2 = xOf(d);
      ctx.fillStyle = jobCols[idx % 4] + "40";
      ctx.strokeStyle = jobCols[idx % 4];
      ctx.lineWidth = 1.6;
      ctx.fillRect(x1, y, Math.max(4, x2 - x1), 20);
      ctx.strokeRect(x1, y, Math.max(4, x2 - x1), 20);
      ctx.fillStyle = P.fg; ctx.font = "600 10px ui-monospace, monospace"; ctx.textAlign = "left";
      ctx.fillText(`J${idx} (${j.N}×${j.N} K=${j.K}): ${d - a} cyc`, x1 + 5, y + 14);
    });

    // Divider
    ctx.strokeStyle = P.line; ctx.lineWidth = 1;
    ctx.beginPath(); ctx.moveTo(10, 110); ctx.lineTo(W - 10, 110); ctx.stroke();

    // Draw Overlapped job bars (overlapping!)
    const ovlAcc0 = simOvl.tbAcceptCycles[0];
    simOvl.jobs.forEach((j, idx) => {
      const a = simOvl.tbAcceptCycles[idx] - ovlAcc0;
      const d = simOvl.tbDoneCycles[idx] - ovlAcc0;
      const y = 122 + idx * 26;
      const x1 = xOf(a), x2 = xOf(d);
      ctx.fillStyle = jobCols[idx % 4] + "48";
      ctx.strokeStyle = jobCols[idx % 4];
      ctx.lineWidth = 1.8;
      ctx.fillRect(x1, y, Math.max(4, x2 - x1), 20);
      ctx.strokeRect(x1, y, Math.max(4, x2 - x1), 20);
      ctx.fillStyle = P.fg; ctx.font = "600 10px ui-monospace, monospace"; ctx.textAlign = "left";
      ctx.fillText(`J${idx} (acc@${a} -> done@${d})`, x1 + 5, y + 14);
    });

    // Draw golden "CYCLES SAVED" bracket
    const xOvlEnd = xOf(resOvl.batchCycles);
    const xBaseEnd = xOf(resBase.batchCycles);
    if (xBaseEnd > xOvlEnd + 4) {
      ctx.fillStyle = P.wb;
      ctx.fillRect(xOvlEnd, 206, xBaseEnd - xOvlEnd, 28);
      ctx.strokeStyle = P.ac; ctx.lineWidth = 2;
      ctx.strokeRect(xOvlEnd, 206, xBaseEnd - xOvlEnd, 28);
      ctx.fillStyle = P.wf; ctx.font = "700 10.5px ui-monospace, monospace"; ctx.textAlign = "center";
      ctx.fillText(`SAVED ${saved} cyc (${pct}%)`, (xOvlEnd + xBaseEnd) / 2, 224);
    }
  }

  let curBatchJobs = [makeJob(16, 2, 176, 16, "random", 41), makeJob(20, 4, 139, 18, "random", 42), makeJob(16, 3, 1, 0, "small", 43)];
  let curBatchTitle = "3-Job Mix (16 -> 20 -> 16)";

  gapRange.addEventListener("input", renderGapLab);
  tRange.addEventListener("input", renderGapLab);
  document.getElementById("btnGap9").onclick = () => { gapRange.value = 9; tRange.value = 23; renderGapLab(); };
  document.getElementById("btnGap10").onclick = () => { gapRange.value = 10; tRange.value = 23; renderGapLab(); };
  btnPlayGap.onclick = () => {
    if (animTimer) { clearInterval(animTimer); animTimer = null; btnPlayGap.textContent = "▶ Animate Wave"; return; }
    btnPlayGap.textContent = "⏸ Pause";
    animTimer = setInterval(() => {
      tRange.value = (+tRange.value + 1) % 37;
      renderGapLab();
    }, 220);
  };

  document.getElementById("bMix3").onclick = () => {
    curBatchJobs = [makeJob(16, 2, 176, 16, "random", 41), makeJob(20, 4, 139, 18, "random", 42), makeJob(16, 3, 1, 0, "small", 43)];
    curBatchTitle = "3-Job Mix (16 -> 20 -> 16)";
    runBatchCompare(curBatchJobs, curBatchTitle);
  };
  document.getElementById("bTwoSmall").onclick = () => {
    curBatchJobs = [makeJob(16, 3, 1, 0, "small", 11), makeJob(20, 4, 139, 18, "random", 22)];
    curBatchTitle = "2-Job Small (Unit 0/1 Ping-Pong)";
    runBatchCompare(curBatchJobs, curBatchTitle);
  };
  document.getElementById("bTwoBig").onclick = () => {
    curBatchJobs = [makeJob(36, 3, 77, 10, "random", 31), makeJob(36, 5, 99, 12, "random", 32)];
    curBatchTitle = "2-Job Large (N=36 -> Unit 0 Reuse + allow_second_unit)";
    runBatchCompare(curBatchJobs, curBatchTitle);
  };

  document.getElementById("themeBtn").addEventListener("click", () => setTimeout(() => {
    renderGapLab();
    runBatchCompare(curBatchJobs, curBatchTitle);
  }, 20));

  renderGapLab();
  runBatchCompare(curBatchJobs, curBatchTitle);
})();
