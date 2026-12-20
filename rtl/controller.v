// Main controller for the convolution accelerator.
//
// The controller handles image and kernel loading, tile computation, and output
// storage. Loading and computation are handled independently to allow them to
// overlap when possible.
//
// The controller supports the following optimizations:
//
//   - Pass Overlap: Allows up to two tile passes to be active at the same time.
//     A new pass can start at least 12 cycles after k_end0, once the feeders are
//     idle and the corresponding output SRAM half is available.
//
//   - Early Phase 3: For N > 32, computation can begin on tiles that only need
//     input rows below 32 as soon as the first image SRAM unit and kernel are
//     ready. Meanwhile, the loader continues filling the second image SRAM unit
//     with rows 32..N-1.
//
//   - Base and Overlapped Builds (`ifdef OVERLAPPED):
//       * Base (default): `ready` is asserted only when the controller is idle,
//         both after reset and after a job completes. This follows the
//         specification in docs/project.pdf. The `base_unit` and `k_bank`
//         signals remain 0, and pending-job preload registers are not included
//         to keep the design smaller and reduce power consumption.
//
//       * Overlapped (`+define+OVERLAPPED`): Enables dynamic image-unit
//         ping-pong and next-job preloading. This version uses two kernel banks
//         and a `pend_*` register slot, and can assert `ready` early when an
//         image SRAM unit becomes available.
//
// Tiles are processed in row-major order, with the tile row (`br`) as the
// outer loop and the tile column (`bc`) as the inner loop.
//
// For a given output size S:
//   nb = ceil(S / 8)
//
// Each tile (br, bc) covers:
//   R0 = 8 * br                    // Starting output row
//   C0 = 8 * bc                    // Starting output column
//   sr = min(8, S - 8 * br)         // Number of rows in the tile
//   sc = min(8, S - 8 * bc)         // Number of columns in the tile
//
// Each tile row produces one output block containing all tiles with the same
// `br`. The block covers output rows 8*br through 8*br+sr-1 and is stored in
// SRAM half `br % 2`.

