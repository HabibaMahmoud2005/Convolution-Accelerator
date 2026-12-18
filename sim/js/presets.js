/* sim/js/presets.js — Deterministic Test Presets & .in File Parser */
(function (root) {
  function genData(len, mode, seed) {
    let s = (seed || 1) >>> 0;
    const out = new Uint8Array(len);
    for (let i = 0; i < len; i++) {
      if (mode === "ones") out[i] = 1;
      else if (mode === "max") out[i] = 255;
      else if (mode === "ramp") out[i] = (i + 1) & 0xff;
      else if (mode === "small") { s = (s * 1664525 + 1013904223) >>> 0; out[i] = (s >>> 24) & 7; }
      else { s = (s * 1664525 + 1013904223) >>> 0; out[i] = (s >>> 24) & 0xff; }
    }
    return out;
  }

  function makeJob(N, K, M, s, mode = "random", seed = 42) {
    return {
      N, K, M, s,
      kernel: genData(K * K, mode, seed),
      image: genData(N * N, mode, seed + 17),
    };
  }

  const PRESETS = {
    p1: {
      label: "p1 — Single Small (N=16, K=3)",
      desc: "Fast 14x14 output (2x2 tiles, M=1, s=0) — ideal for watching single-pass wave & drain.",
      jobs: [makeJob(16, 3, 1, 0, "small", 11)],
    },
    p2_agg: {
      label: "Row-Agg Showcase (N=20, K=4, S=17)",
      desc: "S=17 -> last_sz=1! Bottom row packs 2 full-width tiles into 1 aggregated pass.",
      jobs: [makeJob(20, 4, 139, 18, "random", 22)],
    },
    early_ph3: {
      label: "Early Phase 3 (N=36, K=3)",
      desc: "N > 32 -> Unit 0 starts computing tiles while input_loader fills Unit 1 concurrently.",
      jobs: [makeJob(36, 3, 77, 10, "random", 33)],
    },
    multi_ovl: {
      label: "Multi-Job Batch (p4-style: 3 Jobs)",
      desc: "Toggle Base vs. Overlapped to compare batch cycles and watch pend_* preloading live!",
      jobs: [
        makeJob(16, 2, 176, 16, "random", 41),
        makeJob(20, 4, 139, 18, "random", 42),
        makeJob(16, 3, 1, 0, "small", 43),
      ],
    },
    s31_edge: {
      label: "33-Bit Extreme (N=16, K=16, M=255, s=31)",
      desc: "Max acc=0xFE0100, acc*M+2^30 = 0x1_3D02FE00 (33 bits) -> shifts to 2!",
      jobs: [makeJob(16, 16, 255, 31, "max", 55)],
    },
  };

  function parseInFile(text) {
    const tokens = text.trim().split(/\s+/);
    let idx = 0;
    let njobs = 0;
    while (idx < tokens.length) {
      const k = tokens[idx++];
      if (k === "stall_in" || k === "stall_out" || k === "seed") idx += 2;
      else if (k === "start_delay") idx += 1;
      else if (k === "jobs") { njobs = parseInt(tokens[idx++], 10); break; }
    }
    const jobs = [];
    for (let j = 0; j < njobs; j++) {
      if (tokens[idx] === "job") idx++;
      const N = parseInt(tokens[idx++], 10);
      const K = parseInt(tokens[idx++], 10);
      const M = parseInt(tokens[idx++], 10);
      const s = parseInt(tokens[idx++], 10);
      const kw = Math.ceil((K * K) / 4);
      const iw = Math.ceil((N * N) / 4);
      const kernel = new Uint8Array(K * K);
      const image = new Uint8Array(N * N);
      for (let w = 0; w < kw; w++) {
        const val = parseInt(tokens[idx++], 16) >>> 0;
        for (let b = 0; b < 4; b++) if (w * 4 + b < K * K) kernel[w * 4 + b] = (val >>> (8 * b)) & 0xff;
      }
      for (let w = 0; w < iw; w++) {
        const val = parseInt(tokens[idx++], 16) >>> 0;
        for (let b = 0; b < 4; b++) if (w * 4 + b < N * N) image[w * 4 + b] = (val >>> (8 * b)) & 0xff;
      }
      jobs.push({ N, K, M, s, kernel, image });
    }
    return jobs;
  }

  const exportsObj = { PRESETS, makeJob, parseInFile };
  if (typeof module !== "undefined" && module.exports) module.exports = exportsObj;
  else root.SimPresets = exportsObj;
})(typeof window !== "undefined" ? window : globalThis);
