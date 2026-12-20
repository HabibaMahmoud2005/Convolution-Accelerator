// Handles the image SRAM read timing for the 8 row lanes.
//
// This module controls the two read ports of image_sram and the load/shift
// signals of row_feeder. Its main job is to make sure each pixel reaches
// x_in[r] at the same time its corresponding weight reaches PE(r,0).
//
// Tile mapping (see docs/tasks/subteam_input.md):
//   - PE(r,c) computes out[R0+r][C0+c], where sr and sc are the number of
//     active rows and columns in the current tile (1..8).
//
//   - Each input row needs Lr = sc + K - 1 pixels. We stream L = ceil(Lr/4)*4
//     pixels instead, so every kernel row starts at a word boundary.
//     The extra L - K cycles are passed to kernel_feeder as pass_gap.
//
//   - Lane r reads K input rows, starting from R0+r, and L pixels from each
//     row, beginning at column C0.
//     The stream index is n = i*L + q, with q ranging from 0 to L-1.
//     Pixels where q >= Lr are not needed, so they are neither read nor shifted.
//
// Timing contract (s is the cycle where start_pass is asserted for both
// image_reader and kernel_feeder):
//   - SRAM read request for pixel n of lane r : s + 2 + n + r
//   - ld_en for that word (data is valid)      : s + 3 + n + r
//   - Pixel n appears on x_in[r]               : s + 4 + n + r
//     The corresponding weight reaches PE(r,0) in the same cycle.
//
//   - shift_en[r] is asserted when the current pixel is presented, provided
//     q < Lr, so row_feeder advances to the next pixel.
//     If loading and shifting happen together, the load takes priority inside
//     row_feeder.
//
// Port assignment:
//   The two SRAM ports are assigned to fixed lane groups, so no arbiter is
//   needed. Since L is a multiple of 4 and C0 is a multiple of 8, lane r only
//   requests a new word when (t - r) mod 4 == 0.
//
//   This means no more than one lane in each group needs a word in the same
//   cycle:
//     - Port A (rd0/ld0) handles lanes 0..3.
//     - Port B (rd1/ld1) handles lanes 4..7.
//
// To avoid maintaining separate counters for all 8 lanes, only lane 0 has
// its own (i, q) counters. The decoded control signals are then passed through
// a delay line, allowing each following lane to run the same sequence r cycles
// later. This also avoids needing separate division logic for every lane.
//
// All outputs are registered, meaning the SRAM control pins are driven
// directly from flip-flops.
//
// There is no stall input in Option B. Once a pass starts, it runs until
// completion. A new start_pass can be accepted when pipe_busy == 0, which
// means the lane-0 counter has finished and read pipeline stages 1..6 are empty.
//
// The remaining operations of the previous pass (lane 7's final read, loads,
// and shifts) can overlap with the beginning of the next pass. To keep the two
// passes separate, shift pipeline stages carry a pass_id tag and use the
// corresponding pass's sr value (rows_q / rows_prev).
//
// Configuration inputs (cfg_*) are captured when start_pass is asserted,
// so they can safely change afterwards.
//
// In tile mode, ld*_skip from row_feeder is not needed because C0 is always
// a multiple of 4. Connect it directly to 0.

