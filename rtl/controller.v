// controller.v - Top-level job controller of the convolution accelerator (Verilog-2005)
//
// One job = load (kernel + image into SRAM) -> 8x8 tile passes -> stream out -> done.
// Base design: ready is 1 only while idle, so jobs never overlap.
//
//   ST_IDLE  ready = 1. On start && ready (the accept edge): latch K, M, s, S = N-K+1 and give
//            start_load to input_loader on the same edge (the loader samples cfg_* there).
//   ST_LOAD  wait for input_loader.load_done.
//   ST_WAIT  start the next tile pass once image_reader and kernel_feeder are idle and the
//            output SRAM half of this tile's block is free (block br needs blk_done of br-2).
//   ST_PASS  pass running (no stalls, Option B). Count the 16 pix_valid cycles of
//            output_stage and turn each one into one output_sram write. After the 16th:
//            next tile, or ST_FLUSH after the last tile.
//   ST_FLUSH wait for output_streamer.last_sent -> done (1 cycle) -> ST_IDLE.
//
// Tile order (simulator passes(0)): br = 0..nb-1 (outer), bc = 0..nb-1 (inner), nb = ceil(S/8).
// Tile (br, bc): R0 = 8br, C0 = 8bc, sr = min(8, S-8br) rows, sc = min(8, S-8bc) columns.
// Output block br = output rows 8br..8br+sr-1 = all tiles of tile row br; it uses SRAM half br%2.
//
// output_stage pixel order of one pass (pv = 0..15 counts the pix_valid cycles):
//   pv 0..7  : tile columns 0..3, tile row 7-pv    (lane k = column 3-k)
//   pv 8..15 : tile columns 4..7, tile row 15-pv   (lane k = column 7-k)
// so the write is: row = (R0 + 7 - pv[2:0]) % 16 = {br[0], ~pv[2:0]}, word = C0/4 + pv[3],
// byte b real when 4*pv[3] + b < sc, and nothing is written for tile rows >= sr.

module controller (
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

  // output_stage configuration (must stay stable for the whole job)
  output reg [7:0] job_M,            // Latched M (cfg_scale)
  output reg [4:0] job_s,            // Latched s (cfg_shift)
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
  localparam ST_WAIT  = 3'd2;  // Waiting until the next pass can start
  localparam ST_PASS  = 3'd3;  // Pass running; output writes happen here
  localparam ST_FLUSH = 3'd4;  // All passes written; waiting for the streamer to finish

  reg [2:0] state;      // Current FSM state
  reg [2:0] nb_m1;      // ceil(S/8) - 1: index of the last tile row / column
  reg [3:0] last_sz;    // Size of the last tile row / column: S - 8*nb_m1 (1..8)
  reg [2:0] br;         // Tile row of the current pass (= output block index)
  reg [2:0] bc;         // Tile column of the current pass
  reg [3:0] pv;         // pix_valid cycles seen in the current pass (0..15)
  reg [3:0] freed;      // Output blocks fully read by the streamer in this job (blk_done count)

  wire accept = start && ready;                        // Job accepted on this edge
  wire [5:0] s_w = cfg_image_size[5:0] - {1'b0, cfg_kernel_size} + 6'd1;  // S of the job being accepted (1..63)

  assign start_load = accept;
  assign done       = (state == ST_FLUSH) && last_sent;

  // Current tile geometry (from registers only; stable from start_pass to the end of the pass)
  assign pass_R0   = {br, 3'b000};
  assign pass_C0   = {bc, 3'b000};
  assign pass_rows = (br == nb_m1) ? last_sz : 4'd8;
  assign pass_cols = (bc == nb_m1) ? last_sz : 4'd8;

  // Output block br may be written only when block br-2 (same half) was read: br < freed + 2
  wire half_free = ({1'b0, br} < (freed + 4'd2));
  wire can_start = !ir_busy && !kf_busy && half_free;

  // Output SRAM writes from the output_stage pixel stream
  wire       last_pix  = pix_valid && (pv == 4'd15);    // 16th pixel cycle of the pass
  wire       last_tile_col = (bc == nb_m1);             // This pass is the last of its block
  wire [2:0] tile_row  = ~pv[2:0];                      // Tile row of this pixel cycle (7 down to 0)
  assign out_wr_en   = (state == ST_PASS) && pix_valid && ({1'b0, tile_row} < pass_rows);
  assign out_wr_row  = {br[0], tile_row};
  assign out_wr_word = {bc, pv[3]};
  assign out_wr_byte_en[0] = ({pv[3], 2'd0} < pass_cols[2:0]) || pass_cols[3];
  assign out_wr_byte_en[1] = ({pv[3], 2'd1} < pass_cols[2:0]) || pass_cols[3];
  assign out_wr_byte_en[2] = ({pv[3], 2'd2} < pass_cols[2:0]) || pass_cols[3];
  assign out_wr_byte_en[3] = ({pv[3], 2'd3} < pass_cols[2:0]) || pass_cols[3];
  assign blk_push    = (state == ST_PASS) && last_pix && last_tile_col;

  // Next state (also drives the registered ready)
  reg [2:0] nxt;  // State after this edge
  always @(*) begin
    nxt = state;
    case (state)
      ST_IDLE:  if (accept)    nxt = ST_LOAD;
      ST_LOAD:  if (load_done) nxt = ST_WAIT;
      ST_WAIT:  if (can_start) nxt = ST_PASS;
      ST_PASS:  if (last_pix)  nxt = (last_tile_col && (br == nb_m1)) ? ST_FLUSH : ST_WAIT;
      ST_FLUSH: if (last_sent) nxt = ST_IDLE;
      default:                 nxt = ST_IDLE;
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
      out_size   <= 6'd1;
      nb_m1      <= 3'd0;
      last_sz    <= 4'd1;
      br         <= 3'd0;
      bc         <= 3'd0;
      pv         <= 4'd0;
      freed      <= 4'd0;
    end else begin
      state      <= nxt;
      ready      <= (nxt == ST_IDLE);
      start_pass <= (state == ST_WAIT) && can_start;

      if (accept) begin
        job_K    <= cfg_kernel_size;
        job_M    <= cfg_scale;
        job_s    <= cfg_shift;
        out_size <= s_w;
        nb_m1    <= (s_w - 6'd1) >> 3;
        last_sz  <= {1'b0, (s_w[2:0] - 3'd1)} + 4'd1;   // ((S-1) % 8) + 1
        br       <= 3'd0;
        bc       <= 3'd0;
        freed    <= 4'd0;
      end else if (blk_done) begin
        freed    <= freed + 4'd1;
      end

      if (state == ST_WAIT && can_start) pv <= 4'd0;
      else if (state == ST_PASS && pix_valid) pv <= pv + 4'd1;

      if (state == ST_PASS && last_pix) begin
        if (last_tile_col) begin
          bc <= 3'd0;
          if (br != nb_m1) br <= br + 3'd1;
        end else begin
          bc <= bc + 3'd1;
        end
      end
    end
  end

endmodule
