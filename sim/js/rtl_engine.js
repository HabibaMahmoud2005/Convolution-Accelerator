/* sim/js/rtl_engine.js — 1:1 Cycle-Accurate RTL Model of conv_accel (Base + Overlapped)
 *
 * Pure JS (zero DOM dependencies — testable directly via Node.js).
 * Accurately models:
 *   - input_loader (kernel + row-aligned image carry unpacker, first_unit_done, stall_second)
 *   - kernel_sram (2 banks x 64 words), image_sram (Unit 0 & 1, 32x16 words, concurrent R/W)
 *   - image_reader (single lane-0 counter + delay lines + map_lane row aggregation)
 *   - row_feeder (8 x 32b clock-gated shift lanes)
 *   - kernel_feeder (1-word kbuf prefetch, 2c skew chain, 8x kernel_gate seeds 1,3,5,7,1,3,5,7)
 *   - systolic_array (8x8 OS PEs, 24b acc, 4b Director, operand isolation, depth-1 ICGs)
 *   - output_stage (5b mux_director, 4x 2-stage 33-bit scaler + job_bias, 4x saturating shifter)
 *   - output_sram (1 KB ping-pong) + output_streamer (registered rd, carry repacker, 4-FIFO)
 *   - controller (Base idle-only ready vs. Overlapped pend_* preload, Option 1 GAP_END=10,
 *     Early Phase 3, Bottom-Row Aggregation)
 */