module controller #(
  parameter [4:0] GAP_END   = 5'd10,  // Min. since_end before a start (exact bound, see can_start)
  parameter [4:0] GAP_SHORT = 5'd14   // Same, when the next pass is short (K = 2, sc <= 3: ml = 5)
) (
  input            clk,              // Clock, rising edge
  input            rst_n,            // Asynchronous active-low reset

  // Job interface (top-level ports)
  input      [6:0] cfg_image_size,   // N, sampled on the accept edge
  input      [4:0] cfg_kernel_size,  // K, sampled on the accept edge
  input      [7:0] cfg_scale,        // M, sampled on the accept edge
  input      [4:0] cfg_shift,        // s, sampled on the accept edge
  input            start,            // Job request (held until accepted)
  output reg       ready,            // 1 when a new job can be accepted (0 in reset)
  output           done,             // 1-cycle pulse the cycle after the last output word

  // input_loader
  output           start_load,        // = accept: the loader samples cfg_* on this same edge
  output           load_base_unit,    // Starting image SRAM unit for the job being accepted
  output           load_k_bank,       // Kernel SRAM bank for the job being accepted
  output           allow_second_unit, // Overlapped: loader may write rows 32..N-1
                                      // Base: loader may write one image word (ring-buffer grant)
  input            first_unit_done,   // 1-cycle pulse: rows 0..31 (or all rows if N<=32) written
  input            load_done,         // 1-cycle pulse: last image word written to image_sram
  input      [5:0] rows_written,      // Base: image rows 0..rows_written-1 are in image_sram

  // Pass control (image_reader + kernel_feeder; both latch these on start_pass)
  output reg       start_pass,       // 1-cycle pulse: start one tile pass
  output     [5:0] pass_R0,          // First output row of the tile (8*br)
  output     [5:0] pass_C0,          // First output column of the tile (8*bc)
  output     [3:0] pass_rows,        // sr: active tile rows (1..8)
  output     [3:0] pass_cols,        // sc: active tile columns (1..8)
  output     [2:0] pass_agg_h,       // 0: normal pass; 1..4: bottom-row aggregated block height
  output reg [4:0] job_K,            // Latched K of the running job
  output reg       pass_base_unit,   // Starting image SRAM unit of the running job
  output reg       pass_k_bank,      // Kernel SRAM bank of the running job
  output           array_clk_en,     // 1 while at least one pass is starting or in flight (ICG enable)
  input            ir_busy,          // image_reader still running a pass (for unit-free tracking)
  input            ir_pipe_busy,     // image_reader lane-0 / read stages still active
  input            ir_rd_busy,       // image_reader has an image SRAM read pending or on the pins
  input            kf_col0_busy,     // kernel_feeder column-0 still active
  input            k_end0,           // Column-0 end packet (last weight of a pass) on w_in this cycle

  // output_stage configuration (must stay stable for the whole running job)
  output reg [7:0]  job_M,           // Latched M (cfg_scale)
  output reg [4:0]  job_s,           // Latched s (cfg_shift)
  output reg [30:0] job_bias,        // Round bias (s==0 ? 0 : 2^(s-1)), computed once on accept
  input             pix_valid,       // output_stage pix_valid (all 4 lanes are equal)

  // output_sram write port
  output           out_wr_en,        // Write one output word this cycle
  output     [3:0] out_wr_row,       // Output row % 16
  output     [3:0] out_wr_word,      // Output column / 4
  output     [3:0] out_wr_byte_en,   // Memory byte b is a real pixel (column 4*word + b < S)

  // output_streamer
  output reg [5:0] out_size,         // Latched S = N - K + 1 (stable for the whole running job)
  output           blk_push,         // Pulse: an output block is complete in output_sram
  input            blk_done,         // Pulse: the streamer finished reading one block's half
  input            last_sent         // Pulse: the last output word of the job was transferred
);

  localparam RS_IDLE  = 2'd0;  // No job in compute slot
  localparam RS_RUN   = 2'd1;  // Passes being issued (as units become ready) and outputs written
  localparam RS_FLUSH = 2'd2;  // All passes written; waiting for the streamer to finish

  // Running (compute) job state
  reg [1:0]  run_state;
  reg [2:0]  nb_m1;          // ceil(S/8) - 1
  reg [3:0]  last_sz;        // S - 8*nb_m1 (1..8)
  reg        run_two_units;  // 1 if N > 32
  reg        run_u0_ready;   // First unit (rows 0..31) + kernel loaded for running job
  reg        run_u1_ready;   // Second unit (rows 32..N-1) loaded for running job
  reg [2:0]  br;             // Issue side: tile row of next pass
  reg [2:0]  bc;             // Issue side: tile col of next pass
  reg        issued_all;     // Issue side: all passes started
  reg [1:0]  inflight;       // Passes started whose 16 pixel cycles are not all written (0..2)
  reg [2:0]  wbr;            // Write side: tile row
  reg [2:0]  wbc;            // Write side: tile col
  reg [3:0]  pv;             // Write side: pix_valid cycles seen (0..15)
  reg [3:0]  freed;          // Output blocks freed by streamer (blk_done count)
  reg [4:0]  since_end;      // Cycles since last column-0 end packet, minus 1 (saturates at 31)
`ifdef OVERLAPPED
  reg        ir_reads_first; // 1 if the pass currently in image_reader may read run's first unit

  // Pending (preloaded / preloading) next-job slot (Overlapped bonus build only)
  reg        pend_valid;
  reg [4:0]  pend_K;
  reg [7:0]  pend_M;
  reg [4:0]  pend_shift;     // s (cfg_shift) of the pending job
  reg [30:0] pend_bias;
  reg [5:0]  pend_size;      // S = N - K + 1 of the pending job (not pend_S: netgen LVS ignores case)
  reg [2:0]  pend_nb_m1;
  reg [3:0]  pend_last_sz;
  reg        pend_base_unit;
  reg        pend_two_units;
  reg        pend_k_bank;
  reg        pend_u0_ready;
  reg        pend_u1_ready;
`endif

  // Loader ownership tracking
  reg        load_active;    // 1 while input_loader is busy (from accept until load_done)
`ifdef OVERLAPPED
  reg        load_for_run;   // 1 if input_loader is loading the running job; 0 if loading pend
`else
  wire       load_for_run = 1'b1;
