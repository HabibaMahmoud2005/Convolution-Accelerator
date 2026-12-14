// controller.v - Top-level job controller of the convolution accelerator (Verilog-2005)
//
// One job = load (kernel + image into SRAM) -> 8x8 tile passes -> stream out -> done.
// Base design: ready is 1 only while idle, so jobs never overlap.
//
//   ST_IDLE  ready = 1. On start && ready (the accept edge): latch K, M, s, S = N-K+1 and give
//            start_load to input_loader on the same edge (the loader samples cfg_* there).
//   ST_LOAD  wait for input_loader.load_done.
//   ST_RUN   two independent sides, both walking the tiles in the same order:
//            - issue side (br, bc): start the next tile pass when image_reader and kernel_feeder
//              are idle, at least 12 cycles have passed since the previous pass's last weight
//              (since_end >= GAP_END), at most 2 passes are in flight and the output SRAM half of
//              its block is free (block br needs blk_done of block br-2). It does NOT wait for the
//              previous pass's output: that pass drains while the next one starts (option 1).
//            - write side (wbr, wbc): count the 16 pix_valid cycles of each pass and turn each one
//              into one output_sram write; after the 16th, move to the next tile.
//            After the last write of the last tile: ST_FLUSH.
//   ST_FLUSH wait for output_streamer.last_sent -> done (1 cycle) -> ST_IDLE.
//
// Why the overlap is safe: with E = the cycle the previous pass's last weight leaves the feeder
// (k_end0), PE(0,0) drains at E + 15 and columns 4..7 at E + 23. The next pass starts at
// start' >= E + 12, so its first weight reaches PE(r,c) at start' + 4 + r + 2c, after that PE's
// drain; nothing is lost or mixed (the feeder-idle check alone is not enough: after a narrow
// pass the feeders go idle long before the drain). Its pixels reach output_stage about ml' + 23
// cycles after start', after the previous pass's 16 pixel cycles. At most 2 passes are in flight.
//
// Tile order (simulator passes(0)): br = 0..nb-1 (outer), bc = 0..nb-1 (inner), nb = ceil(S/8).
// Tile (br, bc): R0 = 8br, C0 = 8bc, sr = min(8, S-8br) rows, sc = min(8, S-8bc) columns.
// Output block br = output rows 8br..8br+sr-1 = all tiles of tile row br; it uses SRAM half br%2.
//
// output_stage pixel order of one pass (pv = 0..15 counts the pix_valid cycles):
//   pv 0..7  : tile columns 0..3, tile row 7-pv    (lane k = column 3-k)
//   pv 8..15 : tile columns 4..7, tile row 15-pv   (lane k = column 7-k)
// so the write is: row = (R0 + 7 - pv[2:0]) % 16 = {wbr[0], ~pv[2:0]}, word = C0/4 + pv[3],
// byte b real when 4*pv[3] + b < sc, and nothing is written for tile rows >= sr.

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
  output reg       ready,            // 1 while idle (0 in reset); accept = start && ready
  output           done,             // 1-cycle pulse the cycle after the last output word

  // input_loader
  output           start_load,       // = accept: the loader samples cfg_* on this same edge
  input            load_done,        // Pulse: last image word written to image_sram

  // Pass control (image_reader + kernel_feeder; both latch these on start_pass)
  output reg       start_pass,       // 1-cycle pulse: start one tile pass
  output     [5:0] pass_R0,          // First output row of the tile (8*br)
  output     [5:0] pass_C0,          // First output column of the tile (8*bc)
  output     [3:0] pass_rows,        // sr: active tile rows (1..8)
  output     [3:0] pass_cols,        // sc: active tile columns (1..8)
  output reg [4:0] job_K,            // Latched K
  input            ir_busy,          // image_reader still running a pass
  input            kf_busy,          // kernel_feeder still running a pass
  input            k_end0,           // Column-0 end packet (last weight of a pass) on w_in this cycle

  // output_stage configuration (must stay stable for the whole job)
  output reg [7:0] job_M,            // Latched M (cfg_scale)
  output reg [4:0] job_s,            // Latched s (cfg_shift)
  output reg [30:0] job_bias,        // Round bias (s==0 ? 0 : 2^(s-1)), computed once on the accept edge
  input            pix_valid,        // output_stage pix_valid (all 4 lanes are equal)

  // output_sram write port
  output           out_wr_en,        // Write one output word this cycle
  output     [3:0] out_wr_row,       // Output row % 16
  output     [3:0] out_wr_word,      // Output column / 4
  output     [3:0] out_wr_byte_en,   // Memory byte b is a real pixel (column 4*word + b < S)

  // output_streamer
  output reg [5:0] out_size,         // Latched S = N - K + 1 (stable for the whole job)
  output           blk_push,         // Pulse: an output block is complete in output_sram
  input            blk_done,         // Pulse: the streamer finished reading one block's half
  input            last_sent         // Pulse: the last output word of the job was transferred
);

  localparam ST_IDLE  = 3'd0;  // Waiting for a job (ready = 1)
  localparam ST_LOAD  = 3'd1;  // input_loader is filling the SRAMs
  localparam ST_RUN   = 3'd2;  // Passes being issued and their outputs written
  localparam ST_FLUSH = 3'd4;  // All passes written; waiting for the streamer to finish

  reg [2:0] state;       // Current FSM state
  reg [2:0] nb_m1;       // ceil(S/8) - 1: index of the last tile row / column
  reg [3:0] last_sz;     // Size of the last tile row / column: S - 8*nb_m1 (1..8)
  reg [2:0] br;          // Issue side: tile row of the next pass to start (= its output block)
  reg [2:0] bc;          // Issue side: tile column of the next pass to start
  reg       issued_all;  // Issue side: every pass of the job has been started
  reg [1:0] inflight;    // Passes started whose 16 pixel cycles are not all written (0..2)
  reg [2:0] wbr;         // Write side: tile row of the pass whose pixels come next
  reg [2:0] wbc;         // Write side: tile column of the pass whose pixels come next
  reg [3:0] pv;          // Write side: pix_valid cycles seen of that pass (0..15)
  reg [3:0] freed;       // Output blocks fully read by the streamer in this job (blk_done count)
  reg [4:0] since_end;   // Cycles since the last column-0 end packet, minus 1 (saturates at 31)

  wire accept = start && ready;                        // Job accepted on this edge
  wire [5:0] s_w = cfg_image_size[5:0] - {1'b0, cfg_kernel_size} + 6'd1;  // S of the job being accepted (1..63)

  assign start_load = accept;
  assign done       = (state == ST_FLUSH) && last_sent;

  // Issue-side tile geometry (registers only; br/bc advance at the end of the start_pass cycle)
  assign pass_R0   = {br, 3'b000};
  assign pass_C0   = {bc, 3'b000};
  assign pass_rows = (br == nb_m1) ? last_sz : 4'd8;
  assign pass_cols = (bc == nb_m1) ? last_sz : 4'd8;

  // Output block br may be written only when block br-2 (same half) was read: br < freed + 2
  wire half_free = ({1'b0, br} < (freed + 4'd2));
  // Spacing after the previous pass's last weight (E = cycle of k_end0, start' = E + since_end + 2):
  //  - the array drains at E + 15 (cols 0..3) and E + 23 (cols 4..7): the next pass's first weight
  //    (start' + 4 + r + 2c in PE(r,c)) must come after the drain, so no weight is lost or mixed;
  //  - mux_director is busy until about E + 32: the next end packet (start' + 4 + ml' + 8 at the
  //    bottom) must come after that, which needs more spacing only when ml' is tiny (K = 2, L = 4).
  //  GAP_END = 10 gives start' = E + 12 exactly (PE(0,0) gets its first new weight 1 cycle after
  //  its drain); tb_top_monitor.v reports weight-lost/mixed errors at 9 and none at 10.
  //  GAP_SHORT = 14 keeps the mux_director rule for ml' = 5. With today's tile order it never
  //  binds (a short pass always follows a full-width one, whose feeders stay busy to about E + 15).
  wire short_next = (job_K == 5'd2) && (pass_cols <= 4'd3);
  wire gap_ok     = (since_end >= (short_next ? GAP_SHORT : GAP_END));
  wire can_start  = (state == ST_RUN) && !issued_all && !start_pass && (inflight != 2'd2) &&
                    !ir_busy && !kf_busy && half_free && gap_ok;
  wire issue_last = (br == nb_m1) && (bc == nb_m1);    // The tile being started is the last one

  // Write side: output SRAM writes from the output_stage pixel stream
  wire [3:0] w_rows    = (wbr == nb_m1) ? last_sz : 4'd8;  // sr of the pass being written
  wire [3:0] w_cols    = (wbc == nb_m1) ? last_sz : 4'd8;  // sc of the pass being written
  wire       pix_run   = (state == ST_RUN) && pix_valid;   // One pixel cycle of the pass being written
  wire       last_pix  = pix_run && (pv == 4'd15);          // 16th pixel cycle of that pass
  wire       last_wcol = (wbc == nb_m1);                    // That pass is the last of its block
  wire       last_wpass = last_wcol && (wbr == nb_m1);      // That pass is the last of the job
  wire [2:0] tile_row  = ~pv[2:0];                          // Tile row of this pixel cycle (7 down to 0)
  assign out_wr_en   = pix_run && ({1'b0, tile_row} < w_rows);
  assign out_wr_row  = {wbr[0], tile_row};
  assign out_wr_word = {wbc, pv[3]};
  assign out_wr_byte_en[0] = ({pv[3], 2'd0} < w_cols[2:0]) || w_cols[3];
  assign out_wr_byte_en[1] = ({pv[3], 2'd1} < w_cols[2:0]) || w_cols[3];
  assign out_wr_byte_en[2] = ({pv[3], 2'd2} < w_cols[2:0]) || w_cols[3];
  assign out_wr_byte_en[3] = ({pv[3], 2'd3} < w_cols[2:0]) || w_cols[3];
  assign blk_push    = last_pix && last_wcol;

  // Next state (also drives the registered ready)
  reg [2:0] nxt;  // State after this edge
  always @(*) begin
    nxt = state;
    case (state)
      ST_IDLE:  if (accept)                  nxt = ST_LOAD;
      ST_LOAD:  if (load_done)               nxt = ST_RUN;
      ST_RUN:   if (last_pix && last_wpass)  nxt = ST_FLUSH;
      ST_FLUSH: if (last_sent)               nxt = ST_IDLE;
      default:                               nxt = ST_IDLE;
    endcase
  end

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state      <= ST_IDLE;
      ready      <= 1'b0;
      start_pass <= 1'b0;
      job_K      <= 5'd2;
      job_M      <= 8'd0;
      job_s      <= 5'd0;
      job_bias   <= 31'd0;
      out_size   <= 6'd1;
      nb_m1      <= 3'd0;
      last_sz    <= 4'd1;
      br         <= 3'd0;
      bc         <= 3'd0;
      issued_all <= 1'b0;
      inflight   <= 2'd0;
      wbr        <= 3'd0;
      wbc        <= 3'd0;
      pv         <= 4'd0;
      freed      <= 4'd0;
      since_end  <= 5'd31;
    end else begin
      state      <= nxt;
      if (k_end0)                    since_end <= 5'd0;
      else if (since_end != 5'd31)   since_end <= since_end + 5'd1;
      ready      <= (nxt == ST_IDLE);
      start_pass <= can_start;

      if (accept) begin
        job_K      <= cfg_kernel_size;
        job_M      <= cfg_scale;
        job_s      <= cfg_shift;
        job_bias   <= (cfg_shift == 5'd0) ? 31'd0 : (31'd1 << (cfg_shift - 5'd1));  // once per job
        out_size   <= s_w;
        nb_m1      <= (s_w - 6'd1) >> 3;
        last_sz    <= {1'b0, (s_w[2:0] - 3'd1)} + 4'd1;   // ((S-1) % 8) + 1
        br         <= 3'd0;
        bc         <= 3'd0;
        issued_all <= 1'b0;
        inflight   <= 2'd0;
        wbr        <= 3'd0;
        wbc        <= 3'd0;
        pv         <= 4'd0;
        freed      <= 4'd0;
      end else begin
        if (blk_done) freed <= freed + 4'd1;

        // Issue side: the tile of this start_pass cycle was latched by the feeders; go to the next
        if (start_pass) begin
          if (issue_last) issued_all <= 1'b1;
          else if (bc == nb_m1) begin
            bc <= 3'd0;
            br <= br + 3'd1;
          end else begin
            bc <= bc + 3'd1;
          end
        end

        // Passes in flight: +1 when started, -1 after their 16th pixel cycle
        inflight <= inflight + {1'b0, start_pass} - {1'b0, last_pix};

        // Write side
        if (pix_run) pv <= pv + 4'd1;                  // wraps to 0 after the 16th
        if (last_pix && !last_wpass) begin
          if (last_wcol) begin
            wbc <= 3'd0;
            wbr <= wbr + 3'd1;
          end else begin
            wbc <= wbc + 3'd1;
          end
        end
      end
    end
  end

endmodule