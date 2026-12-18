      const $ = (id) => document.getElementById(id);
      const mk = (c, t) => {
        const e = document.createElement("div");
        if (c) e.className = c;
        if (t != null) e.textContent = t;
        return e;
      };

      /* =====================================================================
         1. STATE & JOB QUEUE MODEL
         ===================================================================== */
      let JOBS = []; // [{id, N, K, M, s, S, X, W, O, qO}]
      let EDIT_JOB = 0; // which job is shown in N/K/M/s & Matrices
      let IMP_EXP = null;
      let IMP_NAME = "";

      let OPT = {
        earlyPhase3: true,
        dirOverlap: true,
        dirTrig: 19, // 5'b10011
        rowAgg: true,
        multiJob: true,
      };

      let PLAN = null; // compiled unified multi-job schedule
      let BASE_PLAN = null; // compiled baseline schedule (all opts OFF)
      let CUR_G = 0;
      let TIMER = null;

      /* Quantize helper (exact 33-bit BigInt): min(floor((acc * M + 2^(s-1)) / 2^s), 255) */
      function quantize(acc, M, s) {
        const bias = s ? (1n << BigInt(s - 1)) : 0n;
        const Rb = BigInt(acc) * BigInt(M) + bias;
        const yb = Rb >> BigInt(s);
        const y = yb > 255n ? 256 : Number(yb);
        return { R: Number(Rb), y, v: Math.min(255, y), sat: yb > 255n };
      }

      function computeGolden(X, W, N, K, M, s) {
        const S = N - K + 1;
        const O = Array.from({ length: S }, (_, r) =>
          Array.from({ length: S }, (_, c) => {
            let a = 0;
            for (let i = 0; i < K; i++)
              for (let j = 0; j < K; j++) a += X[r + i][c + j] * W[i][j];
            return a;
          }),
        );
        const qO = O.map((row) => row.map((v) => quantize(v, M, s).v));
        return { S, O, qO };
      }

      function makeRandomJob(N, K, M = 77, s = 9, maxV = 255) {
        const X = Array.from({ length: N }, () =>
          Array.from({ length: N }, () => (Math.random() * (maxV + 1)) | 0),
        );
        const W = Array.from({ length: K }, () =>
          Array.from({ length: K }, () => (Math.random() * (maxV + 1)) | 0),
        );
        const g = computeGolden(X, W, N, K, M, s);
        return { N, K, M, s, X, W, ...g };
      }

      /* =====================================================================
         2. PASS BUILDERS (DEFAULT + ROW AGGREGATION ONLY)
         ===================================================================== */
      function prepPass(p, job) {
        const { N, K, X, W } = job;
        const STR = Math.ceil(N / 4) * 4;
        p.job = job;
        p.STR = STR;
        p.Lr = p.L;
        p.L = Math.ceil(p.L / 4) * 4;
        const L = p.L;
        p.row = true;
        p.w = (l) => l.w;
        p.wmax = Math.max(...p.lines.map((l) => l.w));
        p.slen = () => K * L;
        p.dly = (c) => 2 * c;
        p.xval = (l, n) =>
          n % L < p.Lr ? X[l.R + Math.floor(n / L)][l.C0 + (n % L)] : null;
        p.klen = K * L;
        p.wval = (m) =>
          m >= 0 && m < p.klen && m % L < K
            ? W[Math.floor(m / L)][m % L]
            : null;
        p.mi = (i, j) => i * L + j;
        p.opr = (l, c, i, j) => X[l.R + i][l.C0 + c + j];
        p.pos = (l, c) => [l.R, l.C0 + c];
        const ml = p.mi(K - 1, K - 1);
        p.ml = ml;
        p.Td = ml + 16;
        p.D2 = 18; // 16 mux drain + 2 pipeline (scaler, shifter) -> word reg

        /* Exact per-cycle SRAM reads (indexed by tt = t - 2) */
        p.reads = new Map();
        p.kreads = new Map();
        p.maxRowRead = 0;
        p.readsU0 = false;
        p.readsU1 = false;
        p.maxTtReadU0 = -999;
        p.maxTtReadU1 = -999;
        p.maxTtKRead = -999;

        p.lines.forEach((l, r) => {
          for (let i = 0; i < K; i++) {
            const imgRow = l.R + i;
            if (imgRow > p.maxRowRead) p.maxRowRead = imgRow;
            for (let q = 0; q < L; q++) {
              const a = imgRow * STR + l.C0 + q;
              if (q === 0 || a % 4 === 0) {
                const is = r + i * L + q - 2; // tt cycle of request
                const wordInRow = Math.floor((l.C0 + q) / 4);
                const logUnit = imgRow < 32 ? 0 : 1; // 0 = first unit, 1 = second unit
                if (logUnit === 0) {
                  p.readsU0 = true;
                  if (is > p.maxTtReadU0) p.maxTtReadU0 = is;
                } else {
                  p.readsU1 = true;
                  if (is > p.maxTtReadU1) p.maxTtReadU1 = is;
                }
                if (!p.reads.has(is)) p.reads.set(is, []);
                p.reads.get(is).push({
                  r,
                  imgRow,
                  wordInRow,
                  logUnit,
                  w: Math.floor(a / 4) + 1,
                });
              }
            }
          }
        });

        for (let k = 0; k < K * K; k += 4) {
          const i = Math.floor(k / K);
          const j = k % K;
          const V = j > 0 || i === 0 ? i * L + j - 1 : (i - 1) * L + K - 1;
          const tt = k === 0 ? -2 : V - 1;
          p.kreads.set(tt, k / 4);
          if (tt > p.maxTtKRead) p.maxTtKRead = tt;
        }

        /* Precompute write-back groups (16 cycles: h=0 cols 0..3, h=1 cols 4..7) */
        const gr = [];
        for (let h = 0; h < 2; h++) {
          for (let g = 0; g < 8; g++) {
            const r = 7 - g;
            const l = p.lines[r];
            const e = 8 * h + g + 1;
            if (!l) {
              gr.push({ h, g, r, e, valid: false });
              continue;
            }
            const bytes = [];
            for (let c = 0; c < 4; c++) {
              const col = 4 * h + c;
              if (col < l.w) {
                const [R1, C1] = p.pos(l, col);
                const acc = job.O[R1][C1];
                const qv = quantize(acc, job.M, job.s);
                bytes.push({
                  acc,
                  R: qv.R,
                  y: qv.y,
                  v: qv.v,
                  sat: qv.sat,
                  pr: R1,
                  pc: C1,
                });
              } else {
                bytes.push({ pad: 1, v: 0 });
              }
            }
            const [R0, C0] = p.pos(l, 4 * h);
            gr.push({
              h,
              g,
              r,
              e,
              valid: true,
              bytes,
              row: R0,
              addr: (R0 % 16) * 16 + Math.floor(C0 / 4),
            });
          }
        }
        p.gr = gr;
        p.blk = Math.floor(p.lines[0].R / 8);
        return p;
      }

      /* Build passes for a job:
         rowAgg = false -> standard raster tiles (br=0..nb-1, bc=0..nb-1)
         rowAgg = true  -> ONLY Row Aggregation on the bottom flat row of blocks (br=a, 1 <= S%8 <= 4),
                           packing up to floor(8/b) full-width bottom blocks into one systolic pass! */
      function buildPasses(job, rowAgg) {
        const { S, K } = job;
        const a = Math.floor(S / 8);
        const b = S % 8;
        const nb = Math.ceil(S / 8);
        const out = [];

        const makeTile = (br, bc) => {
          const sr = Math.min(8, S - 8 * br);
          const sc = Math.min(8, S - 8 * bc);
          return prepPass(
            {
              kind: "tile",
              L: sc + K - 1,
              lines: Array.from({ length: sr }, (_, r) => ({
                R: 8 * br + r,
                C0: 8 * bc,
                w: sc,
              })),
              label: `Tile r${8 * br + 1}–${8 * br + sr}, c${8 * bc + 1}–${8 * bc + sc}`,
            },
            job,
          );
        };

        /* Top full block rows: br = 0 .. a-1 (all columns bc = 0 .. nb-1) */
        for (let br = 0; br < a; br++) {
          for (let bc = 0; bc < nb; bc++) out.push(makeTile(br, bc));
        }

        /* Bottom partial block row: br = a (height b = S % 8) */
        if (b > 0) {
          const canAgg = rowAgg && a > 0 && Math.floor(8 / b) >= 2;
          if (canAgg) {
            const g = Math.floor(8 / b);
            for (let b0 = 0; b0 < a; b0 += g) {
              const lines = [];
              let wins = 0;
              for (let gi = 0; gi < g && b0 + gi < a; gi++) {
                wins++;
                for (let r = 0; r < b; r++) {
                  lines.push({ R: 8 * a + r, C0: 8 * (b0 + gi), w: 8 });
                }
              }
              out.push(
                prepPass(
                  {
                    kind: "rowagg",
                    L: K + 7,
                    lines,
                    label: `RowAgg r${8 * a + 1}–${S} (${wins}×8 cols, ${lines.length} PEs)`,
                  },
                  job,
                ),
              );
            }
            /* Right-bottom corner tile (br=a, bc=a) remains a normal narrow tile */
            out.push(makeTile(a, a));
          } else {
            for (let bc = 0; bc < nb; bc++) out.push(makeTile(a, bc));
          }
        }
        return out;
      }

      /* =====================================================================
         3. INPUT & KERNEL STREAM LOADER EVENT BUILDERS
         ===================================================================== */
      function buildKernelEvents(job) {
        const { K, W } = job;
        const fl = [];
        for (let i = 0; i < K; i++)
          for (let j = 0; j < K; j++) fl.push({ v: W[i][j], i, j });
        const RW = [];
        for (let idx = 0; idx < fl.length; idx += 4) RW.push(fl.slice(idx, idx + 4));
        return RW; // array of 4-byte (or partial last) words
      }

      function buildImageEvents(job) {
        const { N, X } = job;
        const fl = [];
        for (let r = 0; r < N; r++)
          for (let c = 0; c < N; c++) fl.push({ v: X[r][c], r, col: c });
        const RW = [];
        for (let i = 0; i < fl.length; i += 4) RW.push(fl.slice(i, i + 4));
        let wi = 0;
        let reg = [];
        const ev = [];
        while (wi < RW.length || reg.length) {
          const w = RW[wi] || null;
          const rb = reg.slice();
          let kind, c, out, rem;
          const mixed = reg.some((o) => o.r !== reg[0].r);
          const endr = reg.length && reg[reg.length - 1].col === N - 1;
          if (reg.length && (mixed || endr || !w)) {
            kind = "f";
            c = reg.findIndex((o) => o.r !== reg[0].r);
            if (c < 0) c = reg.length;
            out = reg.slice(0, c);
            reg = reg.slice(c);
            rem = reg.slice();
          } else {
            kind = "n";
            const base = reg.length ? reg[0].r : w[0].r;
            c = 0;
            while (c < w.length && reg.length + c < 4 && w[c].r === base) c++;
            out = reg.concat(w.slice(0, c));
            rem = w.slice(c);
            reg = rem.slice();
            wi++;
          }
          const addr = { r: out[0].r, w: Math.floor(out[0].col / 4) };
          while (out.length < 4) out.push({ v: 0, pad: 1 });
          ev.push({
            kind,
            w: kind === "n" ? RW[wi - 1] : null,
            rb,
            rem,
            out,
            addr,
            la: RW[wi] || null,
            ra: reg.slice(),
          });
        }
        return ev;
      }

      /* =====================================================================
         4. UNIFIED MULTI-PHASE, MULTI-JOB PIPELINE SCHEDULER
         ===================================================================== */
      function compileSchedule(jobs, opt) {
        const kWrites = []; // {gt, jobIdx, qtr, wordInQtr, bytes}
        const iWrites = []; // {gt, jobIdx, physUnit, rowInUnit, imgRow, wordInRow, ev}
        const allPasses = [];
        const allOE = [];
        const OEg = new Map();
        const MWL = Array.from({ length: 256 }, () => []);
        const phases = [];
        const jobPlans = [];

        let streamFreeAt = 0;
        let arrayFreeAt = 0;
        const unitFreeAt = [0, 0];
        const kQtrFreeAt = [0, 0, 0, 0];
        const outHalfFreeAt = [0, 0];
        let prevOutEnd = -1;
        let lastJobComplete = -1;

        const qTrig = opt.dirTrig - 15; // e.g. 10011 (19) -> q = 4

        jobs.forEach((job, jIdx) => {
          const qtr = opt.multiJob ? (jIdx % 2) : 0; // Matches RTL 2-bank kernel_sram (Bank 0: 0..63, Bank 1: 64..127)
          const kRW = buildKernelEvents(job);
          const iEvAll = buildImageEvents(job);
          const u0Ev = iEvAll.filter((e) => e.addr.r < 32);
          const u1Ev = iEvAll.filter((e) => e.addr.r >= 32);

          /* Pick physical input units:
             If multiJob ON -> pick whichever unit frees earliest (Unit 0 on tie).
             For N > 32, previous job frees Unit 0 after 4 block rows, so next job reuses Unit 0!
             For N <= 32, previous job only used 1 unit, so next job immediately loads the other unit! */
          let physU0 = 0;
          if (opt.multiJob && jIdx > 0) {
            physU0 = unitFreeAt[1] < unitFreeAt[0] ? 1 : 0;
          }
          const physU1 = 1 - physU0;

          /* Phase 1: Kernel Stream Loader */
          const kStart = opt.multiJob
            ? Math.max(streamFreeAt, kQtrFreeAt[qtr])
            : lastJobComplete + 1;
          const kEnd = kStart + kRW.length - 1;
          for (let w = 0; w < kRW.length; w++) {
            kWrites.push({
              gt: kStart + w,
              jobIdx: jIdx,
              qtr,
              wordInQtr: w,
              bytes: kRW[w],
              nextWord: kRW[w + 1] || null,
            });
          }

          /* Phase 2: First Input Unit Loader (rows 0..min(31, N-1)) */
          const u0Start = opt.multiJob
            ? Math.max(kEnd + 1, unitFreeAt[physU0])
            : kEnd + 1;
          const u0End = u0Start + u0Ev.length - 1;
          const wordReadyAt = new Map(); // `${imgRow}:${w}` -> gt written

          for (let idx = 0; idx < u0Ev.length; idx++) {
            const ev = u0Ev[idx];
            const gt = u0Start + idx;
            iWrites.push({
              gt,
              jobIdx: jIdx,
              physUnit: physU0,
              rowInUnit: ev.addr.r,
              imgRow: ev.addr.r,
              wordInRow: ev.addr.w,
              ev,
              isUnit1: false,
            });
            wordReadyAt.set(`${ev.addr.r}:${ev.addr.w}`, gt);
          }

          /* Parallel Unit 1 Loader (for N > 32, rows 32..N-1) */
          let u1Start = -1;
          let u1End = -1;
          if (u1Ev.length > 0) {
            u1Start = opt.multiJob
              ? Math.max(u0End + 1, unitFreeAt[physU1])
              : u0End + 1;
            u1End = u1Start + u1Ev.length - 1;
            for (let idx = 0; idx < u1Ev.length; idx++) {
              const ev = u1Ev[idx];
              const gt = u1Start + idx;
              iWrites.push({
                gt,
                jobIdx: jIdx,
                physUnit: physU1,
                rowInUnit: ev.addr.r - 32,
                imgRow: ev.addr.r,
                wordInRow: ev.addr.w,
                ev,
                isUnit1: true,
              });
              wordReadyAt.set(`${ev.addr.r}:${ev.addr.w}`, gt);
            }
          }

          streamFreeAt = (u1Ev.length > 0 ? u1End : u0End) + 1;

          /* Phase 3: Systolic Array Passes */
          const PS = buildPasses(job, opt.rowAgg);
          const leftInBlk = {};
          PS.forEach((p) => {
            leftInBlk[p.blk] = (leftInBlk[p.blk] || 0) + 1;
          });

          const W4 = Math.ceil(job.S / 4);
          const OT = Math.ceil((job.S * job.S) / 4);
          const wmap = new Map();
          let carry = [];
          let outCnt = 0;
          let lastOutWord = [];
          const jobOE = [];

          const p0Earliest = opt.earlyPhase3
            ? u0End + 1
            : (u1Ev.length > 0 ? u1End : u0End) + 1;

          let lastReadU0 = u0End;
          let lastReadU1 = u1End;
          let lastKRead = kEnd;

          PS.forEach((p, pIdx) => {
            p.jobIdx = jIdx;
            p.passIdx = pIdx;
            p.globalPassIdx = allPasses.length;
            p.qtr = qtr;
            p.physU0 = physU0;
            p.physU1 = physU1;

            let G;
            if (pIdx === 0) {
              G = Math.max(p0Earliest, arrayFreeAt);
            } else {
              const prev = PS[pIdx - 1];
              if (opt.dirOverlap) {
                /* Start R1 of next pass on the EXACT cycle previous pass's mux director == dirTrig! */
                const trigCycle = prev.G + prev.Td + prev.W + qTrig;
                G = Math.max(prev.G + 1, trigCycle);
              } else {
                G = prev.End + 1;
              }
            }

            /* Ensure every input SRAM word this pass reads has ALREADY been written (handles N>32 parallel Unit 1 load) */
            let u1Wait = 0;
            if (opt.earlyPhase3 && u1Ev.length > 0) {
              p.reads.forEach((list, tt) => {
                const tReq = tt + 2;
                for (const rd of list) {
                  const readyGt = wordReadyAt.get(`${rd.imgRow}:${rd.wordInRow}`);
                  if (readyGt != null && G + tReq <= readyGt) {
                    const needBump = readyGt + 1 - (G + tReq);
                    if (needBump > u1Wait) u1Wait = needBump;
                  }
                }
              });
              G += u1Wait;
            }
            p.u1Wait = u1Wait;
            p.G = G;

            /* Output memory half availability */
            const h = p.blk % 2;
            p.W = Math.max(0, outHalfFreeAt[h] - (G + p.Td + 3));
            p.End = G + p.Td + p.W + p.D2;
            p.firstWriteG = G + p.Td + p.W + 3;

            /* Track last read cycles for Unit 0, Unit 1, and Kernel Quarter */
            if (p.readsU0) {
              const gtU0 = G + p.maxTtReadU0 + 2;
              if (gtU0 > lastReadU0) lastReadU0 = gtU0;
            }
            if (p.readsU1) {
              const gtU1 = G + p.maxTtReadU1 + 2;
              if (gtU1 > lastReadU1) lastReadU1 = gtU1;
            }
            const gtKR = G + p.maxTtKRead + 2;
            if (gtKR > lastKRead) lastKRead = gtKR;

            /* Schedule Output SRAM writes */
            p.gr.forEach((g) => {
              if (!g.valid) return;
              const rec = {
                jobIdx: jIdx,
                gtW: G + p.Td + p.W + g.e + 2,
                gtR: null,
                b: g.bytes.map((x) =>
                  x.pad ? { pad: 1, v: 0 } : { pr: x.pr, pc: x.pc, v: x.v },
                ),
              };
              MWL[g.addr].push(rec);
              wmap.set(g.row * 16 + (g.addr % 16), rec);
            });

            /* When all passes in output block row `p.blk` finish, Output Streamer streams it! */
            if (--leftInBlk[p.blk] === 0) {
              const s0 = Math.max(p.End + 1, prevOutEnd + 1);
              let k = 0;
              for (
                let R = 8 * p.blk;
                R < Math.min(8 * p.blk + 8, job.S);
                R++
              ) {
                for (let w = 0; w < W4; w++, k++) {
                  const vb = Math.min(4, job.S - 4 * w);
                  const valid = Array.from({ length: vb }, (_, j) => ({
                    R,
                    C: 4 * w + j,
                    v: job.qO[R][4 * w + j],
                  }));
                  const rb = carry.slice();
                  const all = rb.concat(valid);
                  const out = all.length >= 4 ? all.slice(0, 4) : null;
                  const plo = lastOutWord;
                  carry = out ? all.slice(4) : all;
                  if (out) {
                    outCnt++;
                    lastOutWord = out;
                  }
                  const ev = {
                    gt: s0 + k,
                    jobIdx: jIdx,
                    kind: "r",
                    b: p.blk,
                    mr: R % 16,
                    w,
                    R,
                    vb,
                    valid,
                    rb,
                    out,
                    ra: carry.slice(),
                    cnt: outCnt,
                    OT,
                    lo: lastOutWord,
                    plo,
                  };
                  jobOE.push(ev);
                  allOE.push(ev);
                  OEg.set(ev.gt, ev);
                  const rec = wmap.get(R * 16 + w);
                  if (rec) rec.gtR = ev.gt;
                }
              }
              prevOutEnd = s0 + k - 1;
              outHalfFreeAt[h] = prevOutEnd + 1;
            }

            allPasses.push(p);
          });

          /* Final flush word of Output Streamer if carry remains */
          if (carry.length) {
            const gt = prevOutEnd + 1;
            const ev = {
              gt,
              jobIdx: jIdx,
              kind: "f",
              b: -1,
              rb: carry.slice(),
              out: carry.slice(),
              ra: [],
              cnt: outCnt + 1,
              OT,
              lo: carry.slice(),
              plo: lastOutWord,
              valid: [],
              vb: 0,
            };
            jobOE.push(ev);
            allOE.push(ev);
            OEg.set(gt, ev);
            prevOutEnd = gt;
          }

          /* Update resource release timestamps!
             CRITICAL: After 4 rows of blocks (br = 0..3), lastReadU0 stops updating,
             so unitFreeAt[physU0] = lastReadU0 + 1 frees Unit 0 right after block row 3! */
          unitFreeAt[physU0] = lastReadU0 + 1;
          if (u1Ev.length > 0) unitFreeAt[physU1] = lastReadU1 + 1;
          kQtrFreeAt[qtr] = lastKRead + 1;

          const p3Start = PS[0].G;
          const p3End = PS[PS.length - 1].End;
          arrayFreeAt = p3End + 1;
          const outEnd = jobOE.length ? jobOE[jobOE.length - 1].gt : p3End;
          lastJobComplete = outEnd;

          const jp = {
            jobIdx: jIdx,
            job,
            qtr,
            physU0,
            physU1,
            kStart,
            kEnd,
            kLen: kRW.length,
            u0Start,
            u0End,
            u0Len: u0Ev.length,
            u1Start,
            u1End,
            u1Len: u1Ev.length,
            u0FreedAt: lastReadU0 + 1,
            p3Start,
            p3End,
            p4Start: p3End + 1,
            p4End: outEnd,
            OT,
            PS,
            jobOE,
          };
          jobPlans.push(jp);

          const jPrefix = jobs.length > 1 ? `J${jIdx + 1} · ` : "";
          phases.push({
            id: `j${jIdx}_p1`,
            jobIdx: jIdx,
            num: 1,
            name: `${jPrefix}P1 Kernel Load`,
            short: `${jPrefix}P1 Kernel (Q${qtr})`,
            startG: kStart,
            endG: kEnd,
            cls: "p1",
          });
          phases.push({
            id: `j${jIdx}_p2`,
            jobIdx: jIdx,
            num: 2,
            name: `${jPrefix}P2 Input U${physU0} Load`,
            short: `${jPrefix}P2 Input U${physU0}`,
            startG: u0Start,
            endG: u0End,
            cls: "p2",
          });
          phases.push({
            id: `j${jIdx}_p3`,
            jobIdx: jIdx,
            num: 3,
            name: `${jPrefix}P3 Systolic Compute`,
            short: `${jPrefix}P3 Compute (${PS.length}p)`,
            startG: p3Start,
            endG: p3End,
            cls: "p3",
          });
          if (outEnd > p3End) {
            phases.push({
              id: `j${jIdx}_p4`,
              jobIdx: jIdx,
              num: 4,
              name: `${jPrefix}P4 Tail Output Stream`,
              short: `${jPrefix}P4 Output Drain`,
              startG: p3End + 1,
              endG: outEnd,
              cls: "p4",
            });
          }
        });

        /* Sort global write arrays by cycle */
        kWrites.sort((a, b) => a.gt - b.gt);
        iWrites.sort((a, b) => a.gt - b.gt);
        allOE.sort((a, b) => a.gt - b.gt);

        let runningSent = 0;
        for (let i = 0; i < allOE.length; i++) {
          if (allOE[i].out != null) runningSent++;
          allOE[i].globalSent = runningSent;
        }
        const totOutWords = jobPlans.reduce((s, jp) => s + jp.OT, 0);

        const kWriteByG = new Map();
        kWrites.forEach((e) => kWriteByG.set(e.gt, e));
        const iWriteByG = new Map();
        iWrites.forEach((e) => iWriteByG.set(e.gt, e));

        /* Overlap safety / collision analysis across all consecutive pass pairs */
        let xClashes = 0;
        let macClashes = 0;
        let portClashes = 0;
        let minMarginX = 999;
        let minMarginCol = -1;

        for (let i = 0; i + 1 < allPasses.length; i++) {
          const pOld = allPasses[i];
          const pNew = allPasses[i + 1];
          if (pNew.G > pOld.End) continue;
          const delta = pNew.G - (pOld.G + pOld.Td + pOld.W); // = q_newStart
          /* Check every PE(r, c) for drain vs incoming x / MAC */
          for (let c = 0; c < 8; c++) {
            const drainDoneQ = c < 4 ? 1 : 9; // + r: first q where PE(r, c) is empty of pOld
            const xArrQ = delta + 2 + c; // + r
            const wArrQ = delta + 2 + 2 * c; // + r
            const marginX = xArrQ - drainDoneQ;
            const marginW = wArrQ - drainDoneQ;
            if (marginX < minMarginX) {
              minMarginX = marginX;
              minMarginCol = c + 1;
            }
            if (marginX < 0) xClashes++;
            if (marginW < 0) macClashes++;
          }
          /* Check SRAM read port collision (>2 input reads or >1 kernel read in same cycle) */
          for (let g = pNew.G; g <= pOld.End; g++) {
            const r1 = pOld.reads.get(g - pOld.G - 2) || [];
            const r2 = pNew.reads.get(g - pNew.G - 2) || [];
            if (r1.length + r2.length > 2) portClashes++;
            if (
              pOld.kreads.has(g - pOld.G - 2) &&
              pNew.kreads.has(g - pNew.G - 2)
            )
              portClashes++;
          }
        }

        const totalCycles = lastJobComplete + 1;

        return {
          totalCycles,
          lastG: lastJobComplete,
          jobPlans,
          phases,
          allPasses,
          kWrites,
          kWriteByG,
          iWrites,
          iWriteByG,
          allOE,
          OEg,
          MWL,
          totOutWords,
          safety: { xClashes, macClashes, portClashes, minMarginX, minMarginCol },
        };
      }

      /* =====================================================================
         5. ULTRA-FAST HIDPI CANVAS SRAMs + DOM SYSTOLIC ARRAY BUILDER
         ===================================================================== */
      let kCanv = []; // 4 canvases (Q0..Q3)
      let kCtx = [];
      let kQBoxes = [];
      let kQBadges = [];

      let uCanv = []; // 2 visible canvases (Unit 0, Unit 1)
      let uCtx = [];
      let uBaseCanv = []; // 2 offscreen base canvases for O(1) GPU blit!
      let uBaseCtx = [];
      let uBoxes = [];
      let uTitles = [];

      let omCanv = null;
      let omCtx = null;

      let PE = [];
      let RL = [];
      let KL = [];
      let KRLBL = null;
      let MEM = null;
      let MUX = null;
      let MUX_B = null;
      let MUX_S = null;
      let MUX_LED = null;
      let BUSA = [];
      let BUSB = [];
      let ENW = null;
      let SC = [];
      let SH = [];
      let WB = [];
      let cX = [];
      let cO = [];
      let ganttCursors = [];
      let phasePillEls = [];

      /* Theme palette cache for canvas drawing */
      let PAL = {};
      function refreshPalette() {
        const cs = getComputedStyle(document.documentElement);
        const gv = (k) => cs.getPropertyValue(k).trim();
        PAL = {
          bg: gv("--bg"),
          card: gv("--card"),
          fg: gv("--fg"),
          mut: gv("--mut"),
          line: gv("--line"),
          ac: gv("--ac"),
          xb: gv("--xb"),
          xf: gv("--xf"),
          wb: gv("--wb"),
          wf: gv("--wf"),
          on: gv("--on"),
          onbg: gv("--onbg"),
          off: gv("--off"),
          pa: gv("--pa"),
          pabg: gv("--pabg"),
          pb: gv("--pb"),
          pbbg: gv("--pbbg"),
          kr: gv("--kr"),
          krbg: gv("--krbg"),
        };
      }

      /* HiDPI canvas setup */
      function makeHiDPICanvas(w, h) {
        const dpr = Math.min(window.devicePixelRatio || 1, 2);
        const cv = document.createElement("canvas");
        cv.className = "sram-cv";
        cv.width = Math.round(w * dpr);
        cv.height = Math.round(h * dpr);
        cv.style.aspectRatio = `${w} / ${h}`;
        const ctx = cv.getContext("2d", { alpha: false });
        ctx.scale(dpr, dpr);
        ctx._lw = w;
        ctx._lh = h;
        ctx._dpr = dpr;
        return [cv, ctx];
      }

      /* Incremental SRAM state buffers (O(1) forward stepping!) */
      let SIM_K_G = -2;
      let SIM_K_IDX = 0;
      let SIM_K_WORDS = new Array(256).fill(null);
      let SIM_K_OWNER = [-1, -1, -1, -1];

      let SIM_I_G = -2;
      let SIM_I_IDX = 0;
      let SIM_I_WORDS = new Array(1024).fill(null);
      let SIM_I_OWNER = [-1, -1];
      let SIM_I_LASTCLR = [-1, -1];

      let peCache = new Array(64).fill("");
      let slotCache = new WeakMap();
      let matDirty = true;

      /* Canvas Geometry Constants */
      const K_LW = 608, K_LH = 136, K_LX = 36, K_CW = 17.8, K_CH = 16.5;
      const U_LW = 1244, U_LH = 518, U_LX = 28, U_CW = 19, U_CH = 16;
      const O_LW = 1244, O_LH = 278, O_LX = 30, O_CW = 18.95, O_CH = 17;

      function clearUnitBase(u) {
        const ctx = uBaseCtx[u];
        ctx.fillStyle = PAL.bg;
        ctx.fillRect(0, 0, U_LW, U_LH);
        ctx.font = "600 9px system-ui, sans-serif";
        ctx.textAlign = "right";
        ctx.textBaseline = "middle";
        for (let r = 0; r < 32; r++) {
          const y = 3 + r * U_CH;
          if (r % 8 === 0) {
            ctx.fillStyle = PAL.mut;
            ctx.fillText("r" + r, U_LX - 4, y + U_CH * 0.5);
          }
          ctx.fillStyle = PAL.card;
          ctx.globalAlpha = 0.32;
          ctx.fillRect(U_LX, y, 64 * U_CW, U_CH - 1);
          ctx.globalAlpha = 1;
        }
        /* Grid word vertical dividers */
        ctx.strokeStyle = PAL.line;
        ctx.lineWidth = 0.7;
        for (let w = 0; w <= 16; w++) {
          const x = U_LX + w * 4 * U_CW;
          ctx.beginPath();
          ctx.moveTo(x, 3);
          ctx.lineTo(x, 3 + 32 * U_CH);
          ctx.stroke();
        }
        /* 8-row block horizontal dividers */
        ctx.strokeStyle = PAL.ac;
        ctx.lineWidth = 1.4;
        for (const br of [8, 16, 24]) {
          const y = 3 + br * U_CH - 0.5;
          ctx.beginPath();
          ctx.moveTo(U_LX, y);
          ctx.lineTo(U_LX + 64 * U_CW, y);
          ctx.stroke();
        }
      }

      function paintUnitWordBase(u, r, w, rec) {
        const ctx = uBaseCtx[u];
        const x0 = U_LX + w * 4 * U_CW;
        const y0 = 3 + r * U_CH;
        ctx.textAlign = "center";
        ctx.textBaseline = "middle";
        ctx.font = "500 8.5px ui-monospace, SFMono-Regular, monospace";
        for (let b = 0; b < 4; b++) {
          const x = x0 + b * U_CW;
          const bo = rec.ev.out[b];
          ctx.fillStyle = bo.pad ? PAL.off : PAL.xb;
          ctx.fillRect(x + 0.5, y0 + 0.5, U_CW - 1, U_CH - 1.5);
          ctx.fillStyle = bo.pad ? PAL.mut : PAL.xf;
          ctx.fillText(bo.pad ? "0" : String(bo.v), x + U_CW * 0.5, y0 + U_CH * 0.52);
        }
        ctx.strokeStyle = PAL.ac;
        ctx.lineWidth = 1;
        ctx.beginPath();
        ctx.moveTo(x0 + 0.5, y0);
        ctx.lineTo(x0 + 0.5, y0 + U_CH - 1);
        ctx.stroke();
      }

      function buildStaticDOM() {
        refreshPalette();

        /* 1. Full 1 KB Kernel Memory (4 HiDPI Canvases: Q0..Q3) */
        const kqGrid = $("kqGrid");
        kqGrid.innerHTML = "";
        kCanv = [];
        kCtx = [];
        kQBoxes = [];
        kQBadges = [];
        for (let q = 0; q < 4; q++) {
          const box = mk("kq-box");
          const hd = mk("kq-hd");
          const title = document.createElement("span");
          title.innerHTML = `<b>Quarter ${q}</b> · 0.25 KB · W${q * 64}–W${q * 64 + 63}`;
          const badge = mk("pill", "Empty");
          badge.style.fontSize = "0.66rem";
          badge.style.padding = "1px 8px";
          hd.appendChild(title);
          hd.appendChild(badge);
          box.appendChild(hd);

          const [cv, ctx] = makeHiDPICanvas(K_LW, K_LH);
          box.appendChild(cv);
          kqGrid.appendChild(box);
          kCanv.push(cv);
          kCtx.push(ctx);
          kQBoxes.push(box);
          kQBadges.push(badge);
        }

        /* 2. Full 2×2 KB Input Memory Units (2 HiDPI Canvases + 2 Offscreen Base Caches) */
        const si = $("si");
        si.innerHTML = "";
        uCanv = [];
        uCtx = [];
        uBaseCanv = [];
        uBaseCtx = [];
        uBoxes = [];
        uTitles = [];
        for (let u = 0; u < 2; u++) {
          const un = mk("iunit");
          const hd = mk("iut");
          const left = document.createElement("span");
          left.innerHTML = `<b>Unit ${u}</b> · 2 KB · 32 rows × 16 words <span class="mut" id="uhov-${u}"></span>`;
          const right = mk("pill", "Idle");
          right.style.fontSize = "0.68rem";
          right.style.padding = "1px 9px";
          hd.appendChild(left);
          hd.appendChild(right);
          un.appendChild(hd);

          const [cv, ctx] = makeHiDPICanvas(U_LW, U_LH);
          const [bcv, bctx] = makeHiDPICanvas(U_LW, U_LH);
          cv.onmousemove = (e) => {
            const rect = cv.getBoundingClientRect();
            const lx = ((e.clientX - rect.left) / rect.width) * U_LW;
            const ly = ((e.clientY - rect.top) / rect.height) * U_LH;
            const r = Math.floor((ly - 3) / U_CH);
            const col = Math.floor((lx - U_LX) / U_CW);
            const el = $("uhov-" + u);
            if (!el) return;
            if (r >= 0 && r < 32 && col >= 0 && col < 64) {
              const w = col >> 2;
              const b = col & 3;
              const rec = SIM_I_WORDS[u * 512 + r * 16 + w];
              const v = rec ? (rec.ev.out[b].pad ? "0 (pad)" : rec.ev.out[b].v) : "empty";
              el.textContent = `· hover: r${r} W${w} B${b} = ${v}`;
            } else el.textContent = "";
          };
          cv.onmouseleave = () => {
            const el = $("uhov-" + u);
            if (el) el.textContent = "";
          };
          un.appendChild(cv);
          si.appendChild(un);
          uCanv.push(cv);
          uCtx.push(ctx);
          uBaseCanv.push(bcv);
          uBaseCtx.push(bctx);
          uBoxes.push(un);
          uTitles.push(right);
          clearUnitBase(u);
        }

        /* 3. 8×8 Systolic Array + Kernel Registers (with K0 circle!) + Mux + Scalers + Shifters + Word Reg */
        const a = $("arr");
        a.innerHTML = "";
        PE = [];
        RL = [];
        KL = [];
        MEM = mk("mem");
        a.appendChild(MEM);

        for (let c = 0; c < 8; c++) {
          const k = mk("kc" + (c ? " m" : ""));
          const capHtml =
            c === 0
              ? `<div class="kcap"><span class="klbl" id="krlbl">K0</span><span>reg 4B</span></div>`
              : `<div class="kcap">mini 2B</div>`;
          k.innerHTML =
            capHtml +
            `<div class="slots">${'<span class="ch"></span>'.repeat(c ? 2 : 4)}</div>` +
            `<div class="gate"><i></i><div class="gcn"><span>elem<b>0000</b></span><span>gap<b>0000</b></span></div></div>` +
            (c
              ? '<svg class="conn" viewBox="0 0 32 156" width="32" height="156"><path d="M0 138H16V80H26" fill="none" stroke="currentColor" stroke-width="1.7"/><path d="M25 75L32 80L25 85Z" fill="currentColor"/></svg>'
              : "");
          a.appendChild(k);
          KL.push(k);
        }
        KRLBL = $("krlbl");

        for (let r = 0; r < 8; r++) {
          const l = mk("lane r");
          l.appendChild(mk("lbl", "R" + (r + 1)));
          for (let k = 0; k < 4; k++) l.appendChild(mk("ch"));
          a.appendChild(l);
          RL.push(l);
          PE[r] = [];
          for (let c = 0; c < 8; c++) {
            const p = mk(
              "pe" + (c === 7 ? " lastc" : "") + (r === 7 ? " lastr" : ""),
            );
            p.innerHTML =
              '<span class="ptag"></span><span class="old-drain"></span><span class="acc"></span><div class="mid"><span class="x"></span><span class="w"></span><span class="pr"></span></div><span class="chk"></span><span class="dir">0000</span>';
            a.appendChild(p);
            PE[r][c] = p;
          }
        }

        const lb = (h) => {
          const d = mk("p2l");
          d.innerHTML = h;
          return d;
        };
        const sp = () => mk("");
        const sq = () => '<div class="sq"></div>';
        const arrow = (x, y1, y2, hd) =>
          `<g class="bs"><path d="M${x} ${y1}V${y2 - hd}" fill="none" stroke="currentColor" stroke-width="1.8"/><path d="M${x} ${y2}L${x - 5} ${y2 - hd}L${x + 5} ${y2 - hd}Z" fill="currentColor"/></g>`;

        const ba = mk("busrow busA");
        let sa = '<svg class="bus" width="1074" height="52" viewBox="0 0 1074 52">';
        for (let c = 0; c < 8; c++) sa += arrow(235 + 114 * c, 0, 52, 10);
        ba.innerHTML = sa + "</svg>";
        a.appendChild(ba);
        BUSA = [...ba.querySelectorAll(".bs")];

        a.appendChild(lb("Multiplexer<br>5-bit director"));
        MUX = mk("mux idle");
        MUX.innerHTML =
          '<div class="mxd"><small>director</small><b>00000</b></div><div class="mxs">idle</div><div class="mxe"><small>enable = dir[4]</small><i class="led"></i></div>';
        a.appendChild(MUX);
        MUX_B = MUX.querySelector("b");
        MUX_S = MUX.querySelector(".mxs");
        MUX_LED = MUX.querySelector(".led");

        const bb = mk("busrow busB");
        let sb = '<svg class="bus" width="1074" height="68" viewBox="0 0 1074 68">';
        for (let i = 0; i < 4; i++) sb += arrow(463 + 114 * i, 0, 68, 10);
        const ex = (i) => 463 + 114 * i + 26;
        sb += `<g class="enw"><path d="M${ex(0)} 0V68M${ex(0)} 26H${ex(3)}M${ex(1)} 26V68M${ex(2)} 26V68M${ex(3)} 26V68" fill="none" stroke="currentColor" stroke-width="1.6" stroke-dasharray="4 3"/>`;
        for (let i = 0; i < 4; i++)
          sb += `<path d="M${ex(i)} 68L${ex(i) - 4} 59L${ex(i) + 4} 59Z" fill="currentColor"/>`;
        sb += `<text x="${ex(0) + 8}" y="20" font-size="10" fill="currentColor">enable</text></g></svg>`;
        bb.innerHTML = sb;
        a.appendChild(bb);
        BUSB = [...bb.querySelectorAll(".bs")];
        ENW = bb.querySelector(".enw");

        SC = [];
        SH = [];
        WB = [];
        a.appendChild(lb("Scaler Units<br>acc × M + ½ LSB"));
        a.appendChild(sp());
        a.appendChild(sp());
        for (let c = 0; c < 4; c++) {
          const u = mk("u sc");
          u.innerHTML = '<em class="en">en</em><small>scaler</small><i></i>' + sq();
          a.appendChild(u);
          SC.push(u);
        }
        a.appendChild(sp());
        a.appendChild(sp());

        a.appendChild(lb("Shift Units<br>&gt;&gt; s, clamp 255"));
        a.appendChild(sp());
        a.appendChild(sp());
        for (let c = 0; c < 4; c++) {
          const u = mk("u sh");
          u.innerHTML = '<em class="en">en</em><small>shifter</small><i></i>' + sq();
          a.appendChild(u);
          SH.push(u);
        }
        a.appendChild(sp());
        a.appendChild(sp());

        a.appendChild(lb("Word Register<br>4B → Output SRAM"));
        a.appendChild(sp());
        a.appendChild(sp());
        const wg = mk("u wbg");
        for (let c = 0; c < 4; c++) {
          const u = mk("bc");
          u.innerHTML = `<small>byte ${c}</small>` + sq();
          wg.appendChild(u);
          WB.push(u);
        }
        a.appendChild(wg);
        a.appendChild(sp());
        const wa = mk("wa");
        wa.id = "wa";
        a.appendChild(wa);

        /* 4. 1 KB Output Memory (1 HiDPI Canvas) */
        const omg = $("omg");
        omg.innerHTML = "";
        [omCanv, omCtx] = makeHiDPICanvas(O_LW, O_LH);
        omg.appendChild(omCanv);

        /* Lazy-load matrices ONLY when <details> is opened! */
        $("matDetails").ontoggle = () => {
          if ($("matDetails").open && matDirty) renderMatricesDOM();
        };
      }

      /* Update top input fields immediately; defer heavy N×N DOM grid until <details> is open! */
      function buildMatrices() {
        const job = JOBS[EDIT_JOB];
        if (!job) return;
        $("n").value = job.N;
        $("k").value = job.K;
        $("k").max = Math.min(16, job.N);
        $("cm").value = job.M;
        $("cs").value = job.s;
        $("vs").textContent = job.S;
        $("matSum").textContent =
          `Inspect / Edit Job ${EDIT_JOB + 1} Matrices (N=${job.N}, K=${job.K}, S=${job.S}, M=${job.M}, s=${job.s})`;
        matDirty = true;
        if ($("matDetails").open) renderMatricesDOM();
        else {
          $("mx").innerHTML = "";
          $("mw").innerHTML = "";
          $("mo").innerHTML = "";
        }
      }

      function renderMatricesDOM() {
        const job = JOBS[EDIT_JOB];
        if (!job) return;
        matDirty = false;
        const renderMat = (el, M, onEd) => {
          const n = M.length;
          const cs = n <= 10 ? 28 : n <= 20 ? 22 : n <= 40 ? 18 : 14;
          const fs = cs > 20 ? 0.78 : cs > 16 ? 0.66 : 0.56;
          const dg = onEd
            ? 3
            : Math.max(1, ...M.flat().map((v) => String(v).length));
          const cw = Math.max(cs, Math.ceil(dg * fs * 16 * 0.62) + 6);
          el.innerHTML = "";
          const g = mk("mat");
          g.style.gridTemplateColumns = `repeat(${n},${cw}px)`;
          g.style.setProperty("--cs", cs + "px");
          g.style.setProperty("--cw", cw + "px");
          g.style.setProperty("--fs", fs + "rem");
          const cells = [];
          M.forEach((row, r) =>
            row.forEach((v, c) => {
              let e;
              if (onEd) {
                e = document.createElement("input");
                e.className = "mc";
                e.type = "text";
                e.value = v;
                e.onfocus = () => e.select();
                e.oninput = () => {
                  let d = e.value.replace(/\D/g, "").slice(0, 3);
                  if (d !== "" && +d > 255) d = "255";
                  e.value = d;
                  onEd(r, c, d === "" ? 0 : +d);
                };
                e.onblur = () => (e.value = M[r][c]);
              } else {
                e = mk("mc", v);
              }
              g.appendChild(e);
              cells.push(e);
            }),
          );
          el.appendChild(g);
          return cells;
        };

        cX = renderMat($("mx"), job.X, (r, c, v) => {
          job.X[r][c] = v;
          Object.assign(job, computeGolden(job.X, job.W, job.N, job.K, job.M, job.s));
          rebuildSchedule(true);
        });
        renderMat($("mw"), job.W, (r, c, v) => {
          job.W[r][c] = v;
          Object.assign(job, computeGolden(job.X, job.W, job.N, job.K, job.M, job.s));
          rebuildSchedule(true);
        });
        cO = renderMat($("mo"), job.O, null);
      }

      /* =====================================================================
         6. GANTT TIMELINE, QUEUE BAR & SUMMARY RENDERING
         ===================================================================== */
      function renderQueueBar() {
        const qb = $("qbar");
        qb.innerHTML = `<span class="mut" style="font-weight:650">Job Queue (${JOBS.length}):</span>`;
        JOBS.forEach((j, idx) => {
          const ch = mk("jchip" + (idx === EDIT_JOB ? " act" : ""));
          const qtr = idx % 4;
          ch.innerHTML = `<span>J${idx + 1}: <b>${j.N}×${j.N}</b> K=${j.K} <span class="mut">(Q${qtr})</span></span>`;
          ch.onclick = () => {
            EDIT_JOB = idx;
            buildMatrices();
            renderQueueBar();
          };
          if (JOBS.length > 1) {
            const x = mk("jx", "×");
            x.title = "Remove job from queue";
            x.onclick = (e) => {
              e.stopPropagation();
              JOBS.splice(idx, 1);
              if (EDIT_JOB >= JOBS.length) EDIT_JOB = JOBS.length - 1;
              buildMatrices();
              rebuildSchedule(false);
            };
            ch.appendChild(x);
          }
          qb.appendChild(ch);
        });
      }

      function renderGantt() {
        const gEl = $("gantt");
        const tot = Math.max(1, PLAN.totalCycles);
        const pct = (c) => (100 * c) / tot;
        const wPct = (s, e) => Math.max(0.5, (100 * (e - s + 1)) / tot);

        const rows = [
          { lbl: "Kernel & In U0", segs: [] },
          { lbl: "Parallel U1 Load", segs: [] },
          { lbl: "Systolic Array", segs: [] },
          { lbl: "Output Streamer", segs: [] },
        ];

        PLAN.jobPlans.forEach((jp) => {
          const jTag = JOBS.length > 1 ? `J${jp.jobIdx + 1} ` : "";
          rows[0].segs.push({
            s: jp.kStart,
            e: jp.kEnd,
            cls: "p1",
            txt: `${jTag}P1 K(Q${jp.qtr})`,
          });
          rows[0].segs.push({
            s: jp.u0Start,
            e: jp.u0End,
            cls: "p2",
            txt: `${jTag}P2 U${jp.physU0}`,
          });
          if (jp.u1Len > 0) {
            rows[1].segs.push({
              s: jp.u1Start,
              e: jp.u1End,
              cls: "u1",
              txt: `${jTag}U${jp.physU1} (${jp.u1Len}c)`,
            });
          }
          rows[2].segs.push({
            s: jp.p3Start,
            e: jp.p3End,
            cls: "p3",
            txt: `${jTag}P3 Compute (${jp.PS.length} passes)`,
          });
          if (jp.jobOE.length) {
            const os = jp.jobOE[0].gt;
            const oe = jp.jobOE[jp.jobOE.length - 1].gt;
            rows[3].segs.push({
              s: os,
              e: oe,
              cls: "p4",
              txt: `${jTag}Out Stream (${jp.OT}w)`,
            });
          }
        });

        gEl.innerHTML = rows
          .map(
            (r, rIdx) => `
          <div class="gantt-row">
            <div class="gantt-lbl">${r.lbl}</div>
            <div class="gantt-track" data-row="${rIdx}">
              ${r.segs
                .map(
                  (sg) =>
                    `<div class="gantt-seg ${sg.cls}" style="left:${pct(sg.s)}%;width:${wPct(sg.s, sg.e)}%" title="${sg.txt}: cycles ${sg.s}–${sg.e} (${sg.e - sg.s + 1} cyc)" data-g="${sg.s}">${sg.txt}</div>`,
                )
                .join("")}
              <div class="gantt-cursor" id="gcur-${rIdx}" style="left:0%"></div>
            </div>
          </div>`,
          )
          .join("");

        gEl.querySelectorAll(".gantt-track").forEach((tr) => {
          tr.onclick = (e) => {
            stopPlay();
            const seg = e.target.closest(".gantt-seg");
            if (seg && e.shiftKey) {
              goGlobal(+seg.dataset.g);
              return;
            }
            const rect = tr.getBoundingClientRect();
            const ratio = Math.max(0, Math.min(1, (e.clientX - rect.left) / rect.width));
            goGlobal(Math.round(ratio * PLAN.lastG));
          };
        });

        /* Phase jump pills */
        const pp = $("phasePills");
        pp.innerHTML = PLAN.phases
          .map(
            (ph, idx) =>
              `<button class="ppill" data-pidx="${idx}" title="Cycles ${ph.startG}–${ph.endG} (${ph.endG - ph.startG + 1} cycles)">${ph.short} <span class="mut">${ph.startG}–${ph.endG}</span></button>`,
          )
          .join("");
        pp.querySelectorAll(".ppill").forEach((btn) => {
          btn.onclick = () => {
            stopPlay();
            goGlobal(PLAN.phases[+btn.dataset.pidx].startG);
          };
        });
        ganttCursors = [0, 1, 2, 3].map((r) => $("gcur-" + r));
        phasePillEls = [...pp.querySelectorAll(".ppill")];

        /* Pass jump selector */
        const pj = $("passJump");
        pj.innerHTML =
          `<option value="">Jump to pass…</option>` +
          PLAN.allPasses
            .map(
              (p) =>
                `<option value="${p.G}">${JOBS.length > 1 ? `J${p.jobIdx + 1} ` : ""}Pass ${p.passIdx + 1}/${PLAN.jobPlans[p.jobIdx].PS.length}: ${p.label} (g=${p.G})</option>`,
            )
            .join("");
      }

      function runExactRtlCycles(jobs, overlapped) {
        if (!window.RTLEngine || !jobs.length) return null;
        if (jobs.some((j) => j.N < 16 || j.N > 64 || j.K < 2 || j.K > 16)) return null;
        const rtlJobs = jobs.map((j) => {
          const kernel = new Uint8Array(j.K * j.K);
          for (let r = 0; r < j.K; r++) for (let c = 0; c < j.K; c++) kernel[r * j.K + c] = j.W[r][c] & 0xff;
          const image = new Uint8Array(j.N * j.N);
          for (let r = 0; r < j.N; r++) for (let c = 0; c < j.N; c++) image[r * j.N + c] = j.X[r][c] & 0xff;
          return { N: j.N, K: j.K, M: j.M, s: j.s, kernel, image };
        });
        return new window.RTLEngine.ConvAccelSim(rtlJobs, { overlapped }).runUntilDone(100000);
      }

      function renderSummaryBanner() {
        const matchesHwRtl = OPT.earlyPhase3 && OPT.dirOverlap && OPT.dirTrig === 19 && OPT.rowAgg;
        const rtlRes = matchesHwRtl ? runExactRtlCycles(JOBS, OPT.multiJob) : null;
        const rtlBase = matchesHwRtl && OPT.multiJob ? runExactRtlCycles(JOBS, false) : rtlRes;
        const enh = rtlRes && rtlRes.batchCycles > 0 ? rtlRes.batchCycles : PLAN.totalCycles;
        const base = BASE_PLAN.totalCycles;
        const saved = base - enh;
        const pct = base ? ((100 * saved) / base).toFixed(1) : "0.0";

        $("sum-enh").textContent = `${enh.toLocaleString()} cycles`;
        $("sum-enh-sub").textContent = rtlRes && rtlRes.batchCycles > 0
          ? `1:1 Exact RTL (${OPT.multiJob ? "OVERLAPPED" : "BASE"}: [${rtlRes.jobCycles.join(", ")}] · ${rtlRes.mismatches} mis)`
          : `${((enh * 24) / 1000).toFixed(2)} µs @ 24 ns · ${PLAN.allPasses.length} total passes`;

        $("sum-base").textContent = `${base.toLocaleString()} cycles`;
        $("sum-base-sub").textContent =
          `${((base * 24) / 1000).toFixed(2)} µs @ 24 ns · ${BASE_PLAN.allPasses.length} passes (all opts OFF)`;

        $("sum-save").textContent =
          saved >= 0
            ? `−${saved.toLocaleString()} cyc (−${pct}%)`
            : `+${(-saved).toLocaleString()} cyc`;
        const p0 = PLAN.jobPlans[0];
        $("sum-save-sub").textContent =
          JOBS.length === 1
            ? `P1:${p0.kLen} · P2(U0):${p0.u0Len} · P3:${p0.p3End - p0.p3Start + 1} · P4:${Math.max(0, p0.p4End - p0.p3End)}`
            : (rtlBase && rtlRes && OPT.multiJob
                ? `${JOBS.length} jobs · Base RTL ${rtlBase.batchCycles} → Ovl RTL ${rtlRes.batchCycles} (−${rtlBase.batchCycles - rtlRes.batchCycles} cyc)`
                : `${JOBS.length} jobs · 2-Bank Kernel + Unit Ping-Pong`);

        const sf = PLAN.safety;
        const mtC = $("mt-clash");
        if (!OPT.dirOverlap) {
          mtC.className = "mt";
          $("sum-safe").textContent = "Overlap OFF";
          $("sum-safe-sub").textContent = "Passes run strictly back-to-back (no overlap)";
        } else if (sf.macClashes > 0 || sf.portClashes > 0) {
          mtC.className = "mt bad";
          $("sum-safe").textContent = `⚠ COLLISION!`;
          $("sum-safe-sub").textContent =
            `MAC clash:${sf.macClashes} · x-clash:${sf.xClashes} · port:${sf.portClashes} (use ≥ 10011)`;
        } else if (sf.xClashes > 0) {
          mtC.className = "mt bad";
          $("sum-safe").textContent = `⚠ Drain/x Clash`;
          $("sum-safe-sub").textContent =
            `Min margin ${sf.minMarginX} cyc @ col ${sf.minMarginCol} (use ≥ 10011 for +1)`;
        } else {
          mtC.className = "mt good";
          const mStr =
            sf.minMarginX === 999
              ? "Single pass"
              : `+${sf.minMarginX} cyc @ col ${sf.minMarginCol}`;
          $("sum-safe").textContent = `✅ Safe (${mStr})`;
          $("sum-safe-sub").textContent =
            `0 MAC / 0 x / 0 SRAM port collisions across all passes`;
        }

        /* Hint for Row Aggregation on active job */
        const ej = JOBS[EDIT_JOB];
        const rem = ej.S % 8;
        $("rowAggHint").textContent =
          ej.S >= 8 && rem >= 1 && rem <= 4
            ? `(packs ${Math.floor(8 / rem)} bottom tiles/pass!)`
            : `(S%8=${rem}: no flat bottom row)`;
      }

      /* =====================================================================
         7. CYCLE-ACCURATE ULTRA-FAST RENDERER (g = 0 .. PLAN.lastG)
         ===================================================================== */
      function setSlotWord(el, bytes, cls, rev = false) {
        const sig =
          cls +
          "|" +
          (bytes
            ? [0, 1, 2, 3]
                .map((i) => {
                  const o = bytes[rev ? 3 - i : i];
                  return o ? (o.v != null ? o.v : o) : "";
                })
                .join(",")
            : "");
        if (slotCache.get(el) === sig) return;
        slotCache.set(el, sig);
        el.innerHTML = [0, 1, 2, 3]
          .map((i) => {
            const idx = rev ? 3 - i : i;
            const o = bytes && bytes[idx];
            if (!o) return `<div class="zq"></div>`;
            return `<div class="zq ${cls}">${o.v != null ? o.v : o}</div>`;
          })
          .join("");
      }

      /* Binary-search active passes at global cycle g */
      function activePassesAt(g) {
        const res = [];
        const arr = PLAN.allPasses;
        for (let i = 0; i < arr.length; i++) {
          const p = arr[i];
          if (p.G > g) break;
          if (g <= p.End) res.push(p);
        }
        return res;
      }

      function renderCycle(g) {
        CUR_G = Math.max(0, Math.min(PLAN.lastG, g));
        $("sl").value = CUR_G;

        /* 1. Determine current phase(s) */
        const activePhases = [];
        for (let i = 0; i < PLAN.phases.length; i++) {
          const ph = PLAN.phases[i];
          const act = CUR_G >= ph.startG && CUR_G <= ph.endG;
          if (act) activePhases.push(ph);
          if (phasePillEls[i]) phasePillEls[i].classList.toggle("act", act);
        }
        const primaryPh =
          activePhases[activePhases.length - 1] || PLAN.phases[0];
        $("cyc").textContent = `Cycle ${CUR_G} / ${PLAN.lastG}`;
        $("sum-phase").textContent = primaryPh ? primaryPh.name : "Done";
        $("sum-phase-sub").textContent =
          activePhases.length > 1
            ? `Parallel: ${activePhases.map((p) => p.short).join(" + ")}`
            : primaryPh
              ? `Phase cycles ${primaryPh.startG}–${primaryPh.endG} (${CUR_G - primaryPh.startG + 1}/${primaryPh.endG - primaryPh.startG + 1})`
              : "";

        /* Update Gantt cursor (cached refs, zero DOM query!) */
        const curPct = (100 * CUR_G) / Math.max(1, PLAN.totalCycles) + "%";
        for (let r = 0; r < 4; r++) {
          if (ganttCursors[r]) ganttCursors[r].style.left = curPct;
        }

        /* 2. Gather active systolic passes & SRAM read requests at cycle CUR_G */
        const actPasses = activePassesAt(CUR_G);
        const inputReadsA = [];
        const inputReadsB = [];
        let activeKRead = null;
        let activeKLand = null;

        for (let pi = 0; pi < actPasses.length; pi++) {
          const p = actPasses[pi];
          const tt = CUR_G - p.G - 2;
          const rds = p.reads.get(tt);
          if (rds) {
            for (let ri = 0; ri < rds.length; ri++) {
              const o = rds[ri];
              const physUnit = o.logUnit === 0 ? p.physU0 : p.physU1;
              const rec = {
                pass: p,
                r: o.r,
                physUnit,
                rowInUnit: o.imgRow & 31,
                wordInRow: o.wordInRow,
                imgRow: o.imgRow,
              };
              if (o.r < 4) inputReadsA.push(rec);
              else inputReadsB.push(rec);
            }
          }
          if (p.kreads.has(tt)) {
            activeKRead = {
              pass: p,
              qtr: p.qtr,
              wordInQtr: p.kreads.get(tt),
              jobIdx: p.jobIdx,
            };
          }
          if (p.kreads.has(tt - 1)) {
            activeKLand = {
              pass: p,
              qtr: p.qtr,
              wordInQtr: p.kreads.get(tt - 1),
            };
          }
        }

        /* 3. Render Section 1: Kernel Stream Loader & Full 1 KB (4-Quarter) Kernel Canvas */
        renderKernelSection(CUR_G, activeKRead);

        /* 4. Render Section 2: Input Stream Loader & 2×2 KB Input Canvas Units */
        renderInputSection(CUR_G, inputReadsA, inputReadsB);

        /* 5. Render Section 3: 8×8 Systolic Array (PARALLEL OVERLAP!) + Mux + Output Stage */
        renderArrayAndOutputStage(
          CUR_G,
          actPasses,
          inputReadsA,
          inputReadsB,
          activeKRead,
          activeKLand,
        );

        /* 6. Render Section 4: 1 KB Output Canvas & Phase 4 Output Streamer */
        renderOutputMemAndStreamer(CUR_G);
      }

      /* ---- SECTION 1: FULL 1 KB KERNEL MEMORY (4 QUARTERS CANVAS, INCREMENTAL O(1)) ---- */
      function syncKernelMem(g) {
        if (g < SIM_K_G) {
          SIM_K_IDX = 0;
          SIM_K_WORDS.fill(null);
          SIM_K_OWNER = [-1, -1, -1, -1];
        }
        const list = PLAN.kWrites;
        while (SIM_K_IDX < list.length && list[SIM_K_IDX].gt <= g) {
          const ev = list[SIM_K_IDX++];
          if (ev.wordInQtr === 0) {
            for (let w = 0; w < 64; w++) SIM_K_WORDS[ev.qtr * 64 + w] = null;
          }
          SIM_K_WORDS[ev.qtr * 64 + ev.wordInQtr] = ev;
          SIM_K_OWNER[ev.qtr] = ev.jobIdx;
        }
        SIM_K_G = g;
      }

      let lastKDrawSig = "";
      function renderKernelSection(g, activeKRead) {
        syncKernelMem(g);
        const kwNow = PLAN.kWriteByG.get(g) || null;
        setSlotWord($("kInWord"), kwNow ? kwNow.bytes : null, "q-k", true);

        $("kPtrWr").textContent = kwNow
          ? `Write Q${kwNow.qtr} · W${kwNow.qtr * 64 + kwNow.wordInQtr} (J${kwNow.jobIdx + 1})`
          : "Write Port 0: idle";
        $("kPtrRd").textContent = activeKRead
          ? `Read Q${activeKRead.qtr} · W${activeKRead.qtr * 64 + activeKRead.wordInQtr} → K0 (J${activeKRead.jobIdx + 1})`
          : "Read Port 1: idle";

        const rdGlobalW = activeKRead
          ? activeKRead.qtr * 64 + activeKRead.wordInQtr
          : -1;
        const wrGlobalW = kwNow ? kwNow.qtr * 64 + kwNow.wordInQtr : -1;

        for (let q = 0; q < 4; q++) {
          const isWr = kwNow && kwNow.qtr === q;
          const isRd = activeKRead && activeKRead.qtr === q;
          kQBoxes[q].className =
            "kq-box" +
            (isWr && isRd ? " both" : isWr ? " writing" : isRd ? " reading" : "");
          if (isWr && isRd) {
            kQBadges[q].className = "pill s";
            kQBadges[q].textContent = `W+R (J${SIM_K_OWNER[q] + 1})`;
          } else if (isWr) {
            kQBadges[q].className = "pill s";
            kQBadges[q].textContent = `WRITING J${kwNow.jobIdx + 1}`;
          } else if (isRd) {
            kQBadges[q].className = "pill w";
            kQBadges[q].textContent = `READING J${activeKRead.jobIdx + 1}`;
          } else if (SIM_K_OWNER[q] >= 0) {
            kQBadges[q].className = "pill";
            kQBadges[q].textContent = `Stored J${SIM_K_OWNER[q] + 1}`;
          } else {
            kQBadges[q].className = "pill";
            kQBadges[q].textContent = "Empty";
          }
        }

        const kSig = `${SIM_K_IDX}|${wrGlobalW}|${rdGlobalW}`;
        if (kSig !== lastKDrawSig) {
          lastKDrawSig = kSig;
          for (let q = 0; q < 4; q++) {
            const ctx = kCtx[q];
            ctx.fillStyle = PAL.bg;
            ctx.fillRect(0, 0, K_LW, K_LH);
            ctx.textBaseline = "middle";
            for (let row = 0; row < 8; row++) {
              const y = 2 + row * K_CH;
              ctx.font = "600 8.5px system-ui, sans-serif";
              ctx.textAlign = "right";
              ctx.fillStyle = PAL.mut;
              ctx.fillText("W" + (q * 64 + row * 8), K_LX - 4, y + K_CH * 0.5);

              ctx.font = "500 8.5px ui-monospace, SFMono-Regular, monospace";
              ctx.textAlign = "center";
              for (let w = 0; w < 8; w++) {
                const gw = q * 64 + row * 8 + w;
                const ev = SIM_K_WORDS[gw];
                const x0 = K_LX + w * 4 * K_CW;
                const isWr = gw === wrGlobalW;
                const isRd = gw === rdGlobalW;

                for (let b = 0; b < 4; b++) {
                  const x = x0 + b * K_CW;
                  const bo = ev && ev.bytes[b];
                  ctx.fillStyle =
                    isRd ? PAL.krbg : isWr && bo ? PAL.onbg : bo ? PAL.xb : PAL.card;
                  ctx.fillRect(x + 0.5, y + 0.5, K_CW - 1, K_CH - 1.5);
                  if (bo) {
                    ctx.fillStyle = isRd ? "#ffffff" : isWr ? PAL.on : PAL.xf;
                    ctx.fillText(String(bo.v), x + K_CW * 0.5, y + K_CH * 0.53);
                  }
                }
                /* Word boundary bar */
                ctx.strokeStyle = PAL.ac;
                ctx.lineWidth = 1;
                ctx.beginPath();
                ctx.moveTo(x0 + 0.5, y + 0.5);
                ctx.lineTo(x0 + 0.5, y + K_CH - 1);
                ctx.stroke();

                /* Highlight ring for active Write or Read word */
                if (isWr || isRd) {
                  ctx.strokeStyle = isRd ? PAL.kr : PAL.on;
                  ctx.lineWidth = 2.2;
                  ctx.strokeRect(x0 + 1, y + 1, 4 * K_CW - 2, K_CH - 2.5);
                }
              }
            }
          }
        }

        $("kStatus").textContent =
          kwNow && activeKRead
            ? `⚡ DUAL-PORT PARALLEL: Writing J${kwNow.jobIdx + 1} → Q${kwNow.qtr} while Reading J${activeKRead.jobIdx + 1} ← Q${activeKRead.qtr}!`
            : kwNow
              ? `Loading J${kwNow.jobIdx + 1} kernel into Quarter ${kwNow.qtr} (word ${kwNow.wordInQtr + 1})`
              : activeKRead
                ? `Serving J${activeKRead.jobIdx + 1} from Quarter ${activeKRead.qtr}`
                : "Idle";
      }

      /* ---- SECTION 2: INPUT STREAM LOADER & 2×2 KB INPUT UNITS (OFFSCREEN BLIT = <0.3ms!) ---- */
      let uBaseVer = [0, 0];
      let lastUDrawSig = ["", ""];
      function syncInputMem(g) {
        if (g < SIM_I_G) {
          SIM_I_IDX = 0;
          SIM_I_WORDS.fill(null);
          SIM_I_OWNER = [-1, -1];
          SIM_I_LASTCLR = [-1, -1];
          clearUnitBase(0);
          clearUnitBase(1);
          uBaseVer[0]++; uBaseVer[1]++;
        }
        const list = PLAN.iWrites;
        while (SIM_I_IDX < list.length && list[SIM_I_IDX].gt <= g) {
          const e = list[SIM_I_IDX++];
          const u = e.physUnit;
          if (e.rowInUnit === 0 && e.wordInRow === 0 && SIM_I_LASTCLR[u] !== e.gt) {
            for (let k = 0; k < 512; k++) SIM_I_WORDS[u * 512 + k] = null;
            SIM_I_LASTCLR[u] = e.gt;
            clearUnitBase(u);
          }
          SIM_I_WORDS[u * 512 + e.rowInUnit * 16 + e.wordInRow] = e;
          SIM_I_OWNER[u] = e.jobIdx;
          paintUnitWordBase(u, e.rowInUnit, e.wordInRow, e);
          uBaseVer[u]++;
        }
        SIM_I_G = g;
      }

      function drawUnitWordOverlay(ctx, r, w, strokeCol, fillCol, tag) {
        const x0 = U_LX + w * 4 * U_CW;
        const y0 = 3 + r * U_CH;
        const ww = 4 * U_CW;
        ctx.fillStyle = fillCol;
        ctx.fillRect(x0 + 0.5, y0 + 0.5, ww - 1, U_CH - 1.5);
        ctx.strokeStyle = strokeCol;
        ctx.lineWidth = 2.4;
        ctx.strokeRect(x0 + 1, y0 + 1, ww - 2, U_CH - 2.5);
        if (tag) {
          ctx.fillStyle = strokeCol;
          ctx.font = "800 8.5px system-ui, sans-serif";
          ctx.textAlign = "left";
          ctx.textBaseline = "bottom";
          const ty = y0 > 12 ? y0 - 1 : y0 + U_CH + 10;
          ctx.fillText(tag, x0 + 2, ty);
        }
      }

      function renderInputSection(g, readsA, readsB) {
        syncInputMem(g);
        const iwNow = PLAN.iWriteByG.get(g) || null;
        if (iwNow) {
          setSlotWord($("iInWord"), iwNow.ev.w, "q-w", true);
          setSlotWord($("iCarryReg"), iwNow.ev.ra, "q-r", false);
          setSlotWord($("iWrWord"), iwNow.ev.out, "q-g", false);
        } else {
          setSlotWord($("iInWord"), null, "");
          setSlotWord($("iCarryReg"), null, "");
          setSlotWord($("iWrWord"), null, "");
        }

        $("iPtrWr").textContent = iwNow
          ? `Write: U${iwNow.physUnit} r${iwNow.rowInUnit} W${iwNow.wordInRow} (J${iwNow.jobIdx + 1} row ${iwNow.imgRow})`
          : "Write: idle";
        $("iPtrA").textContent = readsA.length
          ? "Port A: " +
            readsA
              .map(
                (o) =>
                  `U${o.physUnit} r${o.rowInUnit} W${o.wordInRow} → R${o.r + 1}`,
              )
              .join(", ")
          : "Port A (R1–R4): –";
        $("iPtrB").textContent = readsB.length
          ? "Port B: " +
            readsB
              .map(
                (o) =>
                  `U${o.physUnit} r${o.rowInUnit} W${o.wordInRow} → R${o.r + 1}`,
              )
              .join(", ")
          : "Port B (R5–R8): –";

        /* Blit cached base canvas + draw active Write / Port A / Port B word highlights! */
        for (let u = 0; u < 2; u++) {
          const isWr = iwNow && iwNow.physUnit === u;
          const isRdA = readsA.some((o) => o.physUnit === u);
          const isRdB = readsB.some((o) => o.physUnit === u);
          const isRd = isRdA || isRdB;
          const ownerIdx = SIM_I_OWNER[u];
          const jp = ownerIdx >= 0 ? PLAN.jobPlans[ownerIdx] : null;
          const freedNow =
            jp &&
            u === jp.physU0 &&
            jp.u1Len > 0 &&
            g >= jp.u0FreedAt &&
            !isWr &&
            !isRd;

          uBoxes[u].className =
            "iunit" +
            (freedNow ? " u-free" : isRd ? " u-rd" : isWr ? " u-wr" : "");
          if (isWr && isRd) {
            uTitles[u].className = "pill s";
            uTitles[u].textContent = `J${ownerIdx + 1} · Reading & Writing`;
          } else if (isWr) {
            uTitles[u].className = "pill s";
            uTitles[u].textContent =
              `WRITING J${iwNow.jobIdx + 1} (${iwNow.isUnit1 ? "rows 32+" : "rows 0–31"})`;
          } else if (isRd) {
            uTitles[u].className = "pill";
            uTitles[u].textContent = `READING J${ownerIdx + 1}`;
          } else if (freedNow) {
            uTitles[u].className = "pill s";
            uTitles[u].textContent = `✓ FREE after 4 block rows (ready for next job!)`;
          } else if (ownerIdx >= 0) {
            uTitles[u].className = "pill";
            uTitles[u].textContent = `Stored J${ownerIdx + 1}`;
          } else {
            uTitles[u].className = "pill";
            uTitles[u].textContent = "Empty / Free";
          }

          /* Fast GPU blit ONLY when Unit u's base canvas or active overlays actually changed */
          const wrSig = isWr ? `${iwNow.rowInUnit},${iwNow.wordInRow}` : "";
          const rdASig = readsA.filter((o) => o.physUnit === u).map((o) => `${o.rowInUnit},${o.wordInRow}`).join(";");
          const rdBSig = readsB.filter((o) => o.physUnit === u).map((o) => `${o.rowInUnit},${o.wordInRow}`).join(";");
          const uSig = `${uBaseVer[u]}|${wrSig}|${rdASig}|${rdBSig}`;
          if (lastUDrawSig[u] === uSig) continue;
          lastUDrawSig[u] = uSig;

          const ctx = uCtx[u];
          ctx.drawImage(uBaseCanv[u], 0, 0, U_LW, U_LH);

          /* Highlight active write word */
          if (isWr) {
            drawUnitWordOverlay(
              ctx,
              iwNow.rowInUnit,
              iwNow.wordInRow,
              PAL.on,
              "rgba(111, 209, 166, 0.28)",
              "WR",
            );
          }
          /* Highlight active Port A (R1..R4) read words */
          for (let i = 0; i < readsA.length; i++) {
            const o = readsA[i];
            if (o.physUnit === u) {
              drawUnitWordOverlay(
                ctx,
                o.rowInUnit,
                o.wordInRow,
                PAL.pa,
                PAL.pabg,
                `PA→R${o.r + 1}`,
              );
            }
          }
          /* Highlight active Port B (R5..R8) read words */
          for (let i = 0; i < readsB.length; i++) {
            const o = readsB[i];
            if (o.physUnit === u) {
              drawUnitWordOverlay(
                ctx,
                o.rowInUnit,
                o.wordInRow,
                PAL.pb,
                PAL.pbbg,
                `PB→R${o.r + 1}`,
              );
            }
          }
        }

        $("iStatus").textContent =
          iwNow && (readsA.length || readsB.length)
            ? `⚡ PARALLEL: Writing U${iwNow.physUnit} (J${iwNow.jobIdx + 1}) while Systolic Array reads U${(readsA[0] || readsB[0]).physUnit}!`
            : iwNow
              ? `Loading J${iwNow.jobIdx + 1} into Unit ${iwNow.physUnit} (row ${iwNow.imgRow}, word ${iwNow.wordInRow})`
              : readsA.length || readsB.length
                ? `Serving systolic array (${readsA.length + readsB.length} read port${readsA.length + readsB.length > 1 ? "s" : ""} active)`
                : "Idle";
      }

      /* ---- SECTION 3: 8×8 SYSTOLIC ARRAY (TRUE PARALLEL DUAL-PASS!) + OUTPUT STAGE ---- */
      function evalPEForPass(p, g, r, c) {
        const t = g - p.G;
        const tt = t - 2;
        const job = p.job;
        const K = job.K;
        const l = p.lines[r];
        const act = !!l && c < p.w(l);
        const n = tt - r - c;
        const m = tt - p.dly(c) - r;
        const xv = l && n >= 0 && n < p.slen(l) ? p.xval(l, n) : null;
        const wv = c < p.wmax ? p.wval(m) : null;
        const mac = act && wv != null;

        const fd = act && tt >= p.dly(c) + r + p.ml;
        let acc = 0;
        if (fd) {
          const [pr, pc] = p.pos(l, c);
          acc = job.O[pr][pc];
        } else if (act && tt >= p.dly(c) + r) {
          const base = p.dly(c) + r;
          const rel = tt - base;
          const maxI = Math.min(K - 1, Math.floor(rel / p.L));
          for (let i = 0; i <= maxI; i++) {
            const rowRem = rel - i * p.L;
            const maxJ = Math.min(K - 1, rowRem);
            const xRow = job.X[l.R + i];
            const wRow = job.W[i];
            const cOff = l.C0 + c;
            for (let j = 0; j <= maxJ; j++) acc += xRow[cOff + j] * wRow[j];
          }
        }
        const q = t - p.Td - p.W;
        const ph2 = q >= 1;
        const shf = [
          ph2 ? Math.min(q, 8) : 0,
          ph2 ? Math.max(0, Math.min(q - 8, 8)) : 0,
        ];

        let drainVal = null;
        let isDraining = false;
        let holdFinished = false;

        if (ph2) {
          const s_ = shf[c >> 2];
          if (s_ > 0) {
            const rs = r - s_;
            const sl = rs >= 0 ? p.lines[rs] : null;
            if (sl && c < p.w(sl)) {
              const [a1, a2] = p.pos(sl, c);
              drainVal = job.O[a1][a2];
              isDraining = true;
            }
          } else if (act) {
            /* Columns 4..7 during q=1..8 still hold their finished accumulator waiting for q=9! */
            drainVal = acc;
            holdFinished = true;
          }
        }

        let dir = 0;
        if (act) {
          const tt_end = p.dly(c) + r + p.ml;
          const dir_init = 1 + 2 * (c % 4) + r;
          const tt_fire = tt_end + (15 - dir_init);
          if (tt >= tt_end && tt <= tt_fire) dir = dir_init + (tt - tt_end);
        }

        return {
          pass: p,
          act,
          xv,
          wv,
          mac,
          acc,
          fd,
          q,
          ph2,
          drainVal,
          isDraining,
          holdFinished,
          hasOldValue: ph2 ? drainVal != null : act,
          hasNewWave: xv != null || wv != null || (act && tt >= p.dly(c) + r),
          dir,
          fire: dir === 15,
        };
      }

      const muxDir = (q) => (q >= -6 && q <= 16 ? 15 + q : 0);

      function renderArrayAndOutputStage(
        g,
        actPasses,
        readsA,
        readsB,
        activeKRead,
        activeKLand,
      ) {
        const pOld = actPasses.length >= 2 ? actPasses[0] : null;
        const pMain = actPasses.length ? actPasses[actPasses.length - 1] : null;
        const isOverlap = actPasses.length >= 2;

        /* Select which pass drives the mux/output stage (whichever has q in [-6..18], preferring pOld) */
        let pMux = null;
        for (const p of actPasses) {
          const q = g - p.G - p.Td - p.W;
          if (q >= -6 && q <= 18) {
            pMux = p;
            break;
          }
        }
        if (!pMux) pMux = pMain;

        let macsNow = 0;
        let activePECount = 0;

        /* Render all 64 PEs — NEVER erase old calculations during overlapped start! */
        for (let r = 0; r < 8; r++) {
          for (let c = 0; c < 8; c++) {
            const el = PE[r][c];
            const ptag = el.children[0];
            const oldPill = el.children[1];
            const accEl = el.children[2];
            const mid = el.children[3].children;
            const chkEl = el.children[4];
            const dirEl = el.children[5];

            if (!actPasses.length) {
              const peIdx = r * 8 + c;
              if (peCache[peIdx] !== "IDLE") {
                peCache[peIdx] = "IDLE";
                el.className =
                  "pe off" + (c === 7 ? " lastc" : "") + (r === 7 ? " lastr" : "");
                ptag.textContent = "";
                ptag.className = "ptag";
                oldPill.textContent = "";
                oldPill.className = "old-drain";
                accEl.textContent = "";
                mid[0].textContent = "";
                mid[1].textContent = "";
                mid[2].textContent = "";
                chkEl.textContent = "";
                dirEl.textContent = "0000";
                dirEl.className = "dir";
              }
              continue;
            }

            const stNew = evalPEForPass(pMain, g, r, c);
            const stOld = pOld ? evalPEForPass(pOld, g, r, c) : null;

            const oldActiveHere =
              stOld && (stOld.isDraining || stOld.holdFinished || !stOld.ph2);
            const newActiveHere = stNew.hasNewWave;

            let shownAcc = "";
            let xv = null;
            let wv = null;
            let isMac = false;
            let isDone = false;
            let isDn = false;
            let isFire = false;
            let isLive = false;
            let isDual = false;
            let isClash = false;
            let dirVal = 0;
            let oldDrainText = "";
            let tagTxt = "";
            let tagCls = "ptag";

            if (isOverlap && oldActiveHere && newActiveHere) {
              /* BOTH passes touch this exact PE on this exact cycle!
                 Keep old draining calculation visible AND show new wave + flag collision! */
              isDual = true;
              isLive = true;
              oldDrainText =
                stOld.drainVal != null ? `↓${stOld.drainVal}` : `P${pOld.passIdx + 1}`;
              shownAcc = stNew.act && stNew.hasNewWave ? stNew.acc : stOld.drainVal;
              xv = stNew.xv;
              wv = stNew.wv;
              isMac = stNew.mac;
              isDn = stOld.isDraining;
              dirVal = stOld.dir || stNew.dir;
              isFire = stOld.fire;
              isClash = true;
              tagTxt = `P${pOld.passIdx + 1}+P${pMain.passIdx + 1}`;
              tagCls = "ptag oldp";
            } else if (isOverlap && oldActiveHere && !newActiveHere) {
              /* Old pass is still holding / draining here while new pass hasn't arrived yet! */
              isLive = true;
              shownAcc =
                stOld.drainVal != null ? stOld.drainVal : stOld.act ? stOld.acc : "";
              isDone = stOld.fd || stOld.isDraining || stOld.holdFinished;
              isDn = stOld.isDraining;
              dirVal = stOld.dir;
              isFire = stOld.fire;
              tagTxt = `P${pOld.passIdx + 1}`;
              tagCls = "ptag oldp";
            } else {
              /* Single pass or New pass owns this PE cleanly (old pass already drained!) */
              isLive = stNew.ph2 ? stNew.drainVal != null : stNew.act;
              shownAcc = stNew.ph2
                ? stNew.drainVal != null
                  ? stNew.drainVal
                  : ""
                : stNew.act
                  ? stNew.acc
                  : "";
              xv = stNew.xv;
              wv = stNew.wv;
              isMac = stNew.mac;
              isDone = stNew.fd || stNew.isDraining;
              isDn = stNew.isDraining;
              dirVal = stNew.dir;
              isFire = stNew.fire;
              if (isOverlap && isLive) {
                tagTxt = `P${pMain.passIdx + 1}`;
                tagCls = "ptag newp";
              }
            }

            if (isMac) macsNow++;
            if (isLive) activePECount++;

            const accStr = shownAcc !== "" && shownAcc != null ? String(shownAcc) : "";
            const xStr = xv != null ? String(xv) : "";
            const wStr = wv != null ? String(wv) : "";
            const prStr = isMac ? String(xv * wv) : "";
            const chkStr = !isClash && isDone && !isDn && !oldDrainText ? "✓" : "";
            const peCls =
              "pe" +
              (isLive ? "" : " off") +
              (isMac ? " mac" : "") +
              (isDone ? " done" : "") +
              (isDn ? " dn" : "") +
              (isFire ? " fire" : "") +
              (isDual ? " dual" : "") +
              (isClash ? " clash" : "") +
              (c === 7 ? " lastc" : "") +
              (r === 7 ? " lastr" : "") +
              (xv != null ? " hx" : "") +
              (wv != null ? " hw" : "");
            const sig = `${peCls}|${tagTxt}|${oldDrainText}|${accStr}|${xStr}|${wStr}|${prStr}|${chkStr}|${dirVal}`;
            const peIdx = r * 8 + c;
            if (peCache[peIdx] !== sig) {
              peCache[peIdx] = sig;
              el.className = peCls;
              ptag.textContent = tagTxt;
              ptag.className = tagCls;
              oldPill.textContent = oldDrainText;
              oldPill.className = "old-drain" + (oldDrainText ? " show" : "");
              accEl.textContent = accStr;
              accEl.style.fontSize =
                accStr.length >= 7 ? "0.66rem" : accStr.length >= 5 ? "0.82rem" : "";
              mid[0].textContent = xStr;
              mid[1].textContent = wStr;
              mid[2].textContent = prStr;
              chkEl.textContent = chkStr;
              dirEl.textContent = dirVal.toString(2).padStart(4, "0");
              dirEl.className = "dir" + (isFire ? " fire" : dirVal ? " cnt" : "");
            }
          }
        }

        /* Render Row Input Lanes R1..R8 (with Port A cyan circle / Port B orange circle) */
        const pFeeder = pMain; // newest active pass feeding R1..R8 and KL
        for (let r = 0; r < 8; r++) {
          const R = RL[r];
          const askA = readsA.some((o) => o.r === r);
          const askB = readsB.some((o) => o.r === r);
          let slots = [];
          let on = false;
          let landed = false;

          /* Check active passes (preferring pMain if it has bytes in lane r, else pOld) */
          for (let pi = actPasses.length - 1; pi >= 0; pi--) {
            const p = actPasses[pi];
            const tt = g - p.G - 2;
            const l = p.lines[r];
            if (!l) continue;
            const n = tt - r + 1;
            const LL = p.L;
            if (n >= 0 && n < p.job.K * LL) {
              on = true;
              const i = Math.floor(n / LL);
              const q = n % LL;
              const a = (l.R + i) * p.STR + l.C0 + q;
              const hb = a % 4;
              const cnt = Math.min(4 - hb, p.Lr - q);
              const by = (ad) => {
                const rr = Math.floor(ad / p.STR);
                const cc = ad % p.STR;
                return rr < p.job.N && cc < p.job.N ? p.job.X[rr][cc] : 0;
              };
              if (q === 0 && hb > 0) {
                for (let s = 0; s < 4; s++)
                  slots[s] = {
                    v: by(a - hb + s),
                    k: s >= hb && s < hb + cnt ? "x" : "junk",
                  };
              } else {
                for (let s = 0; s < 4 - hb; s++)
                  slots[s] = { v: by(a + s), k: s < cnt ? "x" : "junk" };
              }
              const landList = p.reads.get(tt - 1) || [];
              if (landList.some((o) => o.r === r)) landed = true;
              break;
            }
          }
          if (!on && pFeeder && pFeeder.lines[r]) on = true;

          R.className =
            "lane r" +
            (on ? "" : " off") +
            (slots.some((o) => o && o.k === "x") ? " hx" : "") +
            (landed ? " ld" : "");
          R.children[0].className =
            "lbl" + (askA ? " rdA" : askB ? " rdB" : "");
          for (let k = 0; k < 4; k++) {
            const o = slots[3 - k];
            const ch = R.children[k + 1];
            ch.className = "ch" + (o ? " " + o.k : "");
            ch.textContent = o ? o.v : "";
          }
        }

        /* Render Kernel Registers KL[0..7] + CIRCLE around K0 when requesting kernel word! */
        KRLBL.className = "klbl" + (activeKRead ? " rd" : "");
        const gs = [];
        for (let c = 0; c < 8; c++) {
          const kEl = KL[c];
          let on = false;
          let open = false;
          let inr = false;
          let vals = [];
          let c1 = 0;
          let c2 = 0;

          if (pFeeder) {
            const tt = g - pFeeder.G - 2;
            const K = pFeeder.job.K;
            const LL = pFeeder.L;
            on = c < pFeeder.wmax;
            const mh = tt - pFeeder.dly(c) + 1;
            inr = mh >= 0 && mh < pFeeder.klen;
            const pm = inr ? mh % LL : 0;
            if (on) {
              if (c === 0) {
                if (inr) {
                  const i = Math.floor(mh / LL);
                  const kh =
                    pm < K ? i * K + pm : i + 1 < K ? (i + 1) * K : -1;
                  if (kh >= 0) {
                    for (
                      let b = kh;
                      b <= Math.min(4 * Math.floor(kh / 4) + 3, K * K - 1);
                      b++
                    ) {
                      vals.push(pFeeder.job.W[Math.floor(b / K)][b % K]);
                    }
                  }
                }
              } else {
                vals.push(pFeeder.wval(mh), pFeeder.wval(mh + 1));
              }
            }
            open = on && inr && pm < K;
            c1 = on && inr && pm < K ? K - 1 - pm : K - 1;
            c2 = on && inr && pm >= K ? LL - pm : 0;
          }

          gs[c] = open;
          const sl = kEl.children[1].children;
          const ns = sl.length;
          for (let s = 0; s < ns; s++) {
            const v = vals[ns - 1 - s];
            sl[s].className = "ch" + (v != null ? " w" : "");
            sl[s].textContent = v != null ? v : "";
          }
          const gate = kEl.children[2];
          gate.className =
            "gate" +
            (on ? (open ? " open" : inr ? " closed" : " idle") : " off");
          const bs = gate.querySelectorAll("b");
          bs[0].textContent = c1.toString(2).padStart(4, "0");
          bs[1].textContent = c2.toString(2).padStart(4, "0");
          kEl.className =
            "kc" +
            (c ? " m" : "") +
            (c === 0 && activeKLand ? " kld" : "") +
            (open ? " hw" : "") +
            (on ? "" : " off") +
            (c > 0 && gs[c - 1] ? " xf" : "");
        }

        /* Top-left SRAM summary box */
        const paTxt = readsA.length
          ? readsA.map((o) => `U${o.physUnit}·W${o.wordInRow}→R${o.r + 1}`).join(" ")
          : "–";
        const pbTxt = readsB.length
          ? readsB.map((o) => `U${o.physUnit}·W${o.wordInRow}→R${o.r + 1}`).join(" ")
          : "–";
        const krTxt = activeKRead
          ? `Q${activeKRead.qtr}·KW${activeKRead.wordInQtr}→K0`
          : "–";
        MEM.innerHTML = `<b>SRAM Requests</b><br>PA: ${paTxt}<br>PB: ${pbTxt}<br>K: ${krTxt}`;

        /* Multiplexer + Scalers + Shifters + Word Register */
        let md = 0;
        let scEn = 0;
        let shEn = 0;
        let g1 = null;
        let g2 = null;
        let g3 = null;

        if (pMux) {
          const q = g - pMux.G - pMux.Td - pMux.W;
          md = muxDir(q);
          scEn = (md >> 4) & 1;
          shEn = (muxDir(q - 1) >> 4) & 1;
          const findG = (e) => pMux.gr.find((x) => x.e === e);
          g1 = q >= 1 ? findG(q) : null;
          g2 = q >= 2 ? findG(q - 1) : null;
          g3 = q >= 3 ? findG(q - 2) : null;
        }

        const isTrigHit = OPT.dirOverlap && md === OPT.dirTrig && md !== 0;
        MUX.className =
          "mux " +
          (md === 0 ? "idle" : md < 16 ? "cnt" : md < 24 ? "c1" : "c2") +
          (isTrigHit ? " trig" : "");
        const mdBin = md.toString(2).padStart(5, "0");
        MUX_B.textContent = mdBin;
        MUX_S.textContent = isTrigHit
          ? `⚡ TRIGGER (${mdBin}) — R1 starts next pass NOW!`
          : md === 0
            ? "idle"
            : md < 16
              ? `P${pMux.passIdx + 1} end-of-kernel counting`
              : md < 24
                ? `P${pMux.passIdx + 1} passing columns 1–4`
                : `P${pMux.passIdx + 1} passing columns 5–8`;
        MUX_LED.className = "led" + (scEn ? " on" : "");
        ENW.classList.toggle("on", !!scEn);
        BUSA.forEach((e, c) =>
          e.classList.toggle(
            "on",
            !!g1 && g1.valid && g1.h === c >> 2 && !g1.bytes[c & 3].pad,
          ),
        );
        BUSB.forEach((e, c) =>
          e.classList.toggle("on", !!g1 && g1.valid && !g1.bytes[c].pad),
        );

        const drawUnit = (u, grObj, c, topFn, valFn, en, isSh) => {
          const ok = !!grObj && grObj.valid && !grObj.bytes[c].pad;
          const sq = u.querySelector(".sq");
          u.querySelector("i").textContent = ok ? topFn(grObj.bytes[c]) : "";
          sq.textContent = ok ? valFn(grObj.bytes[c]) : "";
          sq.className =
            "sq" +
            (ok ? " fil" : "") +
            (ok && isSh && grObj.bytes[c].sat ? " sat" : "");
          u.className =
            "u " +
            (isSh ? "sh" : "sc") +
            (ok ? " new" : grObj && grObj.valid ? " pdc" : "") +
            (en ? " en" : "");
        };
        for (let c = 0; c < 4; c++) {
          drawUnit(SC[c], g1, c, (b) => "acc " + b.acc, (b) => b.R, scEn, false);
          drawUnit(SH[c], g2, c, (b) => "in " + b.R, (b) => b.v, shEn, true);
        }
        WB.forEach((u, c) => {
          const b = g3 && g3.valid ? g3.bytes[c] : null;
          const sq = u.querySelector(".sq");
          sq.textContent = b ? b.v : "";
          sq.className = "sq" + (b ? (b.pad ? " pd" : " fil") : "");
          u.className = "bc" + (b ? " new" : "");
        });
        $("wa").textContent = g3 && g3.valid ? "→ W" + (g3.addr + 1) : "";

        /* Update Array Metrics */
        $("m-pass").textContent = !actPasses.length
          ? "Idle"
          : isOverlap
            ? `P${pOld.passIdx + 1} + P${pMain.passIdx + 1}`
            : `P${pMain.passIdx + 1} / ${PLAN.jobPlans[pMain.jobIdx].PS.length}`;
        $("s-pass").textContent = !actPasses.length
          ? "Waiting for Phase 3 (or draining in Phase 4)"
          : isOverlap
            ? `⚡ OVERLAPPED: P${pOld.passIdx + 1} draining + P${pMain.passIdx + 1} computing in parallel!`
            : `${pMain.label} · local cycle ${g - pMain.G}`;
        $("arrStatus").textContent = isOverlap
          ? `⚡ Dual-Pass Overlap Active (P${pOld.passIdx + 1} drain ∥ P${pMain.passIdx + 1} compute)`
          : pMain
            ? `Job ${pMain.jobIdx + 1} · ${pMain.label}`
            : "Systolic Array Idle";

        $("m-pe").textContent = `${macsNow} / ${activePECount || 64}`;
        $("s-pe").textContent = activePECount
          ? `${Math.round((100 * macsNow) / activePECount)}% active PEs computing MACs`
          : "No active PEs this cycle";

        const totInRd = readsA.length + readsB.length;
        $("m-mem").textContent = `${totInRd} / 2 in · ${activeKRead ? 1 : 0} / 1 kern`;
        $("s-mem").textContent = `PA:${readsA.length} · PB:${readsB.length}`;

        $("m-dir").textContent = mdBin;
        $("s-dir").textContent = isTrigHit
          ? `⚡ Matches trigger ${OPT.dirTrig.toString(2).padStart(5, "0")}!`
          : `Trigger = ${OPT.dirOverlap ? OPT.dirTrig.toString(2).padStart(5, "0") : "OFF"}`;
      }

      /* ---- SECTION 4: 1 KB OUTPUT MEMORY (HIDPI CANVAS) & PHASE 4 OUTPUT STREAMER ---- */
      function lastOEBefore(g) {
        let lo = 0;
        let hi = PLAN.allOE.length - 1;
        let ans = -1;
        while (lo <= hi) {
          const mid = (lo + hi) >> 1;
          if (PLAN.allOE[mid].gt <= g) {
            ans = mid;
            lo = mid + 1;
          } else hi = mid - 1;
        }
        return ans;
      }

      let lastOMDrawSig = "";
      let lastOMFilledWords = 0;
      function renderOutputMemAndStreamer(g) {
        const oeNow = PLAN.OEg.get(g) || null;
        const lastIdx = lastOEBefore(g);
        const oeLast = lastIdx >= 0 ? PLAN.allOE[lastIdx] : null;

        /* Build exact delta signature: skip 1,024-cell canvas redraw when nothing wrote or read! */
        let wrCount = 0;
        let wrNowKey = "";
        for (let a = 0; a < 256; a++) {
          const list = PLAN.MWL[a];
          if (!list.length) continue;
          for (let i = list.length - 1; i >= 0; i--) {
            if (list[i].gtW <= g) {
              wrCount++;
              if (list[i].gtW === g) wrNowKey += a + ",";
              break;
            }
          }
        }
        const rdNowKey = oeNow && oeNow.kind === "r" ? `${oeNow.mr},${oeNow.w}` : "";
        const omSig = `${wrCount}|${lastIdx}|${wrNowKey}|${rdNowKey}`;
        let filledWords = lastOMFilledWords;
        if (omSig !== lastOMDrawSig) {
          lastOMDrawSig = omSig;
          filledWords = 0;
          const ctx = omCtx;
          ctx.fillStyle = PAL.bg;
          ctx.fillRect(0, 0, O_LW, O_LH);
          ctx.textBaseline = "middle";

          for (let ln = 0; ln < 16; ln++) {
            const y = 3 + ln * O_CH;
            ctx.font = "600 9px system-ui, sans-serif";
            ctx.textAlign = "right";
            ctx.fillStyle = PAL.mut;
            ctx.fillText("r" + ln, O_LX - 4, y + O_CH * 0.5);

            ctx.font = "500 8.5px ui-monospace, SFMono-Regular, monospace";
            ctx.textAlign = "center";
            for (let w = 0; w < 16; w++) {
              const a = ln * 16 + w;
              const list = PLAN.MWL[a];
              let rec = null;
              for (let i = list.length - 1; i >= 0; i--) {
                if (list[i].gtW <= g) {
                  rec = list[i];
                  break;
                }
              }
              const x0 = O_LX + w * 4 * O_CW;
              if (!rec) {
                ctx.fillStyle = PAL.card;
                ctx.fillRect(x0 + 0.5, y + 0.5, 4 * O_CW - 1, O_CH - 1.5);
              } else {
                filledWords++;
                const sent = rec.gtR != null && rec.gtR <= g;
                const nw = rec.gtW === g;
                const rd = rec.gtR === g;
                for (let b = 0; b < 4; b++) {
                  const x = x0 + b * O_CW;
                  const bo = rec.b[b];
                  ctx.fillStyle = nw
                    ? PAL.onbg
                    : rd
                      ? "rgba(249, 115, 22, 0.38)"
                      : bo.pad || sent
                        ? PAL.off
                        : PAL.xb;
                  ctx.fillRect(x + 0.5, y + 0.5, O_CW - 1, O_CH - 1.5);
                  ctx.fillStyle = nw
                    ? PAL.on
                    : rd
                      ? "#ffffff"
                      : bo.pad || sent
                        ? PAL.mut
                        : PAL.xf;
                  ctx.fillText(String(bo.v), x + O_CW * 0.5, y + O_CH * 0.53);
                }
                if (nw || rd) {
                  ctx.strokeStyle = rd ? "#f97316" : PAL.on;
                  ctx.lineWidth = 2.2;
                  ctx.strokeRect(x0 + 1, y + 1, 4 * O_CW - 2, O_CH - 2.5);
                }
              }
              ctx.strokeStyle = PAL.ac;
              ctx.lineWidth = 0.85;
              ctx.beginPath();
              ctx.moveTo(x0 + 0.5, y + 0.5);
              ctx.lineTo(x0 + 0.5, y + O_CH - 1);
              ctx.stroke();
            }
          }
          /* Red half-divider between row 7 and row 8 */
          ctx.strokeStyle = "#ef4444";
          ctx.lineWidth = 2.5;
          ctx.beginPath();
          ctx.moveTo(O_LX, 3 + 8 * O_CH - 0.5);
          ctx.lineTo(O_LX + 64 * O_CW, 3 + 8 * O_CH - 0.5);
          ctx.stroke();
          lastOMFilledWords = filledWords;
        }

        if (oeNow) {
          const rdBytes =
            oeNow.kind === "r"
              ? Array.from({ length: 4 }, (_, i) =>
                  i < oeNow.vb ? oeNow.valid[i] : { v: 0 },
                )
              : null;
          setSlotWord($("oRdWord"), rdBytes, "q-w", false);
          setSlotWord($("oCarryReg"), oeNow.ra, "q-r", false);
          setSlotWord($("oOutWord"), oeNow.lo, "q-g", true);
        } else {
          setSlotWord($("oRdWord"), null, "");
          setSlotWord($("oCarryReg"), oeLast ? oeLast.ra : null, "q-r", false);
          setSlotWord($("oOutWord"), oeLast ? oeLast.lo : null, "q-g", true);
        }

        const totOutWords = PLAN.totOutWords;
        const sentSoFar = oeLast ? oeLast.globalSent : 0;
        $("oProg").textContent = `${sentSoFar} / ${totOutWords} words`;
        $("m-om").textContent = `${sentSoFar} / ${totOutWords} out`;
        $("s-om").textContent = oeNow
          ? `Streaming J${oeNow.jobIdx + 1} (${oeNow.kind === "f" ? "flush" : `row ${oeNow.R} W${oeNow.w}`})`
          : `${filledWords} words in output SRAM`;
        $("oStatus").textContent = oeNow
          ? `Streaming J${oeNow.jobIdx + 1} · word ${oeNow.cnt}/${oeNow.OT}`
          : sentSoFar === totOutWords && totOutWords > 0
            ? "All output words streamed!"
            : "Waiting for completed 8-row block";
      }

      /* =====================================================================
         8. NAVIGATION, 60 FPS rAF PLAYBACK & REBUILD
         ===================================================================== */
      function resetRenderCaches() {
        SIM_K_G = -2;
        SIM_K_IDX = 0;
        SIM_K_WORDS.fill(null);
        SIM_K_OWNER = [-1, -1, -1, -1];
        lastKDrawSig = "";
        lastOMDrawSig = "";
        lastOMFilledWords = 0;
        lastUDrawSig = ["", ""];
        uBaseVer = [0, 0];

        SIM_I_G = -2;
        SIM_I_IDX = 0;
        SIM_I_WORDS.fill(null);
        SIM_I_OWNER = [-1, -1];
        SIM_I_LASTCLR = [-1, -1];
        clearUnitBase(0);
        clearUnitBase(1);

        peCache.fill("");
        slotCache = new WeakMap();
      }

      function rebuildSchedule(keepG = false) {
        stopPlay();
        PLAN = compileSchedule(JOBS, OPT);
        BASE_PLAN = compileSchedule(JOBS, {
          earlyPhase3: false,
          dirOverlap: false,
          dirTrig: 19,
          rowAgg: false,
          multiJob: false,
        });

        resetRenderCaches();
        $("sl").max = PLAN.lastG;
        renderQueueBar();
        renderSummaryBanner();
        renderGantt();
        goGlobal(keepG ? Math.min(CUR_G, PLAN.lastG) : 0);
      }

      function goGlobal(g) {
        renderCycle(g);
      }

      function jumpPhase(delta) {
        stopPlay();
        const starts = [
          ...new Set(PLAN.phases.map((p) => p.startG)),
        ].sort((a, b) => a - b);
        if (delta > 0) {
          const next = starts.find((s) => s > CUR_G);
          goGlobal(next != null ? next : PLAN.lastG);
        } else {
          let prev = 0;
          for (const s of starts) {
            if (s < CUR_G) prev = s;
            else break;
          }
          goGlobal(prev);
        }
      }

      let RAF_ID = null;
      let RAF_LAST = 0;
      let RAF_ACC = 0;

      function stopPlay() {
        if (RAF_ID != null) {
          cancelAnimationFrame(RAF_ID);
          RAF_ID = null;
        }
        TIMER = null;
        document.body.classList.remove("playing");
        $("play").textContent = "▶ Play";
      }

      function togglePlay() {
        if (RAF_ID != null) {
          stopPlay();
          return;
        }
        if (CUR_G >= PLAN.lastG) goGlobal(0);
        document.body.classList.add("playing");
        $("play").textContent = "⏸ Pause";
        TIMER = 1;
        RAF_LAST = performance.now();
        RAF_ACC = 0;

        const tick = (now) => {
          if (RAF_ID == null) return;
          const dt = Math.min(100, now - RAF_LAST);
          RAF_LAST = now;
          const msPerCyc = +$("spd").value;
          RAF_ACC += dt;
          if (RAF_ACC >= msPerCyc) {
            const steps = Math.max(1, Math.floor(RAF_ACC / msPerCyc));
            RAF_ACC -= steps * msPerCyc;
            const nextG = Math.min(PLAN.lastG, CUR_G + steps);
            goGlobal(nextG);
            if (nextG >= PLAN.lastG) {
              stopPlay();
              return;
            }
          }
          RAF_ID = requestAnimationFrame(tick);
        };
        RAF_ID = requestAnimationFrame(tick);
      }

      /* =====================================================================
         9. .IN / .EXP IMPORTER (MULTI-JOB NATIVE!)
         ===================================================================== */
      function unpackWords(words, count) {
        const bytes = [];
        for (let i = 0; i < words.length && bytes.length < count; i++) {
          const v = parseInt(words[i], 16) >>> 0;
          for (let b = 0; b < 4 && bytes.length < count; b++)
            bytes.push((v >>> (8 * b)) & 0xff);
        }
        return bytes;
      }

      function parseInFile(text) {
        const lines = text
          .split(/\r?\n/)
          .map((l) => l.trim())
          .filter((l) => l && !l.startsWith("#") && !l.startsWith("//"));
        const jobs = [];
        let i = 0;
        while (i < lines.length) {
          const tok = lines[i].split(/\s+/);
          if (tok[0] === "job" && tok.length >= 5) {
            const jN = +tok[1];
            const jK = +tok[2];
            const jM = +tok[3];
            const jS = +tok[4];
            const kWords = Math.ceil((jK * jK) / 4);
            const iWords = Math.ceil((jN * jN) / 4);
            const kHex = lines.slice(i + 1, i + 1 + kWords);
            const iHex = lines.slice(i + 1 + kWords, i + 1 + kWords + iWords);
            if (kHex.length < kWords || iHex.length < iWords)
              throw new Error(`Job ${jobs.length}: truncated hex words`);
            const kBytes = unpackWords(kHex, jK * jK);
            const iBytes = unpackWords(iHex, jN * jN);
            const W = Array.from({ length: jK }, (_, r) =>
              kBytes.slice(r * jK, (r + 1) * jK),
            );
            const X = Array.from({ length: jN }, (_, r) =>
              iBytes.slice(r * jN, (r + 1) * jN),
            );
            const g = computeGolden(X, W, jN, jK, jM, jS);
            jobs.push({ N: jN, K: jK, M: jM, s: jS, X, W, ...g });
            i += 1 + kWords + iWords;
          } else {
            i++;
          }
        }
        if (!jobs.length) throw new Error("No 'job N K M s' entries found");
        return jobs;
      }

      function parseExpFile(text) {
        const lines = text
          .split(/\r?\n/)
          .map((l) => l.trim())
          .filter((l) => l);
        const map = new Map();
        let i = 0;
        while (i < lines.length) {
          const tok = lines[i].split(/\s+/);
          if (tok[0] === "job" && tok.length >= 12) {
            const idx = +tok[1];
            const wc = +tok[11];
            map.set(idx, lines.slice(i + 1, i + 1 + wc));
            i += 1 + wc;
          } else i++;
        }
        return map;
      }

      function verifyExpAll() {
        if (!IMP_EXP) return;
        let okJobs = 0;
        let badPix = 0;
        JOBS.forEach((j, idx) => {
          if (!IMP_EXP.has(idx)) return;
          const expBytes = unpackWords(IMP_EXP.get(idx), j.S * j.S);
          let bad = 0;
          for (let r = 0; r < j.S; r++)
            for (let c = 0; c < j.S; c++)
              if (j.qO[r][c] !== expBytes[r * j.S + c]) bad++;
          if (bad === 0) okJobs++;
          badPix += bad;
        });
        $("impStatus").textContent =
          badPix === 0
            ? `Loaded ${IMP_NAME} (${JOBS.length} job${JOBS.length > 1 ? "s" : ""}) · ✅ .exp PASS (${okJobs}/${JOBS.length} jobs)`
            : `Loaded ${IMP_NAME} · ❌ .exp FAIL (${badPix} pixel mismatches)`;
      }

      /* =====================================================================
         10. EVENT WIRING
         ===================================================================== */
      function updateActiveJobConfig(reRandomize) {
        const j = JOBS[EDIT_JOB];
        const newN = Math.max(2, Math.min(64, Math.round(+$("n").value) || 8));
        const newK = Math.max(2, Math.min(16, newN, Math.round(+$("k").value) || 3));
        const newM = Math.max(1, Math.min(255, Math.round(+$("cm").value) || 1));
        const newS = Math.max(0, Math.min(31, Math.round(+$("cs").value) || 0));
        if (reRandomize || newN !== j.N || newK !== j.K) {
          JOBS[EDIT_JOB] = makeRandomJob(newN, newK, newM, newS, 255);
        } else {
          j.M = newM;
          j.s = newS;
          Object.assign(j, computeGolden(j.X, j.W, j.N, j.K, j.M, j.s));
        }
        buildMatrices();
        rebuildSchedule(false);
      }

      $("n").onchange = $("k").onchange = () => updateActiveJobConfig(true);
      $("cm").onchange = $("cs").onchange = () => updateActiveJobConfig(false);

      $("rnd255").onclick = () => {
        const j = JOBS[EDIT_JOB];
        JOBS[EDIT_JOB] = makeRandomJob(j.N, j.K, j.M, j.s, 255);
        buildMatrices();
        rebuildSchedule(false);
      };
      $("rnd").onclick = () => {
        const j = JOBS[EDIT_JOB];
        JOBS[EDIT_JOB] = makeRandomJob(j.N, j.K, j.M, j.s, 9);
        buildMatrices();
        rebuildSchedule(false);
      };
      $("addJob").onclick = () => {
        const j = JOBS[EDIT_JOB];
        JOBS.push(makeRandomJob(j.N, j.K, j.M, j.s, 255));
        EDIT_JOB = JOBS.length - 1;
        buildMatrices();
        rebuildSchedule(false);
      };

      /* Option toggles */
      $("optEarly").onchange = () => {
        OPT.earlyPhase3 = $("optEarly").checked;
        rebuildSchedule(true);
      };
      $("optRowAgg").onchange = () => {
        OPT.rowAgg = $("optRowAgg").checked;
        rebuildSchedule(false);
      };
      $("optMulti").onchange = () => {
        OPT.multiJob = $("optMulti").checked;
        rebuildSchedule(true);
      };
      $("optDir").onchange = () => {
        OPT.dirOverlap = $("optDir").checked;
        $("dirTrig").disabled = !OPT.dirOverlap;
        rebuildSchedule(true);
      };

      function parseDirInput() {
        const raw = $("dirTrig").value.trim();
        const valid = /^[01]{5}$/.test(raw);
        const val = valid ? parseInt(raw, 2) : -1;
        const inRange = valid && val >= 9 && val <= 31;
        $("dirTrig").classList.toggle("bad", !inRange);
        if (!inRange) {
          $("dirInfo").textContent = "(use 01001–11111)";
          return;
        }
        OPT.dirTrig = val;
        const q = val - 15;
        const mCol5 = q - 3; // margin at col 5 (1-indexed): q=4 -> +1!
        $("dirInfo").textContent =
          `(${val} · q=${q} · ${mCol5 >= 1 ? `safe +${mCol5}` : mCol5 === 0 ? "0-gap" : `clash ${mCol5}`})`;
        rebuildSchedule(true);
      }
      $("dirTrig").oninput = parseDirInput;

      /* Presets */
      function loadPreset(list, label) {
        JOBS = list.map(([n, k, m, s]) => makeRandomJob(n, k, m, s, 255));
        EDIT_JOB = 0;
        IMP_EXP = null;
        $("impExp").style.display = "none";
        $("impStatus").textContent = label;
        buildMatrices();
        rebuildSchedule(false);
      }
      $("preP1").onclick = () => loadPreset([[16, 3, 1, 0]], "Preset: 16×16 K=3");
      $("pre40").onclick = () =>
        loadPreset([[40, 7, 155, 20]], "Preset: 40×40 K=7 (Unit 0/1 parallel)");
      $("pre64").onclick = () => {
        OPT.rowAgg = true;
        $("optRowAgg").checked = true;
        loadPreset(
          [[64, 16, 138, 22]],
          "Preset: 64×64 K=16 (Row Aggregation saves 5 full passes!)",
        );
      };
      $("pre2x64").onclick = () =>
        loadPreset(
          [
            [64, 3, 129, 17],
            [64, 16, 138, 22],
          ],
          "Preset: 2-Job 64×64 (Unit 0 reused after 4 block rows + Q0/Q1 Kernel)",
        );
      $("pre3mix").onclick = () =>
        loadPreset(
          [
            [16, 2, 176, 16],
            [40, 7, 155, 20],
            [16, 3, 1, 0],
          ],
          "Preset: 3-Job Mix (Q0→Q1→Q2 Kernel + Unit ping-pong & reuse)",
        );

      /* Transport buttons */
      $("first").onclick = () => {
        stopPlay();
        goGlobal(0);
      };
      $("last").onclick = () => {
        stopPlay();
        goGlobal(PLAN.lastG);
      };
      $("prevPh").onclick = () => jumpPhase(-1);
      $("nextPh").onclick = () => jumpPhase(+1);
      $("back").onclick = () => {
        stopPlay();
        goGlobal(CUR_G - 1);
      };
      $("fwd").onclick = () => {
        stopPlay();
        goGlobal(CUR_G + 1);
      };
      $("play").onclick = togglePlay;
      let slRaf = null;
      $("sl").oninput = () => {
        stopPlay();
        const target = +$("sl").value;
        if (slRaf == null) {
          slRaf = requestAnimationFrame(() => {
            slRaf = null;
            goGlobal(+$("sl").value);
          });
        }
      };
      $("spd").onchange = () => {
        if (TIMER) {
          stopPlay();
          togglePlay();
        }
      };
      $("passJump").onchange = () => {
        const v = $("passJump").value;
        if (v !== "") {
          stopPlay();
          goGlobal(+v);
          $("passJump").value = "";
        }
      };

      /* Theme toggle */
      $("theme").onclick = () => {
        const order = ["golden", "dark", "light"];
        const labels = { golden: "✨ Golden", dark: "🌙 Dark", light: "☀ Light" };
        const r = document.documentElement;
        const nxt = order[(order.indexOf(r.dataset.theme) + 1) % order.length];
        r.dataset.theme = nxt;
        $("theme").textContent = labels[nxt];
        refreshPalette();
        resetRenderCaches();
        renderCycle(CUR_G);
      };

      /* Keyboard shortcuts */
      document.addEventListener("keydown", (e) => {
        if (e.target.tagName === "INPUT" || e.target.tagName === "SELECT") return;
        const step = e.shiftKey ? 10 : 1;
        if (e.key === "ArrowRight") {
          stopPlay();
          goGlobal(CUR_G + step);
        } else if (e.key === "ArrowLeft") {
          stopPlay();
          goGlobal(CUR_G - step);
        } else if (e.key === "PageDown" || e.key === "]") {
          e.preventDefault();
          jumpPhase(+1);
        } else if (e.key === "PageUp" || e.key === "[") {
          e.preventDefault();
          jumpPhase(-1);
        } else if (e.code === "Space" && e.target.tagName !== "BUTTON") {
          e.preventDefault();
          togglePlay();
        }
      });

      /* File importers */
      $("impIn").onclick = () => {
        $("inFile").value = "";
        $("inFile").click();
      };
      $("inFile").onchange = (e) => {
        const f = e.target.files[0];
        if (!f) return;
        const reader = new FileReader();
        reader.onload = () => {
          try {
            JOBS = parseInFile(reader.result);
            EDIT_JOB = 0;
            IMP_EXP = null;
            IMP_NAME = f.name;
            $("impExp").style.display = "";
            $("impStatus").textContent =
              `Loaded ${IMP_NAME} (${JOBS.length} job${JOBS.length > 1 ? "s" : ""} pipelined as one unified timeline)`;
            buildMatrices();
            rebuildSchedule(false);
          } catch (err) {
            $("impStatus").textContent = "Import error: " + err.message;
          }
        };
        reader.readAsText(f);
      };
      $("impExp").onclick = () => {
        $("expFile").value = "";
        $("expFile").click();
      };
      $("expFile").onchange = (e) => {
        const f = e.target.files[0];
        if (!f) return;
        const reader = new FileReader();
        reader.onload = () => {
          try {
            IMP_EXP = parseExpFile(reader.result);
            verifyExpAll();
          } catch (err) {
            $("impStatus").textContent = "Verify error: " + err.message;
          }
        };
        reader.readAsText(f);
      };

      /* Boot */
      buildStaticDOM();
      JOBS = [makeRandomJob(12, 3, 77, 9, 255)];
      EDIT_JOB = 0;
      buildMatrices();
      rebuildSchedule(false);