(function (root) {
  const KERNEL_TAG = 0xff;
  const IDLE_BUS = 0xff0000;
  const GATE_SEEDS = [1, 3, 5, 7, 1, 3, 5, 7];
  const K_WORDS_LUT = {
    2: 1, 3: 3, 4: 4, 5: 7, 6: 9, 7: 13, 8: 16,
    9: 21, 10: 25, 11: 31, 12: 36, 13: 43, 14: 49, 15: 57, 16: 64
  };

  function mapLane(lane, ah) {
    if (ah === 1) return { grp: lane, sub: 0 };
    if (ah === 2) return { grp: lane >> 1, sub: lane & 1 };
    if (ah === 3) return lane >= 3 ? { grp: 1, sub: lane - 3 } : { grp: 0, sub: lane };
    if (ah === 4) return { grp: (lane >> 2) & 1, sub: lane & 3 };
    return { grp: 0, sub: lane };
  }

  function aggSr(cnt, h) {
    if (h === 1) return cnt;
    if (h === 2) return cnt * 2;
    if (h === 3) return cnt * 3;
    if (h === 4) return cnt * 4;
    return 8;
  }

  // Exact 33-bit gold convolution matching model/gold.py
  function computeGold(job) {
    const { N, K, M, s, kernel, image } = job;
    const S = N - K + 1;
    const bias = s === 0 ? 0n : (1n << BigInt(s - 1));
    const shift = BigInt(s);
    const Mb = BigInt(M);
    const outPixels = new Uint8Array(S * S);
    const outAcc = new Uint32Array(S * S);

    for (let r = 0; r < S; r++) {
      for (let c = 0; c < S; c++) {
        let acc = 0;
        for (let i = 0; i < K; i++) {
          for (let j = 0; j < K; j++) {
            acc += image[(r + i) * N + (c + j)] * kernel[i * K + j];
          }
        }
        outAcc[r * S + c] = acc;
        const scaled = BigInt(acc) * Mb + bias;
        const val = scaled >> shift;
        outPixels[r * S + c] = val > 255n ? 255 : Number(val);
      }
    }

    const nWords = Math.ceil((S * S) / 4);
    const outWords = new Uint32Array(nWords);
    for (let w = 0; w < nWords; w++) {
      let word = 0;
      for (let b = 0; b < 4; b++) {
        const idx = w * 4 + b;
        if (idx < S * S) word |= (outPixels[idx] << (8 * b));
      }
      outWords[w] = word >>> 0;
    }
    return { S, outPixels, outAcc, outWords };
  }

  function packStreamWords(arr) {
    const nWords = Math.ceil(arr.length / 4);
    const words = new Uint32Array(nWords);
    for (let w = 0; w < nWords; w++) {
      let val = 0;
      for (let b = 0; b < 4; b++) {
        const idx = w * 4 + b;
        if (idx < arr.length) val |= (arr[idx] & 0xff) << (8 * b);
      }
      words[w] = val >>> 0;
    }
    return words;
  }

  class ConvAccelSim {
    constructor(jobs, opts = {}) {
      this.overlapped = Boolean(opts.overlapped);
      this.stallOutPct = Number(opts.stallOutPct || 0);
      this.stallInPct = Number(opts.stallInPct || 0);
      this.jobs = jobs.map((j, idx) => {
        const gold = computeGold(j);
        const kWords = packStreamWords(j.kernel);
        const iWords = packStreamWords(j.image);
        const inStream = new Uint32Array(kWords.length + iWords.length);
        inStream.set(kWords, 0);
        inStream.set(iWords, kWords.length);
        return {
          ...j,
          idx,
          gold,
          inStream,
          kWordCount: kWords.length,
          iWordCount: iWords.length,
        };
      });
      this.reset();
    }

    reset() {
      this.cycle = 0;
      this.rngState = 0x1234567;

      // Testbench stimulus state
      this.tbJobIdx = 0;
      this.tbWordIdx = 0;
      this.tbSending = false;
      this.tbDoneCount = 0;
      this.tbAcceptCycles = this.jobs.map(() => -1);
      this.tbDoneCycles = this.jobs.map(() => -1);
      this.tbOutWords = this.jobs.map(() => []);
      this.tbCurOutJob = 0;
      this.tbMismatches = 0;

      // SRAMs
      this.ksram = new Uint32Array(256);
      this.isram = [new Uint32Array(512), new Uint32Array(512)];
      this.osram = new Uint32Array(256);
      this.ksramRdData = 0;
      this.isramRd0Data = 0;
      this.isramRd1Data = 0;
      this.isramRd0UnitQ = 0;
      this.isramRd1UnitQ = 0;
      this.osramRdData = 0;

      // Controller state
      this.ctrl = {
        run_state: 0, // 0=IDLE, 1=RUN, 2=FLUSH
        ready: 0,
        start_pass: 0,
        job_K: 2, job_M: 0, job_s: 0, job_bias: 0n,
        out_size: 1, nb_m1: 0, last_sz: 1,
        pass_base_unit: 0, pass_k_bank: 0,
        run_two_units: 0, run_u0_ready: 0, run_u1_ready: 0,
        br: 0, bc: 0, issued_all: 0, inflight: 0,
        wbr: 0, wbc: 0, pv: 0, freed: 0,
        since_end: 31, ir_reads_first: 0,
        pend_valid: 0, pend_K: 2, pend_M: 0, pend_s: 0, pend_bias: 0n,
        pend_S: 1, pend_nb_m1: 0, pend_last_sz: 1,
        pend_base_unit: 0, pend_two_units: 0, pend_k_bank: 0,
        pend_u0_ready: 0, pend_u1_ready: 0,
        load_active: 0, load_for_run: 0,
      };

      // input_loader
      this.loader = {
        state: 0, // 0=IDLE, 1=KERNEL, 2=IMAGE
        img_N_m1: 0, row_words_m1: 0, last_need: 4, last_bmask: 0xf,
        k_words_m1: 0, k_wcnt: 0, base_unit_q: 0, k_bank_q: 0,
        cur_row: 0, cur_word: 0, row_last_q: 0, last_row_q: 0,
        carry_buf: 0, carry_cnt: 0,
        k_wr_en: 0, k_wr_addr: 0, k_wr_data: 0,
        img_wr_en: 0, img_wr_unit: 0, img_wr_addr: 0, img_wr_data: 0,
        first_unit_done: 0, load_done: 0,
      };

      // image_reader
      this.ir = {
        r0_q: 0, c0w_q: 0, rows_q: 0, rows_prev: 0, pass_id: 0,
        k_q: 0, lr_q: 0, l_q: 0, base_unit_q: 0, agg_h_q: 0,
        run: 0, i_cnt: 0, q_cnt: 0,
        act_d: new Array(9).fill(0),
        pid_d: new Array(9).fill(0),
        rdw_d: new Array(7).fill(0),
        i_d: new Array(7).fill(0),
        qw_d: new Array(7).fill(0),
        rd0_en: 0, rd0_unit: 0, rd0_addr: 0, rd0_lane: 0,
        rd1_en: 0, rd1_unit: 0, rd1_addr: 0, rd1_lane: 4,
        ld0_en: 0, ld0_row: 0, ld1_en: 0, ld1_row: 4,
        shift_en: new Array(8).fill(0),
      };

      // row_feeder
      this.rfeeder = new Uint32Array(8);

      // kernel_feeder + 8x kernel_gate
      this.kf = {
        run_active: 0, start_armed: 0, k_rd_en: 0, k_rd_addr: 0, k_rd_pending: 0,
        k_word_cnt: 0, k_bank_q: 0, k_total_words: 0,
        latched_K: 0, latched_gap: 0, latched_cols: 0,
        kreg0: 0, kreg0_cnt: 0, kbuf: 0, kbuf_v: 0,
        start_col0_reg: 0,
        st_pipe0: new Array(8).fill(0),
        st_pipe1: new Array(8).fill(0),
        w_pipe0: new Array(8).fill(0),
        w_pipe1: new Array(8).fill(0),
        gates: GATE_SEEDS.map(seed => ({
          seed, active: 0, in_gap: 0, elem_cnt: 0, gap_cnt: 0, row_cnt: 0
        })),
      };

      // 8x8 Systolic Array PEs
      this.pes = [];
      for (let r = 0; r < 8; r++) {
        const row = [];
        for (let c = 0; c < 8; c++) {
          row.push({ acc: 0, x_out: 0, bus_out: IDLE_BUS, director: 0, lastMac: false, lastDrain: false, lastKValid: false, lastXIn: 0, lastBusIn: IDLE_BUS });
        }
        this.pes.push(row);
      }

      // Output stage
      this.muxDir = 0;
      this.scalers = Array.from({ length: 4 }, () => ({ en_s1: 0, shifter_en: 0, prod_r: 0n, s1_scaled: 0n, lastAcc: 0 }));
      this.shifters = Array.from({ length: 4 }, () => ({ pix_valid: 0, pixel: 0 }));

      // Output streamer
      this.os = {
        cur_row: 0, cur_word: 0, pend: 0, issued_all: 0,
        rd_en: 0, rd_row: 0, rd_word: 0,
        st0_vb: 0, st0_last: 0, st0_blk_end: 0,
        st1_v: 0, st1_vb: 0, st1_last: 0,
        carry_len: 0, carry_data: 0, flush_pend: 0,
        fifo: Array.from({ length: 4 }, () => ({ last: 0, data: 0 })),
        wr_ptr: 0, rd_ptr: 0, count: 0,
        blk_done_r: 0, last_sent_r: 0,
      };

      // Telemetry snapshot
      this.telemetry = {
        activeMacs: 0, gatedAccs: 64, arrayClkEn: 0,
        passCount: 0, lastPassInfo: null,
        sramAct: { kW: 0, kR: 0, i0W: 0, i0A: 0, i0B: 0, i1W: 0, i1A: 0, i1B: 0, oW: 0, oR: 0 },
        lastOutWord: null, lastDone: 0,
      };
      this.timeline = [];
    }

    _rand100() {
      this.rngState = (this.rngState * 1103515245 + 12345) & 0x7fffffff;
      return this.rngState % 100;
    }

    isFinished() {
      return this.tbDoneCount >= this.jobs.length;
    }

    // One exact rising-edge clock step
    step() {
      if (this.isFinished()) return;

      const c = this.ctrl;
      const ld = this.loader;
      const ir = this.ir;
      const kf = this.kf;
      const os = this.os;

      // ---------- Combinational evaluation BEFORE rising edge ----------
      // 1. Testbench inputs (driven on previous negedge)
      const tbStart = (!this.tbSending && this.tbJobIdx < this.jobs.length) ? 1 : 0;
      const curCfgJob = this.jobs[Math.min(this.tbJobIdx, this.jobs.length - 1)];
      const cfgN = tbStart ? curCfgJob.N : 16;
      const cfgK = tbStart ? curCfgJob.K : 2;
      const cfgM = tbStart ? curCfgJob.M : 1;
      const cfgS = tbStart ? curCfgJob.s : 0;

      const inStall = this.stallInPct > 0 && this._rand100() < this.stallInPct;
      const tbInValid = (this.tbSending && !inStall && this.tbWordIdx < this.jobs[this.tbJobIdx].inStream.length) ? 1 : 0;
      const tbInData = tbInValid ? this.jobs[this.tbJobIdx].inStream[this.tbWordIdx] : 0;
      const tbOutReady = (this.stallOutPct > 0 && this._rand100() < this.stallOutPct) ? 0 : 1;

      // 2. Output streamer combinational outputs
      const out_valid = os.count !== 0 ? 1 : 0;
      const head = os.fifo[os.rd_ptr];
      const out_data = out_valid ? head.data : 0;
      const blk_done = os.blk_done_r;
      const last_sent = os.last_sent_r;

      // 3. kernel_feeder w_in & k_end0
      const w_col = [kf.kreg0 & 0xff, kf.w_pipe1[1], kf.w_pipe1[2], kf.w_pipe1[3], kf.w_pipe1[4], kf.w_pipe1[5], kf.w_pipe1[6], kf.w_pipe1[7]];
      const gate_pop = new Array(8).fill(0);
      const gate_active = new Array(8).fill(0);
      const w_in = new Array(8).fill(IDLE_BUS);
      for (let col = 0; col < 8; col++) {
        const g = kf.gates[col];
        gate_active[col] = g.active;
        const req = g.active && !g.in_gap ? 1 : 0;
        gate_pop[col] = req;
        const isLast = req && g.row_cnt === 0 && g.elem_cnt === 0 ? 1 : 0;
        w_in[col] = req ? ((0xff << 16) | (1 << 15) | (isLast << 14) | (g.seed << 10) | (w_col[col] & 0xff)) >>> 0 : IDLE_BUS;
      }
      const k_end0 = ((w_in[0] >>> 16) === 0xff && ((w_in[0] >>> 15) & 1) === 1 && ((w_in[0] >>> 14) & 1) === 1) ? 1 : 0;
      const kf_busy = (kf.run_active || kf.start_col0_reg || kf.st_pipe0.some(Boolean) || kf.st_pipe1.some(Boolean) || gate_active.some(Boolean)) ? 1 : 0;
      const kf_col0_busy = (kf.run_active || kf.start_col0_reg || gate_active[0]) ? 1 : 0;

      // 4. image_reader busy / pipe_busy
      const ir_busy = (ir.run || ir.act_d.some(Boolean) || ir.rdw_d.some(Boolean) || ir.rd0_en || ir.rd1_en || ir.ld0_en || ir.ld1_en || ir.shift_en.some(Boolean)) ? 1 : 0;
      const ir_pipe_busy = (ir.run || ir.rdw_d.slice(0, 6).some(Boolean)) ? 1 : 0;

      // 5. Controller combinational logic
      const accept = tbStart && c.ready ? 1 : 0;
      const s_w = cfgN - cfgK + 1;
      const nb_m1_w = (s_w - 1) >> 3;
      const last_sz_w = (((s_w & 7) - 1) & 7) + 1;
      const bias_w = cfgS === 0 ? 0n : (1n << BigInt(cfgS - 1));
      const two_u_w = cfgN > 32 ? 1 : 0;

      const start_load = accept;
      const done = (c.run_state === 2 && last_sent) ? 1 : 0;
      const array_clk_en = (c.start_pass || c.inflight !== 0) ? 1 : 0;

      let load_base_unit = 0, load_k_bank = 0, allow_second_unit = 1;
      let next_unit_free = 0;
      if (this.overlapped) {
        const run_valid = c.run_state !== 0;
        const run_needs_first = run_valid && ((!c.issued_all && c.br < 4) || (ir_busy && c.ir_reads_first) || (c.start_pass && c.br < 4));
        const run_needs_second = run_valid && c.run_two_units && (!c.issued_all || ir_busy || c.start_pass);
        const run_uses_u0 = c.pass_base_unit ? run_needs_second : run_needs_first;
        const run_uses_u1 = c.pass_base_unit ? run_needs_first : run_needs_second;
        const next_base_unit = c.run_two_units ? c.pass_base_unit : (c.pass_base_unit ^ 1);
        next_unit_free = (next_base_unit ? !run_uses_u1 : !run_uses_u0) ? 1 : 0;
        load_base_unit = c.run_state === 0 ? 0 : next_base_unit;
        load_k_bank = c.run_state === 0 ? 0 : (c.pass_k_bank ^ 1);
        const pend_second_free = ((c.pend_base_unit ^ 1) ? !run_uses_u1 : !run_uses_u0) ? 1 : 0;
        allow_second_unit = c.load_for_run ? 1 : pend_second_free;
      }

      // Aggregation helpers
      const agg_able = c.last_sz <= 4;
      const agg_max = c.last_sz === 1 ? 8 : (c.last_sz === 2 ? 4 : (c.last_sz <= 4 ? 2 : 1));
      const i_is_agg = (c.br === c.nb_m1) && (c.bc < c.nb_m1) && agg_able;
      const i_rem_full = c.nb_m1 - c.bc;
      const i_cnt = Math.min(i_rem_full, agg_max);
      const i_step = i_is_agg ? i_cnt : 1;

      const pass_R0 = c.br * 8;
      const pass_C0 = c.bc * 8;
      const pass_rows = i_is_agg ? aggSr(i_cnt, c.last_sz) : (c.br === c.nb_m1 ? c.last_sz : 8);
      const pass_cols = i_is_agg ? 8 : (c.bc === c.nb_m1 ? c.last_sz : 8);
      const pass_agg_h = i_is_agg ? c.last_sz : 0;

      const tile_vrows = c.br === c.nb_m1 ? c.last_sz : 8;
      const tile_max_row = pass_R0 + tile_vrows + c.job_K - 2;
      const data_ready = tile_max_row >= 32 ? c.run_u1_ready : c.run_u0_ready;

      const half_free = c.br < (c.freed + 2);
      const short_next = (c.job_K === 2) && (pass_cols <= 3);
      const gap_ok = c.since_end >= (short_next ? 14 : 10);
      const can_start = (c.run_state === 1 && data_ready && !c.issued_all && !c.start_pass &&
        c.inflight !== 2 && !ir_pipe_busy && !kf_col0_busy && half_free && gap_ok) ? 1 : 0;
      const issue_last = (c.br === c.nb_m1) && (c.bc === c.nb_m1);

      // Write side
      const pix_valid = this.shifters[0].pix_valid;
      const pixels = ((this.shifters[3].pixel << 24) | (this.shifters[2].pixel << 16) | (this.shifters[1].pixel << 8) | this.shifters[0].pixel) >>> 0;
      const w_is_agg = (c.wbr === c.nb_m1) && (c.wbc < c.nb_m1) && agg_able;
      const w_rem_full = c.nb_m1 - c.wbc;
      const w_cnt = Math.min(w_rem_full, agg_max);
      const w_step = w_is_agg ? w_cnt : 1;
      const w_rows = w_is_agg ? aggSr(w_cnt, c.last_sz) : (c.wbr === c.nb_m1 ? c.last_sz : 8);
      const w_cols = w_is_agg ? 8 : (c.wbc === c.nb_m1 ? c.last_sz : 8);
      const w_agg_h = w_is_agg ? c.last_sz : 0;

      const pix_run = (c.run_state === 1 && pix_valid) ? 1 : 0;
      const last_pix = (pix_run && c.pv === 15) ? 1 : 0;
      const last_wcol = c.wbc === c.nb_m1;
      const last_wpass = last_wcol && (c.wbr === c.nb_m1);
      const pe_row = (~c.pv) & 7;
      const w_map = mapLane(pe_row, w_agg_h);
      const out_wr_en = (pix_run && pe_row < w_rows) ? 1 : 0;
      const out_wr_row = ((c.wbr & 1) << 3) | w_map.sub;
      const out_wr_word = ((c.wbc + w_map.grp) << 1) | ((c.pv >> 3) & 1);
      let out_wr_byte_en = 0;
      for (let b = 0; b < 4; b++) {
        const colInTile = (((c.pv >> 3) & 1) << 2) | b;
        if (colInTile < w_cols) out_wr_byte_en |= (1 << b);
      }
      const blk_push = (last_pix && last_wcol) ? 1 : 0;

      const accept_to_run = this.overlapped ? (accept && (c.run_state === 0 || (done && !c.pend_valid)) ? 1 : 0) : accept;
      const accept_to_pend = this.overlapped ? (accept && !accept_to_run ? 1 : 0) : 0;
      const promote_pend = this.overlapped ? (done && c.pend_valid ? 1 : 0) : 0;

      let nxt_run_state = c.run_state;
      if (accept_to_run || promote_pend) nxt_run_state = 1;
      else if (c.run_state === 1 && last_pix && last_wpass) nxt_run_state = 2;
      else if (c.run_state === 2 && last_sent) nxt_run_state = 0;

      const nxt_load_active = accept ? 1 : (ld.load_done ? 0 : c.load_active);
      const nxt_pend_valid = this.overlapped ? (accept_to_pend ? 1 : (promote_pend ? 0 : c.pend_valid)) : 0;
      const nxt_ready = this.overlapped
        ? ((!nxt_load_active && ((nxt_run_state === 0) || (!nxt_pend_valid && !accept_to_run && !promote_pend && next_unit_free))) ? 1 : 0)
        : ((!nxt_load_active && nxt_run_state === 0) ? 1 : 0);

      // 6. input_loader combinational
      const ld_is_flush = (ld.row_last_q && ld.carry_cnt >= ld.last_need) ? 1 : 0;
      const ld_stall_second = (ld.state === 2 && ((ld.cur_row >> 5) & 1) === 1 && !allow_second_unit) ? 1 : 0;
      const in_ready = (ld.state === 1 || (ld.state === 2 && !ld_is_flush && !ld_stall_second)) ? 1 : 0;

      // 7. image_reader pass_gap (combinational from current pass_cols / job_K)
      const lr_in = pass_cols + c.job_K - 1;
      const l_in = ((lr_in + 3) >> 2) << 2;
      const pass_gap = l_in - c.job_K;

      // 8. Capture current SRAM outputs BEFORE updating SRAMs on rising edge
      const cur_k_rd_data = this.ksramRdData;
      const cur_rd0_data = this.isramRd0Data;
      const cur_rd1_data = this.isramRd1Data;
      const cur_o_rd_data = this.osramRdData;

      // 9. Capture current row_feeder x_in and systolic_array bus_out
      const x_in = Array.from({ length: 8 }, (_, r) => this.rfeeder[r] & 0xff);
      const bus_out = Array.from({ length: 8 }, (_, col) => this.pes[7][col].bus_out);
      const down_pass = Array.from({ length: 8 }, (_, col) => bus_out[7 - col]); // down_pass[0]=col7, down_pass[7]=col0

      // 10. Testbench sampling on rising edge
      if (accept) {
        this.tbAcceptCycles[this.tbJobIdx] = this.cycle;
        this.tbSending = true;
        this.tbWordIdx = 0;
      }
      if (tbInValid && in_ready) {
        this.tbWordIdx++;
        if (this.tbWordIdx >= this.jobs[this.tbJobIdx].inStream.length) {
          this.tbSending = false;
          this.tbJobIdx++;
        }
      }
      this.telemetry.lastOutWord = null;
      if (out_valid && tbOutReady) {
        const j = this.tbCurOutJob;
        if (j < this.jobs.length) {
          const wIdx = this.tbOutWords[j].length;
          this.tbOutWords[j].push(out_data >>> 0);
          const exp = this.jobs[j].gold.outWords[wIdx];
          if (exp !== (out_data >>> 0)) this.tbMismatches++;
          this.telemetry.lastOutWord = { job: j, wordIdx: wIdx, data: out_data >>> 0, exp };
        }
      }
      this.telemetry.lastDone = done;
      if (done) {
        this.tbDoneCycles[this.tbCurOutJob] = this.cycle;
        this.tbDoneCount++;
        this.tbCurOutJob++;
      }

      // ---------- Sequential Rising-Edge State Updates ----------

      // A. SRAMs (execute writes & reads driven by registers from previous cycle)
      const sramAct = { kW: 0, kR: 0, i0W: 0, i0A: 0, i0B: 0, i1W: 0, i1A: 0, i1B: 0, oW: 0, oR: 0 };
      if (ld.k_wr_en) { this.ksram[ld.k_wr_addr & 0xff] = ld.k_wr_data >>> 0; sramAct.kW = 1; }
      if (kf.k_rd_en) { this.ksramRdData = this.ksram[kf.k_rd_addr & 0xff]; sramAct.kR = 1; }

      const wr_u0 = ld.img_wr_en && !ld.img_wr_unit;
      const wr_u1 = ld.img_wr_en && ld.img_wr_unit;
      const rd0_u0 = !wr_u0 && ir.rd0_en && !ir.rd0_unit;
      const rd0_u1 = !wr_u1 && ir.rd0_en && ir.rd0_unit;
      const rd1_u0 = ir.rd1_en && !ir.rd1_unit;
      const rd1_u1 = ir.rd1_en && ir.rd1_unit;
      if (wr_u0) { this.isram[0][ld.img_wr_addr & 0x1ff] = ld.img_wr_data >>> 0; sramAct.i0W = 1; }
      if (wr_u1) { this.isram[1][ld.img_wr_addr & 0x1ff] = ld.img_wr_data >>> 0; sramAct.i1W = 1; }
      let u0_d0 = 0, u1_d0 = 0, u0_d1 = 0, u1_d1 = 0;
      if (rd0_u0) { u0_d0 = this.isram[0][ir.rd0_addr & 0x1ff]; sramAct.i0A = 1; }
      if (rd0_u1) { u1_d0 = this.isram[1][ir.rd0_addr & 0x1ff]; sramAct.i1A = 1; }
      if (rd1_u0) { u0_d1 = this.isram[0][ir.rd1_addr & 0x1ff]; sramAct.i0B = 1; }
      if (rd1_u1) { u1_d1 = this.isram[1][ir.rd1_addr & 0x1ff]; sramAct.i1B = 1; }
      if (rd0_u0 || rd0_u1) {
        this.isramRd0UnitQ = ir.rd0_unit;
        this.isramRd0Data = ir.rd0_unit ? u1_d0 : u0_d0;
      }
      if (ir.rd1_en) {
        this.isramRd1UnitQ = ir.rd1_unit;
        this.isramRd1Data = ir.rd1_unit ? u1_d1 : u0_d1;
      }

      if (out_wr_en) {
        // Reverse lane bytes (lane 3 -> byte 0 ... lane 0 -> byte 3) + byte mask
        const b0 = ((pixels >>> 24) & 0xff) * ((out_wr_byte_en >> 0) & 1);
        const b1 = ((pixels >>> 16) & 0xff) * ((out_wr_byte_en >> 1) & 1);
        const b2 = ((pixels >>> 8) & 0xff) * ((out_wr_byte_en >> 2) & 1);
        const b3 = ((pixels >>> 0) & 0xff) * ((out_wr_byte_en >> 3) & 1);
        const wrWord = ((b3 << 24) | (b2 << 16) | (b1 << 8) | b0) >>> 0;
        this.osram[((out_wr_row & 0xf) << 4) | (out_wr_word & 0xf)] = wrWord;
        sramAct.oW = 1;
      }
      if (os.rd_en) {
        this.osramRdData = this.osram[((os.rd_row & 0xf) << 4) | (os.rd_word & 0xf)];
        sramAct.oR = 1;
      }

      // B. input_loader update
      const prev_first_unit_done = ld.first_unit_done;
      const prev_load_done = ld.load_done;
      ld.k_wr_en = 0; ld.img_wr_en = 0; ld.first_unit_done = 0; ld.load_done = 0;
      if (ld.state === 0) {
        if (start_load) {
          const n_m1 = cfgN - 1;
          ld.img_N_m1 = n_m1;
          ld.row_words_m1 = n_m1 >> 2;
          ld.last_need = (n_m1 & 3) + 1;
          ld.last_bmask = [1, 3, 7, 15][n_m1 & 3];
          ld.k_words_m1 = (K_WORDS_LUT[cfgK] || 1) - 1;
          ld.k_wcnt = 0;
          ld.base_unit_q = load_base_unit;
          ld.k_bank_q = load_k_bank;
          ld.cur_row = 0; ld.cur_word = 0; ld.row_last_q = 0; ld.last_row_q = 0;
          ld.carry_buf = 0; ld.carry_cnt = 0;
          ld.state = 1;
        }
      } else if (ld.state === 1) {
        if (tbInValid) {
          ld.k_wr_en = 1;
          ld.k_wr_addr = ((ld.k_bank_q & 1) << 6) | (ld.k_wcnt & 0x3f);
          ld.k_wr_data = tbInData >>> 0;
          if (ld.k_wcnt === ld.k_words_m1) ld.state = 2;
          else ld.k_wcnt++;
        }
      } else if (ld.state === 2 && !ld_stall_second) {
        const bmask = ld.row_last_q ? ld.last_bmask : 0xf;
        const need = ld.row_last_q ? ld.last_need : 4;
        const img_last = ld.row_last_q && ld.last_row_q;
        const nxt_ccnt = (ld.carry_cnt - need) & 3;
        if (ld_is_flush) {
          const fw = ((((bmask >> 2) & 1) ? ((ld.carry_buf >>> 16) & 0xff) : 0) << 16) |
                     ((((bmask >> 1) & 1) ? ((ld.carry_buf >>> 8) & 0xff) : 0) << 8) |
                     (ld.carry_buf & 0xff);
          ld.img_wr_en = 1;
          ld.img_wr_unit = ld.base_unit_q ^ ((ld.cur_row >> 5) & 1);
          ld.img_wr_addr = ((ld.cur_row & 0x1f) << 4) | (ld.cur_word & 0xf);
          ld.img_wr_data = fw >>> 0;
          if (img_last) {
            ld.carry_buf = 0; ld.carry_cnt = 0;
            ld.first_unit_done = ((ld.cur_row >> 5) & 1) === 0 ? 1 : 0;
            ld.load_done = 1; ld.state = 0;
          } else {
            if (ld.row_last_q && ld.cur_row === 31) ld.first_unit_done = 1;
            ld.carry_buf = ld.last_need === 1 ? (ld.carry_buf >>> 8) : (ld.last_need === 2 ? (ld.carry_buf >>> 16) : 0);
            ld.carry_cnt = nxt_ccnt;
            ld.cur_row++;
            ld.last_row_q = ld.cur_row === ld.img_N_m1 ? 1 : 0;
            ld.cur_word = 0; ld.row_last_q = 0;
          }
        } else if (tbInValid) {
          // 56-bit BigInt comb
          const comb = (BigInt(tbInData >>> 0) << BigInt(ld.carry_cnt * 8)) | BigInt(ld.carry_buf >>> 0);
          const cw = ((((bmask >> 3) & 1) ? Number((comb >> 24n) & 0xffn) : 0) << 24) |
                     ((((bmask >> 2) & 1) ? Number((comb >> 16n) & 0xffn) : 0) << 16) |
                     ((((bmask >> 1) & 1) ? Number((comb >> 8n) & 0xffn) : 0) << 8) |
                     Number(comb & 0xffn);
          ld.img_wr_en = 1;
          ld.img_wr_unit = ld.base_unit_q ^ ((ld.cur_row >> 5) & 1);
          ld.img_wr_addr = ((ld.cur_row & 0x1f) << 4) | (ld.cur_word & 0xf);
          ld.img_wr_data = cw >>> 0;
          if (img_last) {
            ld.carry_buf = 0; ld.carry_cnt = 0;
            ld.first_unit_done = ((ld.cur_row >> 5) & 1) === 0 ? 1 : 0;
            ld.load_done = 1; ld.state = 0;
          } else {
            if (ld.row_last_q && ld.cur_row === 31) ld.first_unit_done = 1;
            if (ld.row_last_q) {
              ld.carry_buf = Number((comb >> BigInt(ld.last_need * 8)) & 0xffffffn);
              ld.carry_cnt = nxt_ccnt;
              ld.cur_row++;
              ld.last_row_q = ld.cur_row === ld.img_N_m1 ? 1 : 0;
              ld.cur_word = 0; ld.row_last_q = 0;
            } else {
              ld.carry_buf = Number((comb >> 32n) & 0xffffffn);
              ld.cur_word++;
              ld.row_last_q = ld.cur_word === ld.row_words_m1 ? 1 : 0;
            }
          }
        }
      }

      // C. row_feeder update (uses current ir.ld0_en/ld1_en/shift_en & cur_rd*_data)
      for (let g = 0; g < 8; g++) {
        const hit0 = ir.ld0_en && ir.ld0_row === g;
        const hit1 = ir.ld1_en && ir.ld1_row === g;
        if (hit0) this.rfeeder[g] = cur_rd0_data >>> 0;
        else if (hit1) this.rfeeder[g] = cur_rd1_data >>> 0;
        else if (ir.shift_en[g]) this.rfeeder[g] = this.rfeeder[g] >>> 8;
      }

      // D. image_reader update
      const act0 = ir.run && ir.q_cnt < ir.lr_q ? 1 : 0;
      const rdw0 = act0 && (ir.q_cnt & 3) === 0 ? 1 : 0;
      const act_w = [act0, ...ir.act_d];
      const pid_w = [ir.pass_id, ...ir.pid_d];
      const rdw_w = [rdw0, ...ir.rdw_d];
      const i_w = [ir.i_cnt, ...ir.i_d];
      const qw_w = [ir.q_cnt >> 2, ...ir.qw_d];

      let a_en = 0, a_lane = 0, a_i = 0, a_qw = 0;
      let b_en = 0, b_lane = 4, b_i = 0, b_qw = 0;
      for (let r = 0; r < 4; r++) {
        if (rdw_w[r] && r < ir.rows_q) { a_en = 1; a_lane = r; a_i = i_w[r]; a_qw = qw_w[r]; }
      }
      for (let r = 4; r < 8; r++) {
        if (rdw_w[r] && r < ir.rows_q) { b_en = 1; b_lane = r; b_i = i_w[r]; b_qw = qw_w[r]; }
      }
      const a_map = mapLane(a_lane, ir.agg_h_q);
      const b_map = mapLane(b_lane, ir.agg_h_q);
      const a_row = ir.r0_q + a_map.sub + a_i;
      const b_row = ir.r0_q + b_map.sub + b_i;
      const a_word = ir.c0w_q + a_map.grp * 2 + a_qw;
      const b_word = ir.c0w_q + b_map.grp * 2 + b_qw;

      const shift_nx = new Array(8).fill(0);
      for (let r = 0; r < 8; r++) {
        const r_lim = pid_w[r + 2] === ir.pass_id ? ir.rows_q : ir.rows_prev;
        shift_nx[r] = act_w[r + 2] && r < r_lim ? 1 : 0;
      }

      const prev_rd0_en = ir.rd0_en, prev_rd0_lane = ir.rd0_lane;
      const prev_rd1_en = ir.rd1_en, prev_rd1_lane = ir.rd1_lane;

      if (c.start_pass) {
        ir.r0_q = pass_R0;
        ir.c0w_q = pass_C0 >> 2;
        ir.rows_prev = ir.rows_q;
        ir.rows_q = pass_rows;
        ir.pass_id ^= 1;
        ir.k_q = c.job_K;
        ir.lr_q = lr_in;
        ir.l_q = l_in;
        ir.base_unit_q = c.pass_base_unit;
        ir.agg_h_q = pass_agg_h;
        ir.run = 1; ir.i_cnt = 0; ir.q_cnt = 0;
        this.telemetry.passCount++;
        this.telemetry.lastPassInfo = { br: c.br, bc: c.bc, sr: pass_rows, sc: pass_cols, agg_h: pass_agg_h, L: l_in, gap: pass_gap, cyc: this.cycle };
      } else if (ir.run) {
        if (ir.q_cnt === ir.l_q - 1) {
          ir.q_cnt = 0;
          if (ir.i_cnt === ir.k_q - 1) ir.run = 0;
          else ir.i_cnt++;
        } else {
          ir.q_cnt++;
        }
      }
      ir.act_d = [act0, ...ir.act_d.slice(0, 8)];
      ir.pid_d = [ir.pass_id, ...ir.pid_d.slice(0, 8)];
      ir.rdw_d = [rdw0, ...ir.rdw_d.slice(0, 6)];
      ir.i_d = [ir.i_cnt, ...ir.i_d.slice(0, 6)];
      ir.qw_d = [ir.q_cnt >> 2, ...ir.qw_d.slice(0, 6)];

      ir.rd0_en = a_en; ir.rd0_unit = ir.base_unit_q ^ ((a_row >> 5) & 1); ir.rd0_addr = ((a_row & 0x1f) << 4) | (a_word & 0xf); ir.rd0_lane = a_lane;
      ir.rd1_en = b_en; ir.rd1_unit = ir.base_unit_q ^ ((b_row >> 5) & 1); ir.rd1_addr = ((b_row & 0x1f) << 4) | (b_word & 0xf); ir.rd1_lane = b_lane;
      ir.ld0_en = prev_rd0_en; ir.ld0_row = prev_rd0_lane;
      ir.ld1_en = prev_rd1_en; ir.ld1_row = prev_rd1_lane;
      ir.shift_en = shift_nx;

      // E. kernel_feeder + 8x kernel_gate update (gated by kf_clk_en = start_pass || kf_busy)
      if (c.start_pass || kf_busy) {
        const pop_last_byte = gate_pop[0] && kf.kreg0_cnt === 1;
        const want_refill = kf.run_active && !kf.start_armed && !kf.k_rd_en && !kf.k_rd_pending &&
                            (kf.k_word_cnt < kf.k_total_words) && (!kf.kbuf_v || pop_last_byte);
        const prev_st0 = [...kf.st_pipe0];
        const prev_st1 = [...kf.st_pipe1];
        const prev_w0 = [...kf.w_pipe0];
        const prev_start_col0 = kf.start_col0_reg;
        const prev_k_rd_en = kf.k_rd_en;
        const prev_k_rd_pending = kf.k_rd_pending;

        // Update 8 gates first using old start signals
        for (let col = 0; col < 8; col++) {
          const g = kf.gates[col];
          const col_start = col === 0 ? prev_start_col0 : (prev_st1[col] && col < kf.latched_cols);
          if (col_start) {
            g.active = 1; g.in_gap = 0;
            g.elem_cnt = kf.latched_K - 1;
            g.row_cnt = kf.latched_K - 1;
            g.gap_cnt = 0;
          } else if (g.active) {
            if (!g.in_gap) {
              if (g.elem_cnt === 0) {
                if (g.row_cnt === 0) g.active = 0;
                else if (kf.latched_gap === 0) { g.row_cnt--; g.elem_cnt = kf.latched_K - 1; }
                else { g.in_gap = 1; g.gap_cnt = kf.latched_gap - 1; g.row_cnt--; }
              } else g.elem_cnt--;
            } else {
              if (g.gap_cnt === 0) { g.in_gap = 0; g.elem_cnt = kf.latched_K - 1; }
              else g.gap_cnt--;
            }
          }
        }

        // Skew chain always advances
        kf.st_pipe0[1] = prev_start_col0;
        kf.st_pipe1[1] = prev_st0[1];
        kf.w_pipe0[1] = w_col[0];
        kf.w_pipe1[1] = prev_w0[1];
        for (let col = 2; col < 8; col++) {
          kf.st_pipe0[col] = prev_st1[col - 1];
          kf.st_pipe1[col] = prev_st0[col];
          kf.w_pipe0[col] = w_col[col - 1];
          kf.w_pipe1[col] = prev_w0[col];
        }

        kf.start_col0_reg = 0;
        kf.k_rd_en = 0;
        kf.k_rd_pending = prev_k_rd_en;

        if (c.start_pass) {
          kf.run_active = 1; kf.start_armed = 1;
          kf.k_rd_en = 1; kf.k_rd_addr = ((c.pass_k_bank & 1) << 6);
          kf.k_rd_pending = 0; kf.k_word_cnt = 1;
          kf.k_bank_q = c.pass_k_bank;
          kf.k_total_words = K_WORDS_LUT[c.job_K] || 1;
          kf.latched_K = c.job_K; kf.latched_gap = pass_gap; kf.latched_cols = pass_cols;
          kf.kreg0_cnt = 0; kf.kbuf_v = 0; kf.start_col0_reg = 0;
        } else {
          if (prev_k_rd_pending) {
            if (kf.start_armed) {
              kf.kreg0 = cur_k_rd_data >>> 0; kf.kreg0_cnt = 4;
              kf.start_armed = 0; kf.start_col0_reg = 1;
            } else if (pop_last_byte && !kf.kbuf_v) {
              kf.kreg0 = cur_k_rd_data >>> 0; kf.kreg0_cnt = 4;
            } else {
              kf.kbuf = cur_k_rd_data >>> 0; kf.kbuf_v = 1;
            }
          }
          if (gate_pop[0]) {
            if (kf.kreg0_cnt === 1) {
              if (kf.kbuf_v) { kf.kreg0 = kf.kbuf; kf.kreg0_cnt = 4; kf.kbuf_v = 0; }
              else if (!(prev_k_rd_pending && !kf.start_armed)) { kf.kreg0 = 0; kf.kreg0_cnt = 0; }
            } else if (kf.kreg0_cnt > 1) {
              kf.kreg0 = kf.kreg0 >>> 8; kf.kreg0_cnt--;
            }
          }
          if (want_refill) {
            kf.k_rd_en = 1;
            kf.k_rd_addr = ((kf.k_bank_q & 1) << 6) | (kf.k_word_cnt & 0x3f);
            kf.k_word_cnt++;
          }
          if (kf.run_active && !kf.start_armed && !prev_k_rd_en && !prev_k_rd_pending && !kf.kbuf_v &&
              !prev_start_col0 && (kf.k_word_cnt >= kf.k_total_words) && !gate_active[0]) {
            kf.run_active = 0; kf.kreg0_cnt = 0;
          }
        }
      }

      // F. 8x8 Systolic Array update (capture old neighbor outputs first)
      const oldX = this.pes.map(row => row.map(p => p.x_out));
      const oldBus = this.pes.map(row => row.map(p => p.bus_out));
      let activeMacs = 0, gatedAccs = 0;
      for (let r = 0; r < 8; r++) {
        for (let col = 0; col < 8; col++) {
          const p = this.pes[r][col];
          const px = col === 0 ? x_in[r] : oldX[r][col - 1];
          const pbus = r === 0 ? w_in[col] : oldBus[r - 1][col];
          const tag = (pbus >>> 16) & 0xff;
          const vld = (pbus >>> 15) & 1;
          const end = (pbus >>> 14) & 1;
          const cnt = (pbus >>> 10) & 0xf;
          const wgt = pbus & 0xff;
          const isK = tag === KERNEL_TAG;
          const kValid = isK && vld === 1;
          const kEnd = isK && end === 1;
          const drainNow = p.director === 15;

          p.lastXIn = px;
          p.lastBusIn = pbus;
          p.lastKValid = kValid;
          p.lastMac = Boolean(array_clk_en && kValid);
          p.lastDrain = Boolean(array_clk_en && drainNow);
          if (p.lastMac) activeMacs++;
          if (!(array_clk_en && (kValid || drainNow))) gatedAccs++;

          if (array_clk_en) {
            const oldAcc = p.acc;
            if (drainNow) p.acc = 0;
            else if (kValid) p.acc = (oldAcc + px * wgt) & 0xffffff;

            p.x_out = px;
            if (drainNow) {
              p.director = 0;
              p.bus_out = oldAcc;
            } else if (p.director !== 0) {
              p.director = (p.director + 1) & 0xf;
              p.bus_out = pbus;
            } else if (kValid && kEnd) {
              p.director = cnt;
              p.bus_out = ((0xff << 16) | (1 << 15) | (1 << 14) | (((cnt + 1) & 0xf) << 10) | wgt) >>> 0;
            } else {
              p.bus_out = pbus;
            }
          }
        }
      }

      // G. output_stage update (mux_director + 4x 2-stage scaler + 4x shifter)
      const scaler_en = (this.muxDir >> 4) & 1;
      const mux_sel = (this.muxDir >> 3) & 1;
      // down_pass[7]=col0..down_pass[4]=col3; down_pass[3]=col4..down_pass[0]=col7
      const muxLanes = mux_sel
        ? [down_pass[0], down_pass[1], down_pass[2], down_pass[3]]
        : [down_pass[4], down_pass[5], down_pass[6], down_pass[7]];

      for (let k = 0; k < 4; k++) {
        const sc = this.scalers[k];
        const sh = this.shifters[k];
        // Shifter captures current sc.shifter_en & sc.s1_scaled
        sh.pix_valid = sc.shifter_en;
        if (sc.shifter_en) {
          const shifted = sc.s1_scaled >> BigInt(c.job_s);
          sh.pixel = shifted > 255n ? 255 : Number(shifted);
        }
        // Scaler Stage 2 captures current sc.en_s1 & sc.prod_r
        const prev_en_s1 = sc.en_s1;
        const prev_prod = sc.prod_r;
        sc.shifter_en = prev_en_s1;
        if (prev_en_s1) sc.s1_scaled = prev_prod + c.job_bias;
        // Scaler Stage 1 captures scaler_en & muxLanes[k]
        sc.en_s1 = scaler_en;
        sc.lastAcc = muxLanes[k];
        if (scaler_en) sc.prod_r = BigInt(muxLanes[k]) * BigInt(c.job_M);
      }

      const md_eok = ((down_pass[7] >>> 16) === 0xff) && (((down_pass[7] >>> 15) & 1) === 1) && (((down_pass[7] >>> 14) & 1) === 1);
      if (md_eok && this.muxDir === 0) this.muxDir = (down_pass[7] >>> 10) & 0xf;
      else if (this.muxDir !== 0) this.muxDir = (this.muxDir + 1) & 0x1f;

      // H. output_streamer update
      const w4 = (c.out_size + 3) >> 2;
      const s_m1 = c.out_size - 1;
      const last_word = os.cur_word === (w4 - 1);
      const last_row = os.cur_row === s_m1;
      const vb_last = (s_m1 & 3) + 1;
      const vb_cur = last_word ? vb_last : 4;
      const blk_end = last_word && ((os.cur_row & 7) === 7 || last_row);
      const job_end = last_word && last_row;
      const credit = (os.count + os.st1_v + os.rd_en) <= 3;
      const issue = (os.pend !== 0 && !os.issued_all && credit) ? 1 : 0;

      const bmask_o = [0, 0xff, 0xffff, 0xffffff, 0xffffffff][os.st1_vb] >>> 0;
      const nd = (cur_o_rd_data & bmask_o) >>> 0;
      const comb_o = (BigInt(nd) << BigInt(os.carry_len * 8)) | BigInt(os.carry_data >>> 0);
      const total_o = os.carry_len + os.st1_vb;
      const push_m = os.st1_v && total_o >= 4;
      const new_len = total_o & 3;
      const new_data = total_o >= 4 ? Number((comb_o >> 32n) & 0xffffffn) : Number(comb_o & 0xffffffn);
      const last_m = (os.st1_last && new_len === 0) ? 1 : 0;
      const flush_do = os.flush_pend && os.count !== 4;
      const push = push_m || flush_do;
      const push_d = push_m ? { last: last_m, data: Number(comb_o & 0xffffffffn) >>> 0 }
                            : { last: 1, data: os.carry_data >>> 0 };
      const xfer = os.count !== 0 && tbOutReady;

      const prev_o_rd_en = os.rd_en, prev_st0_vb = os.st0_vb, prev_st0_last = os.st0_last, prev_st0_blk_end = os.st0_blk_end;
      const prev_st1_v = os.st1_v, prev_st1_last = os.st1_last;
      os.rd_en = issue;
      if (issue) {
        os.rd_row = os.cur_row & 0xf;
        os.rd_word = os.cur_word & 0xf;
        os.st0_vb = vb_cur;
        os.st0_last = job_end ? 1 : 0;
        os.st0_blk_end = blk_end ? 1 : 0;
      }
      os.st1_v = prev_o_rd_en;
      os.st1_vb = prev_st0_vb;
      os.st1_last = prev_st0_last;
      os.blk_done_r = (prev_o_rd_en && prev_st0_blk_end) ? 1 : 0;

      os.pend = os.pend + blk_push - (issue && blk_end ? 1 : 0);
      if (issue) {
        if (last_word) { os.cur_word = 0; os.cur_row = job_end ? 0 : os.cur_row + 1; }
        else os.cur_word++;
        if (job_end) os.issued_all = 1;
      }
      if (prev_st1_v) {
        os.carry_len = new_len;
        os.carry_data = new_data;
        if (prev_st1_last && new_len !== 0) os.flush_pend = 1;
      } else if (flush_do) {
        os.carry_len = 0; os.carry_data = 0; os.flush_pend = 0;
      }
      if (push) {
        os.fifo[os.wr_ptr] = push_d;
        os.wr_ptr = (os.wr_ptr + 1) & 3;
      }
      if (xfer) os.rd_ptr = (os.rd_ptr + 1) & 3;
      os.count = os.count + (push ? 1 : 0) - (xfer ? 1 : 0);
      os.last_sent_r = (xfer && head.last) ? 1 : 0;
      if (xfer && head.last) os.issued_all = 0;

      // I. Controller sequential update
      const prev_start_pass = c.start_pass;
      const prev_load_active = c.load_active;
      const prev_load_for_run = c.load_for_run;
      c.run_state = nxt_run_state;
      c.ready = nxt_ready;
      c.start_pass = can_start;
      if (k_end0) c.since_end = 0;
      else if (c.since_end !== 31) c.since_end++;

      if (this.overlapped) {
        if (accept_to_run) { c.load_active = 1; c.load_for_run = 1; }
        else if (accept_to_pend) { c.load_active = 1; c.load_for_run = 0; }
        else {
          if (prev_load_done) c.load_active = 0;
          if (promote_pend && prev_load_active && !prev_load_for_run) c.load_for_run = 1;
        }
        if (accept_to_pend) {
          c.pend_valid = 1; c.pend_K = cfgK; c.pend_M = cfgM; c.pend_s = cfgS; c.pend_bias = bias_w;
          c.pend_S = s_w; c.pend_nb_m1 = nb_m1_w; c.pend_last_sz = last_sz_w;
          c.pend_base_unit = load_base_unit; c.pend_two_units = two_u_w; c.pend_k_bank = load_k_bank;
          c.pend_u0_ready = 0; c.pend_u1_ready = 0;
        } else if (promote_pend) {
          c.pend_valid = 0;
        } else if (prev_load_active && !prev_load_for_run) {
          if (prev_first_unit_done || prev_load_done) c.pend_u0_ready = 1;
          if (prev_load_done) c.pend_u1_ready = 1;
        }
      } else {
        if (accept_to_run) { c.load_active = 1; c.load_for_run = 1; }
        else if (prev_load_done) c.load_active = 0;
      }

      if (accept_to_run) {
        c.job_K = cfgK; c.job_M = cfgM; c.job_s = cfgS; c.job_bias = bias_w;
        c.out_size = s_w; c.nb_m1 = nb_m1_w; c.last_sz = last_sz_w;
        c.pass_base_unit = load_base_unit; c.pass_k_bank = load_k_bank;
        c.run_two_units = two_u_w; c.run_u0_ready = 0; c.run_u1_ready = 0;
        c.br = 0; c.bc = 0; c.issued_all = 0; c.inflight = 0;
        c.wbr = 0; c.wbc = 0; c.pv = 0; c.freed = 0; c.ir_reads_first = 0;
      } else if (promote_pend) {
        c.job_K = c.pend_K; c.job_M = c.pend_M; c.job_s = c.pend_s; c.job_bias = c.pend_bias;
        c.out_size = c.pend_S; c.nb_m1 = c.pend_nb_m1; c.last_sz = c.pend_last_sz;
        c.pass_base_unit = c.pend_base_unit; c.pass_k_bank = c.pend_k_bank;
        c.run_two_units = c.pend_two_units;
        c.run_u0_ready = (c.pend_u0_ready || (prev_load_active && !prev_load_for_run && (prev_first_unit_done || prev_load_done))) ? 1 : 0;
        c.run_u1_ready = (c.pend_u1_ready || (prev_load_active && !prev_load_for_run && prev_load_done)) ? 1 : 0;
        c.br = 0; c.bc = 0; c.issued_all = 0; c.inflight = 0;
        c.wbr = 0; c.wbc = 0; c.pv = 0; c.freed = 0; c.ir_reads_first = 0;
      } else {
        if (prev_load_active && prev_load_for_run) {
          if (prev_first_unit_done || prev_load_done) c.run_u0_ready = 1;
          if (prev_load_done) c.run_u1_ready = 1;
        }
        if (blk_done) c.freed++;
        if (prev_start_pass) {
          c.ir_reads_first = c.br < 4 ? 1 : 0;
          if (issue_last) c.issued_all = 1;
          else if (c.bc === c.nb_m1) { c.bc = 0; c.br++; }
          else c.bc += i_step;
        }
        c.inflight = c.inflight + prev_start_pass - last_pix;
        if (pix_run) c.pv = (c.pv + 1) & 15;
        if (last_pix && !last_wpass) {
          if (last_wcol) { c.wbc = 0; c.wbr++; }
          else c.wbc += w_step;
        }
      }

      // Telemetry update
      this.telemetry.activeMacs = activeMacs;
      this.telemetry.gatedAccs = gatedAccs;
      this.telemetry.arrayClkEn = array_clk_en;
      this.telemetry.sramAct = sramAct;
      this.cycle++;
    }

    runUntilDone(maxCycles = 100000) {
      while (!this.isFinished() && this.cycle < maxCycles) this.step();
      return {
        cycles: this.cycle,
        doneCount: this.tbDoneCount,
        mismatches: this.tbMismatches,
        jobCycles: this.jobs.map((_, i) =>
          this.tbDoneCycles[i] >= 0 && this.tbAcceptCycles[i] >= 0
            ? this.tbDoneCycles[i] - this.tbAcceptCycles[i]
            : -1
        ),
        batchCycles: this.tbDoneCycles[this.jobs.length - 1] >= 0 && this.tbAcceptCycles[0] >= 0
          ? this.tbDoneCycles[this.jobs.length - 1] - this.tbAcceptCycles[0]
          : -1,
      };
    }
  }

  const exportsObj = { ConvAccelSim, computeGold, mapLane, GATE_SEEDS };
  if (typeof module !== "undefined" && module.exports) module.exports = exportsObj;
  else root.RTLEngine = exportsObj;
})(typeof window !== "undefined" ? window : globalThis);