`endif

  // Job accept calculations (from cfg_* on accept edge)
  wire        accept     = start && ready;
  wire [5:0]  s_w        = cfg_image_size[5:0] - {1'b0, cfg_kernel_size} + 6'd1;
  wire [2:0]  nb_m1_w    = (s_w - 6'd1) >> 3;
  wire [3:0]  last_sz_w  = {1'b0, (s_w[2:0] - 3'd1)} + 4'd1;
  wire [30:0] bias_w     = (cfg_shift == 5'd0) ? 31'd0 : (31'd1 << (cfg_shift - 5'd1));
  wire        two_u_w    = (cfg_image_size > 7'd32);

  assign start_load   = accept;
  assign done         = (run_state == RS_FLUSH) && last_sent;
  assign array_clk_en = (run_state == RS_RUN) && (start_pass || (inflight != 2'd0));

`ifdef OVERLAPPED
  // Physical image SRAM unit usage by the running job
  wire run_valid        = (run_state != RS_IDLE);
  wire run_needs_first  = run_valid &&
                          ((!issued_all && (br < 3'd4)) ||
                           (ir_busy && ir_reads_first) ||
                           (start_pass && (br < 3'd4)));
  wire run_needs_second = run_valid && run_two_units &&
                          (!issued_all || ir_busy || start_pass);

  wire run_uses_u0 = pass_base_unit ? run_needs_second : run_needs_first;
  wire run_uses_u1 = pass_base_unit ? run_needs_first  : run_needs_second;

  // Next job's starting unit: if running job has N<=32, ping-pong to ~pass_base_unit;
  // if running job has N>32, reuse pass_base_unit once it finishes reading rows 0..31.
  wire next_base_unit = run_two_units ? pass_base_unit : ~pass_base_unit;
  wire next_unit_free = next_base_unit ? !run_uses_u1 : !run_uses_u0;

  assign load_base_unit = (run_state == RS_IDLE) ? 1'b0 : next_base_unit;
  assign load_k_bank    = (run_state == RS_IDLE) ? 1'b0 : ~pass_k_bank;

  // Loader may write its second unit (~base_unit) immediately if loading the running job,
  // or once the running job no longer uses ~pend_base_unit if preloading a pending job.
  wire pend_second_free    = (~pend_base_unit) ? !run_uses_u1 : !run_uses_u0;
  assign allow_second_unit = load_for_run ? 1'b1 : pend_second_free;
`else
  assign load_base_unit    = 1'b0;
  assign load_k_bank       = 1'b0;
  reg    img_allow;                   // Registered write grant for the ring-buffer image SRAM
  assign allow_second_unit = img_allow;
`endif

  // Row aggregation helpers (bottom full-width blocks when last_sz <= 4; corner block excluded)
  wire agg_able = (last_sz <= 4'd4);
  wire [3:0] agg_max = (last_sz == 4'd1) ? 4'd8 :
                       (last_sz == 4'd2) ? 4'd4 :
                       (last_sz <= 4'd4) ? 4'd2 : 4'd1;

  function [3:0] agg_sr;
    input [2:0] cnt;
    input [2:0] h;
    begin
      case (h)
        3'd1:    agg_sr = {1'b0, cnt};
        3'd2:    agg_sr = {cnt, 1'b0};
        3'd3:    agg_sr = {cnt, 1'b0} + {1'b0, cnt};
        3'd4:    agg_sr = {cnt[1:0], 2'b00};
        default: agg_sr = 4'd8;
      endcase
    end
  endfunction

  function [5:0] map_lane;  // returns {grp[2:0], sub_row[2:0]}
    input [2:0] lane;
    input [2:0] ah;
    begin
      case (ah)
        3'd1:    map_lane = {lane, 3'd0};
        3'd2:    map_lane = {1'b0, lane[2:1], 2'b00, lane[0]};
        3'd3:    map_lane = (lane >= 3'd3) ? {3'd1, (lane - 3'd3)} : {3'd0, lane};
        3'd4:    map_lane = {2'b00, lane[2], 1'b0, lane[1:0]};
        default: map_lane = {3'd0, lane};
      endcase
    end
  endfunction

  // Issue-side tile geometry (with bottom-row aggregation for bc < nb_m1 when last_sz <= 4)
  wire       i_is_agg   = (br == nb_m1) && (bc < nb_m1) && agg_able;
  wire [2:0] i_rem_full = nb_m1 - bc;
  wire [2:0] i_cnt      = ({1'b0, i_rem_full} < agg_max) ? i_rem_full : agg_max[2:0];
  wire [2:0] i_step     = i_is_agg ? i_cnt : 3'd1;

  assign pass_R0    = {br, 3'b000};
  assign pass_C0    = {bc, 3'b000};
  assign pass_rows  = i_is_agg ? agg_sr(i_cnt, last_sz[2:0]) :
                                 ((br == nb_m1) ? last_sz : 4'd8);
  assign pass_cols  = i_is_agg ? 4'd8 :
                                 ((bc == nb_m1) ? last_sz : 4'd8);
  assign pass_agg_h = i_is_agg ? last_sz[2:0] : 3'd0;

  // Early Phase 3 data readiness: vertical span is last_sz on the bottom block row, 8 otherwise
  wire [3:0] tile_vrows        = (br == nb_m1) ? last_sz : 4'd8;
  wire [6:0] tile_max_row      = {1'b0, pass_R0} + {3'd0, tile_vrows} + {2'd0, job_K} - 7'd2;
`ifdef OVERLAPPED
  wire       tile_needs_second = (tile_max_row >= 7'd32);
  wire       data_ready        = tile_needs_second ? run_u1_ready : run_u0_ready;
`else
  // Ring buffer: a pass may start as soon as its last input row is written (or the load ended)
  wire       data_ready        = !load_active || (tile_max_row < {1'b0, rows_written});
`endif

  // Output block br may be written only when block br-2 (same half) was read: br < freed + 2
  wire half_free  = ({1'b0, br} < (freed + 4'd2));
  wire short_next = (job_K == 5'd2) && (pass_cols <= 4'd3);
  wire gap_ok     = (since_end >= (short_next ? GAP_SHORT : GAP_END));
  wire can_start  = (run_state == RS_RUN) && data_ready && !issued_all && !start_pass &&
                    (inflight != 2'd2) && !ir_pipe_busy && !kf_col0_busy && half_free && gap_ok;
  wire issue_last = (br == nb_m1) && (bc == nb_m1);

`ifndef OVERLAPPED
  // Ring-buffer write grant (32 rows in one 2 KB macro, slot = row % 32). The loader may write
  // image row rows_written only when:
  //   - no image read is pending (port 0 is shared by the write and read A): image_reader idle,
  //     no start_pass now and none next cycle (can_start = 0). Reads begin 2 cycles after
  //     start_pass, so a write granted here (done next cycle) never meets a read;
  //   - the slot is free: all passes of tile rows < br are done reading, and later passes need
  //     rows >= 8*br, so row w may overwrite row w-32 when w < 8*br + 32.
  // Compute has priority: while a pass can start, the loader waits.
  wire ring_ok   = ({1'b0, rows_written} < ({1'b0, br, 3'b000} + 7'd32));
  wire img_allow_nx = ring_ok && !ir_rd_busy && !start_pass && !can_start;
`endif

  // Write side: output SRAM writes from the output_stage pixel stream
  wire       w_is_agg   = (wbr == nb_m1) && (wbc < nb_m1) && agg_able;
  wire [2:0] w_rem_full = nb_m1 - wbc;
  wire [2:0] w_cnt      = ({1'b0, w_rem_full} < agg_max) ? w_rem_full : agg_max[2:0];
  wire [2:0] w_step     = w_is_agg ? w_cnt : 3'd1;
  wire [3:0] w_rows     = w_is_agg ? agg_sr(w_cnt, last_sz[2:0]) :
                                     ((wbr == nb_m1) ? last_sz : 4'd8);
  wire [3:0] w_cols     = w_is_agg ? 4'd8 :
                                     ((wbc == nb_m1) ? last_sz : 4'd8);
  wire [2:0] w_agg_h    = w_is_agg ? last_sz[2:0] : 3'd0;

  wire       pix_run    = (run_state == RS_RUN) && pix_valid;
  wire       last_pix   = pix_run && (pv == 4'd15);
  wire       last_wcol  = (wbc == nb_m1);
  wire       last_wpass = last_wcol && (wbr == nb_m1);
  wire [2:0] pe_row     = ~pv[2:0];
  wire [5:0] w_map      = map_lane(pe_row, w_agg_h);
  wire [2:0] w_grp      = w_map[5:3];
  wire [2:0] w_sub      = w_map[2:0];

  assign out_wr_en   = pix_run && ({1'b0, pe_row} < w_rows);
  assign out_wr_row  = {wbr[0], w_sub};
  assign out_wr_word = {(wbc + w_grp), pv[3]};
  assign out_wr_byte_en[0] = ({pv[3], 2'd0} < w_cols[2:0]) || w_cols[3];
  assign out_wr_byte_en[1] = ({pv[3], 2'd1} < w_cols[2:0]) || w_cols[3];
  assign out_wr_byte_en[2] = ({pv[3], 2'd2} < w_cols[2:0]) || w_cols[3];
  assign out_wr_byte_en[3] = ({pv[3], 2'd3} < w_cols[2:0]) || w_cols[3];
  assign blk_push    = last_pix && last_wcol;

  // Next-state control for job slots and ready
`ifdef OVERLAPPED
  wire accept_to_run  = accept && ((run_state == RS_IDLE) || (done && !pend_valid));
  wire accept_to_pend = accept && !accept_to_run;
  wire promote_pend   = done && pend_valid;
`else
  wire accept_to_run  = accept;
  wire accept_to_pend = 1'b0;
  wire promote_pend   = 1'b0;
`endif

  reg [1:0] nxt_run_state;
  always @(*) begin
    nxt_run_state = run_state;
    if (accept_to_run || promote_pend) begin
      nxt_run_state = RS_RUN;
    end else begin
      case (run_state)
        RS_RUN:   if (last_pix && last_wpass) nxt_run_state = RS_FLUSH;
        RS_FLUSH: if (last_sent)              nxt_run_state = RS_IDLE;
        default:                              nxt_run_state = RS_IDLE;
      endcase
    end
  end

  wire nxt_load_active = accept ? 1'b1 : (load_done ? 1'b0 : load_active);
`ifdef OVERLAPPED
  wire nxt_pend_valid  = accept_to_pend ? 1'b1 : (promote_pend ? 1'b0 : pend_valid);
  wire nxt_ready       = !nxt_load_active &&
                         ((nxt_run_state == RS_IDLE) ||
                          (!nxt_pend_valid && !accept_to_run && !promote_pend && next_unit_free));
`else
  // Base design rule: ready is 1 ONLY while the accelerator is idle (after reset & after done)
  wire nxt_ready       = !nxt_load_active && (nxt_run_state == RS_IDLE);
`endif

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      run_state      <= RS_IDLE;
      ready          <= 1'b0;
      start_pass     <= 1'b0;
      job_K          <= 5'd2;
      job_M          <= 8'd0;
      job_s          <= 5'd0;
      job_bias       <= 31'd0;
      out_size       <= 6'd1;
      nb_m1          <= 3'd0;
      last_sz        <= 4'd1;
      pass_base_unit <= 1'b0;
      pass_k_bank    <= 1'b0;
      run_two_units  <= 1'b0;
      run_u0_ready   <= 1'b0;
      run_u1_ready   <= 1'b0;
      br             <= 3'd0;
      bc             <= 3'd0;
      issued_all     <= 1'b0;
      inflight       <= 2'd0;
      wbr            <= 3'd0;
      wbc            <= 3'd0;
      pv             <= 4'd0;
      freed          <= 4'd0;
      since_end      <= 5'd31;
`ifdef OVERLAPPED
      ir_reads_first <= 1'b0;
      pend_valid     <= 1'b0;
      pend_K         <= 5'd2;
      pend_M         <= 8'd0;
      pend_shift     <= 5'd0;
      pend_bias      <= 31'd0;
      pend_size      <= 6'd1;
      pend_nb_m1     <= 3'd0;
      pend_last_sz   <= 4'd1;
      pend_base_unit <= 1'b0;
      pend_two_units <= 1'b0;
      pend_k_bank    <= 1'b0;
      pend_u0_ready  <= 1'b0;
      pend_u1_ready  <= 1'b0;
      load_for_run   <= 1'b0;
`endif
      load_active    <= 1'b0;
`ifndef OVERLAPPED
      img_allow      <= 1'b0;
`endif
    end else begin
      run_state  <= nxt_run_state;
`ifndef OVERLAPPED
      img_allow  <= img_allow_nx;
`endif
      ready      <= nxt_ready;
      start_pass <= can_start;

      if (k_end0)                  since_end <= 5'd0;
      else if (since_end != 5'd31) since_end <= since_end + 5'd1;

      // ---- Loader status updates ----
`ifdef OVERLAPPED
      if (accept_to_run) begin
        load_active  <= 1'b1;
        load_for_run <= 1'b1;
      end else if (accept_to_pend) begin
        load_active  <= 1'b1;
        load_for_run <= 1'b0;
      end else begin
        if (load_done) load_active <= 1'b0;
        if (promote_pend && load_active && !load_for_run) load_for_run <= 1'b1;
      end

      // ---- Pending job slot updates ----
      if (accept_to_pend) begin
        pend_valid     <= 1'b1;
        pend_K         <= cfg_kernel_size;
        pend_M         <= cfg_scale;
        pend_shift     <= cfg_shift;
        pend_bias      <= bias_w;
        pend_size      <= s_w;
        pend_nb_m1     <= nb_m1_w;
        pend_last_sz   <= last_sz_w;
        pend_base_unit <= load_base_unit;
        pend_two_units <= two_u_w;
        pend_k_bank    <= load_k_bank;
        pend_u0_ready  <= 1'b0;
        pend_u1_ready  <= 1'b0;
      end else if (promote_pend) begin
        pend_valid     <= 1'b0;
      end else if (load_active && !load_for_run) begin
        if (first_unit_done || load_done) pend_u0_ready <= 1'b1;
        if (load_done)                    pend_u1_ready <= 1'b1;
      end
`else
      if (accept_to_run) load_active <= 1'b1;
      else if (load_done) load_active <= 1'b0;
`endif

      // ---- Running (compute) job slot updates ----
      if (accept_to_run) begin
        job_K          <= cfg_kernel_size;
        job_M          <= cfg_scale;
        job_s          <= cfg_shift;
        job_bias       <= bias_w;
        out_size       <= s_w;
        nb_m1          <= nb_m1_w;
        last_sz        <= last_sz_w;
        pass_base_unit <= load_base_unit;
        pass_k_bank    <= load_k_bank;
        run_two_units  <= two_u_w;
        run_u0_ready   <= 1'b0;
        run_u1_ready   <= 1'b0;
        br             <= 3'd0;
        bc             <= 3'd0;
        issued_all     <= 1'b0;
        inflight       <= 2'd0;
        wbr            <= 3'd0;
        wbc            <= 3'd0;
        pv             <= 4'd0;
        freed          <= 4'd0;
`ifdef OVERLAPPED
        ir_reads_first <= 1'b0;
      end else if (promote_pend) begin
        job_K          <= pend_K;
        job_M          <= pend_M;
        job_s          <= pend_shift;
        job_bias       <= pend_bias;
        out_size       <= pend_size;
        nb_m1          <= pend_nb_m1;
        last_sz        <= pend_last_sz;
        pass_base_unit <= pend_base_unit;
        pass_k_bank    <= pend_k_bank;
        run_two_units  <= pend_two_units;
        run_u0_ready   <= pend_u0_ready || (load_active && !load_for_run && (first_unit_done || load_done));
        run_u1_ready   <= pend_u1_ready || (load_active && !load_for_run && load_done);
        br             <= 3'd0;
        bc             <= 3'd0;
        issued_all     <= 1'b0;
        inflight       <= 2'd0;
        wbr            <= 3'd0;
        wbc            <= 3'd0;
        pv             <= 4'd0;
        freed          <= 4'd0;
        ir_reads_first <= 1'b0;
`endif
      end else begin
        if (load_active && load_for_run) begin
          if (first_unit_done || load_done) run_u0_ready <= 1'b1;
          if (load_done)                    run_u1_ready <= 1'b1;
        end

        if (blk_done) freed <= freed + 4'd1;

        // Issue side: tile of this start_pass cycle was latched by feeders; go to next
        if (start_pass) begin
`ifdef OVERLAPPED
          ir_reads_first <= (br < 3'd4);
`endif
          if (issue_last) issued_all <= 1'b1;
          else if (bc == nb_m1) begin
            bc <= 3'd0;
            br <= br + 3'd1;
          end else begin
            bc <= bc + i_step;
          end
        end

        // Passes in flight: +1 when started, -1 after their 16th pixel cycle
        inflight <= inflight + {1'b0, start_pass} - {1'b0, last_pix};

        // Write side
        if (pix_run) pv <= pv + 4'd1;
        if (last_pix && !last_wpass) begin
          if (last_wcol) begin
            wbc <= 3'd0;
            wbr <= wbr + 3'd1;
          end else begin
            wbc <= wbc + w_step;
          end
        end
      end
    end
  end

endmodule