module image_reader (
  input             clk,    // Clock, rising edge
  input             rst_n,  // Asynchronous active-low reset

  input             start_pass,  // 1-cycle pulse, same cycle as kernel_feeder.start_pass
  input      [5:0]  cfg_R0,      // First output row of the tile (multiple of 8)
  input      [5:0]  cfg_C0,      // First output column of the tile (multiple of 8)
  input      [3:0]  cfg_rows,      // sr: active PE rows (1..8)
  input      [3:0]  cfg_cols,      // sc: active PE columns (1..8)
  input      [4:0]  cfg_K,         // K (2..16)
  input             cfg_base_unit, // Starting image SRAM unit for rows 0..31 (0 or 1)
  input      [2:0]  cfg_agg_h,     // 0: normal tile; 1..4: row-aggregated bottom-block height

  output     [4:0]  pass_gap,  // L - K for kernel_feeder.cfg_gap (from the cfg_* inputs)

  // image_sram read port A (rows 0..3) and port B (rows 4..7)
  output reg        rd0_en,    // Read port A this cycle (serves lanes 0..3)
  output reg        rd0_unit,  // Macro for read A = row[5]
  output reg [8:0]  rd0_addr,  // Read A address {row[4:0], word[3:0]}
  output reg        rd1_en,    // Read port B this cycle (serves lanes 4..7)
  output reg        rd1_unit,  // Macro for read B = row[5]
  output reg [8:0]  rd1_addr,  // Read B address {row[4:0], word[3:0]}

  // row_feeder controls (ld*_data comes from image_sram rd*_data)
  output reg        ld0_en,    // row_feeder: load port A data (the cycle after rd0_en)
  output reg [2:0]  ld0_row,   // row_feeder: lane loaded from port A (0..3)
  output reg        ld1_en,    // row_feeder: load port B data (the cycle after rd1_en)
  output reg [2:0]  ld1_row,   // row_feeder: lane loaded from port B (4..7)
  output reg [7:0]  shift_en,  // row_feeder: per lane, move to the next pixel

  output            busy,       // 1 while this pass still drives any output
  output            pipe_busy,  // 1 while lane-0 counter or read delay stages 1..6 are active
  output            rd_busy     // 1 while any SRAM read of this pass is pending or on the pins
);

  // ---------------------------------------------------------------------------
  // Pass geometry from the (unlatched) cfg inputs: used on start_pass and for pass_gap
  // ---------------------------------------------------------------------------
  wire [4:0] lr_in  = {1'b0, cfg_cols} + cfg_K - 5'd1;  // Lr = sc + K - 1 pixels needed per input row (2..23)
  wire [4:0] lr_p3  = lr_in + 5'd3;                     // Lr + 3 (<= 26), used to round Lr up to a multiple of 4
  wire [4:0] l_in   = {lr_p3[4:2], 2'b00};              // L = ceil(Lr/4)*4 pixels streamed per input row (4..24)
  assign pass_gap   = l_in - cfg_K;                         // 0..10

  // ---------------------------------------------------------------------------
  // Latched pass configuration
  // ---------------------------------------------------------------------------
  reg [5:0] r0_q;    // Latched R0
  reg [3:0] c0w_q;   // Latched C0 / 4: first word of each row segment
  reg [3:0] rows_q;      // Latched sr (lanes >= sr stay idle)
  reg [3:0] rows_prev;   // Previous pass's sr (for overlapping shift_en tail)
  reg       pass_id;     // Toggles on every start_pass to tag act_d stages
  reg [4:0] k_q;         // Latched K
  reg [4:0] lr_q;        // Latched Lr
  reg [4:0] l_q;         // Latched L
  reg       base_unit_q; // Latched starting image SRAM unit for rows 0..31
  reg [2:0] agg_h_q;     // Latched cfg_agg_h (0: normal, 1..4: aggregated height)

  // ---------------------------------------------------------------------------
  // Lane-0 position counter: n = i*L + q, runs for K*L cycles from cycle s+1
  // ---------------------------------------------------------------------------
  reg       run;    // 1 while the lane-0 counter runs (K*L cycles)
  reg [3:0] i_cnt;  // Lane 0 kernel row i (0..K-1)
  reg [4:0] q_cnt;  // Lane 0 column offset q (0..L-1)

  // Stage 0 = lane-0 state decoded now; stage k = the same state k cycles ago
  wire       act0 = run && (q_cnt < lr_q);          // Lane 0 pixel is real (q < Lr): it must be shifted out
  wire       rdw0 = act0 && (q_cnt[1:0] == 2'b00);  // Lane 0 needs a new word at this pixel (q % 4 == 0)

  reg  [9:1] act_d;  // act0 delayed 1..9 cycles (shift_en uses stages 2..9)
  reg  [9:1] pid_d;  // pass_id delayed 1..9 cycles alongside act_d
  reg  [7:1] rdw_d;  // rdw0 delayed 1..7 cycles (reads use stages 0..7)
  reg  [27:0] i_d;   // i_cnt delayed 1..7 cycles, 4 bits per stage
  reg  [20:0] qw_d;  // q/4 delayed 1..7 cycles, 3 bits per stage

  wire [9:0]  act_w  = {act_d, act0};       // act stages 0..9: stage k = lane-0 state k cycles ago
  wire [9:0]  pid_w  = {pid_d, pass_id};    // pass_id stages 0..9
  wire [7:0]  rdw_w  = {rdw_d, rdw0};       // rdw stages 0..7: lane r reads when stage r is 1
  wire [31:0] i_w    = {i_d,  i_cnt};       // i stages 0..7: stage r at [4r +: 4]
  wire [23:0] qw_w   = {qw_d, q_cnt[4:2]};  // q/4 stages 0..7: stage r at [3r +: 3]

  // ---------------------------------------------------------------------------
  // Read selection for the next cycle: lane r uses stage r
  // (at most one candidate per port, so an OR-style select is enough)
  // ---------------------------------------------------------------------------
  reg       a_en;    // A lane of rows 0..3 needs a word: read A next cycle
  reg       b_en;    // A lane of rows 4..7 needs a word: read B next cycle
  reg [2:0] a_lane;  // That lane (0..3)
  reg [2:0] b_lane;  // That lane (4..7)
  reg [3:0] a_i;     // Its kernel row i
  reg [3:0] b_i;     // Its kernel row i
  reg [2:0] a_qw;    // Its word offset q/4
  reg [2:0] b_qw;    // Its word offset q/4
  integer   r;       // Lane loop index

  always @(*) begin
    a_en = 1'b0; a_lane = 3'd0; a_i = 4'd0; a_qw = 3'd0;
    b_en = 1'b0; b_lane = 3'd4; b_i = 4'd0; b_qw = 3'd0;
    for (r = 0; r < 4; r = r + 1) begin
      if (rdw_w[r] && (r < rows_q)) begin
        a_en = 1'b1; a_lane = r; a_i = i_w[4*r +: 4]; a_qw = qw_w[3*r +: 3];
      end
    end
    for (r = 4; r < 8; r = r + 1) begin
      if (rdw_w[r] && (r < rows_q)) begin
        b_en = 1'b1; b_lane = r; b_i = i_w[4*r +: 4]; b_qw = qw_w[3*r +: 3];
      end
    end
  end

  // Map PE lane (0..7) -> {block_col_offset[2:0], sub_row[2:0]} for normal (ah=0) or row-agg (ah=1..4)
  function [5:0] map_lane;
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

  wire [5:0] a_map  = map_lane(a_lane, agg_h_q);
  wire [5:0] b_map  = map_lane(b_lane, agg_h_q);
  wire [2:0] a_grp  = a_map[5:3];
  wire [2:0] a_sub  = a_map[2:0];
  wire [2:0] b_grp  = b_map[5:3];
  wire [2:0] b_sub  = b_map[2:0];

  // Image row = R0 + sub_row + i (<= 63); word = C0/4 + 2*grp + q/4 (<= 15)
  wire [6:0] a_row  = {1'b0, r0_q} + {4'd0, a_sub} + {3'd0, a_i};
  wire [6:0] b_row  = {1'b0, r0_q} + {4'd0, b_sub} + {3'd0, b_i};
  wire [3:0] a_word = c0w_q + {a_grp, 1'b0} + {1'b0, a_qw};
  wire [3:0] b_word = c0w_q + {b_grp, 1'b0} + {1'b0, b_qw};

  // Shift for lane r uses stage r+2 (2 cycles after its read stage), tagged with its pass's sr
  reg [7:0] shift_nx;  // shift_en for the next cycle (lane r uses stage r+2)
  reg [3:0] r_lim;
  always @(*) begin
    for (r = 0; r < 8; r = r + 1) begin
      r_lim = (pid_w[r + 2] == pass_id) ? rows_q : rows_prev;
      shift_nx[r] = act_w[r + 2] && (r < r_lim);
    end
  end

  reg [2:0] rd0_lane;  // Lane of the read A in flight (becomes ld0_row)
  reg [2:0] rd1_lane;  // Lane of the read B in flight (becomes ld1_row)

  assign busy      = run || (|act_d) || (|rdw_d) || rd0_en || rd1_en || ld0_en || ld1_en || (|shift_en);
  assign pipe_busy = run || (|rdw_d[6:1]);
  assign rd_busy   = run || (|rdw_d) || rd0_en || rd1_en;

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      r0_q     <= 6'd0;
      c0w_q    <= 4'd0;
      rows_q      <= 4'd0;
      rows_prev   <= 4'd0;
      pass_id     <= 1'b0;
      k_q         <= 5'd0;
      lr_q        <= 5'd0;
      l_q         <= 5'd0;
      base_unit_q <= 1'b0;
      agg_h_q     <= 3'd0;
      run         <= 1'b0;
      i_cnt       <= 4'd0;
      q_cnt       <= 5'd0;
      act_d       <= 9'd0;
      pid_d       <= 9'd0;
      rdw_d    <= 7'd0;
      i_d      <= 28'd0;
      qw_d     <= 21'd0;
      rd0_en   <= 1'b0;
      rd0_unit <= 1'b0;
      rd0_addr <= 9'd0;
      rd1_en   <= 1'b0;
      rd1_unit <= 1'b0;
      rd1_addr <= 9'd0;
      rd0_lane <= 3'd0;
      rd1_lane <= 3'd4;
      ld0_en   <= 1'b0;
      ld0_row  <= 3'd0;
      ld1_en   <= 1'b0;
      ld1_row  <= 3'd4;
      shift_en <= 8'd0;
    end else begin
      // Lane-0 counter
      if (start_pass) begin
        r0_q        <= cfg_R0;
        c0w_q       <= cfg_C0[5:2];
        rows_prev   <= rows_q;
        rows_q      <= cfg_rows;
        pass_id     <= ~pass_id;
        k_q         <= cfg_K;
        lr_q        <= lr_in;
        l_q         <= l_in;
        base_unit_q <= cfg_base_unit;
        agg_h_q     <= cfg_agg_h;
        run    <= 1'b1;
        i_cnt  <= 4'd0;
        q_cnt  <= 5'd0;
      end else if (run) begin
        if (q_cnt == l_q - 5'd1) begin
          q_cnt <= 5'd0;
          if ({1'b0, i_cnt} == k_q - 5'd1) run   <= 1'b0;
          else                             i_cnt <= i_cnt + 4'd1;
        end else begin
          q_cnt <= q_cnt + 5'd1;
        end
      end

      // Delay line of the decoded lane-0 state
      act_d   <= {act_d[8:1], act0};
      pid_d   <= {pid_d[8:1], pass_id};
      rdw_d   <= {rdw_d[6:1], rdw0};
      i_d     <= {i_d[23:0],  i_cnt};
      qw_d    <= {qw_d[17:0], q_cnt[4:2]};

      // SRAM reads (registered)
      rd0_en   <= a_en;
      rd0_unit <= base_unit_q ^ a_row[5];
      rd0_addr <= {a_row[4:0], a_word};
      rd0_lane <= a_lane;
      rd1_en   <= b_en;
      rd1_unit <= base_unit_q ^ b_row[5];
      rd1_addr <= {b_row[4:0], b_word};
      rd1_lane <= b_lane;

      // Row feeder loads: one cycle after the read, when the SRAM data is valid
      ld0_en  <= rd0_en;
      ld0_row <= rd0_lane;
      ld1_en  <= rd1_en;
      ld1_row <= rd1_lane;

      shift_en <= shift_nx;
    end
  end

endmodule
