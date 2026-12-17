// kernel_feeder.v - Kernel Feeder Chain (Verilog-2005)
//
// Implements KL[0..7] from simulator.html:
//   - No prefetch buffer and no stall support (Option B): kernel_sram reads are timed
//     exactly like simulator.html `kreads` (requested 1 cycle before the last byte of the
//     current word leaves Col 0's 4-byte register).
//   - Chains Col 1..7 via 2-cycle skew registers (2*c cycle column skew).
//   - Instantiates 8 kernel_gate modules (GATE_SEED = 1,3,5,7,1,3,5,7) driving w_in[191:0].

module kernel_feeder (
  input          clk,    // Clock, rising edge
  input          rst_n,  // Asynchronous active-low reset

  input          start_pass,       // 1-cycle pulse: start a pass (only while busy == 0)
  input  [4:0]   cfg_K,            // K (2..16), latched on start_pass
  input  [4:0]   cfg_gap,          // L - K (0..10), latched on start_pass
  input  [3:0]   cfg_active_cols,  // Active output columns of this pass (1..8)
  input          cfg_k_bank,       // Kernel SRAM bank (0: 0..63, 1: 64..127), latched on start_pass

  // Kernel SRAM read port
  output         k_rd_en,      // Read the next kernel word this cycle (combinational)
  output [7:0]   k_rd_addr,    // Next kernel word to read ({1'b0, k_bank, word[5:0]})
  input  [31:0]  k_rd_data,    // kernel_sram read data, valid in the cycle after k_rd_en

  output [191:0] w_in,      // 24-bit packets to the array top: column c at [24c +: 24]
  output         busy,      // 1 until the last active column has sent its last weight
  output         col0_busy  // 1 while column 0 is still active (new pass may start once 0)
);

  reg        run_active;     // 1 from start_pass until all words are read and column 0 is done
  reg        start_armed;    // The first word of the pass is still to be read and loaded
  reg        k_rd_pending;   // A read was issued last cycle: k_rd_data is valid now
  reg [6:0]  k_word_cnt;     // Next kernel word offset within bank (0..ceil(K^2/4))
  reg        k_bank_q;       // Latched kernel SRAM bank (0 or 1)
  reg [6:0]  k_total_words;  // Latched ceil(K^2/4)
  reg [4:0]  latched_K;      // K of this pass
  reg [4:0]  latched_gap;    // L - K of this pass
  reg [3:0]  latched_cols;   // Active columns of this pass (gates c >= this stay closed)

  reg [31:0] kreg0;      // Column 0 4-byte register; byte 0 is its current weight
  reg [2:0]  kreg0_cnt;  // Weights left in kreg0 (0..4)

  reg        start_col0_reg;  // Starts column 0 gate, the cycle after the first word is loaded
  reg [7:1]  st_pipe0;        // Start pulse, skew stage 1 for columns 1..7
  reg [7:1]  st_pipe1;        // Start pulse, skew stage 2: column c starts 2 cycles after c-1
  reg [7:0]  w_pipe0 [1:7];   // Weight byte, skew stage 1 for columns 1..7
  reg [7:0]  w_pipe1 [1:7];   // Weight byte, skew stage 2: weight seen by column c

  wire [7:0] gate_pop;       // Per column: its gate sends a weight this cycle
  wire [7:0] gate_pop_next;  // Per column: its gate sends a weight next cycle
  wire [7:0] gate_active;    // Per column: its gate is streaming a pass
  wire [7:0] w_col [0:7];    // Weight byte given to each column gate

  // LUT for ceil(K^2 / 4), K in 2..16 (avoids 5x5 multiplier)
  function [6:0] k_words_lut;
    input [4:0] k;  // Kernel size K (2..16)
    begin
      case (k)
        5'd2:  k_words_lut = 7'd1;
        5'd3:  k_words_lut = 7'd3;
        5'd4:  k_words_lut = 7'd4;
        5'd5:  k_words_lut = 7'd7;
        5'd6:  k_words_lut = 7'd9;
        5'd7:  k_words_lut = 7'd13;
        5'd8:  k_words_lut = 7'd16;
        5'd9:  k_words_lut = 7'd21;
        5'd10: k_words_lut = 7'd25;
        5'd11: k_words_lut = 7'd31;
        5'd12: k_words_lut = 7'd36;
        5'd13: k_words_lut = 7'd43;
        5'd14: k_words_lut = 7'd49;
        5'd15: k_words_lut = 7'd57;
        5'd16: k_words_lut = 7'd64;
        default: k_words_lut = 7'd1;
      endcase
    end
  endfunction

  wire [6:0] k_words_w = k_words_lut(cfg_K);  // ceil(K^2/4) for the cfg_K input

  // Timed SRAM read: request next word 1 cycle before the last byte of kreg0 leaves Col 0
  wire last_next = gate_pop_next[0] &&  // Column 0 uses the last kreg0 byte next cycle: read the next word now
                   (((kreg0_cnt == 3'd1) && !gate_pop[0]) ||
                    ((kreg0_cnt == 3'd2) &&  gate_pop[0]));

  assign k_rd_addr = {1'b0, k_bank_q, k_word_cnt[5:0]};

  assign k_rd_en = run_active && !k_rd_pending &&
                   (k_word_cnt < k_total_words) &&
                   (start_armed || last_next);

  // Column 0 gets byte 0 of kreg0; Columns 1..7 get 2-cycle skewed byte from previous column
  assign w_col[0] = kreg0[7:0];
  genvar c;  // Column index
  generate
    for (c = 1; c < 8; c = c + 1) begin : gen_wcol
      assign w_col[c] = w_pipe1[c];
    end
  endgenerate

  // Instantiate 8 kernel_gate modules with seeds 1, 3, 5, 7, 1, 3, 5, 7
  generate
    for (c = 0; c < 8; c = c + 1) begin : gen_gates
      localparam [3:0] SEED_VAL = (c % 4 == 0) ? 4'd1 :  // Drain counter seed: 1, 3, 5, 7 for columns 0..3 and again 4..7
                                  (c % 4 == 1) ? 4'd3 :
                                  (c % 4 == 2) ? 4'd5 : 4'd7;
      wire col_start;  // Start pulse of this column gate (masked if c >= active columns)
      if (c == 0) begin : g_start0
        assign col_start = start_col0_reg;
      end else begin : g_startn
        assign col_start = st_pipe1[c] && (c < latched_cols);
      end
      kernel_gate #(.GATE_SEED(SEED_VAL)) u_gate (
        .clk        (clk),
        .rst_n      (rst_n),
        .start_col  (col_start),
        .cfg_K      (latched_K),
        .cfg_gap    (latched_gap),
        .w_byte     (w_col[c]),
        .req_pop    (gate_pop[c]),
        .pop_next   (gate_pop_next[c]),
        .active_out (gate_active[c]),
        .w_pkt      (w_in[24*c +: 24])
      );
    end
  endgenerate

  assign busy      = run_active || start_col0_reg || (|st_pipe0) || (|st_pipe1) || (|gate_active);
  assign col0_busy = run_active || start_col0_reg || gate_active[0];

  integer i;  // Column loop index

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      run_active     <= 1'b0;
      start_armed    <= 1'b0;
      k_rd_pending   <= 1'b0;
      k_word_cnt     <= 7'd0;
      k_bank_q       <= 1'b0;
      k_total_words  <= 7'd0;
      latched_K      <= 5'd0;
      latched_gap    <= 5'd0;
      latched_cols   <= 4'd0;
      kreg0          <= 32'd0;
      kreg0_cnt      <= 3'd0;
      start_col0_reg <= 1'b0;
      st_pipe0       <= 7'd0;
      st_pipe1       <= 7'd0;
      for (i = 1; i < 8; i = i + 1) begin
        w_pipe0[i] <= 8'd0;
        w_pipe1[i] <= 8'd0;
      end
    end else begin
      start_col0_reg <= 1'b0;

      if (k_rd_pending) begin
        k_rd_pending <= 1'b0;
        if (start_armed) begin
          kreg0          <= k_rd_data;
          kreg0_cnt      <= 3'd4;
          start_armed    <= 1'b0;
          start_col0_reg <= 1'b1;
        end
      end

      if (k_rd_en) begin
        k_rd_pending <= 1'b1;
        k_word_cnt   <= k_word_cnt + 7'd1;
      end

      // 2-cycle skew chain for columns 1..7 ALWAYS advances so a new pass's start_pass
      // can overlap the final 2 cycles of columns 6..7 from the previous pass.
      st_pipe0[1] <= start_col0_reg;
      st_pipe1[1] <= st_pipe0[1];
      w_pipe0[1]  <= w_col[0];
      w_pipe1[1]  <= w_pipe0[1];
      for (i = 2; i < 8; i = i + 1) begin
        st_pipe0[i] <= st_pipe1[i-1];
        st_pipe1[i] <= st_pipe0[i];
        w_pipe0[i]  <= w_col[i-1];
        w_pipe1[i]  <= w_pipe0[i];
      end

      if (start_pass) begin
        run_active     <= 1'b1;
        start_armed    <= 1'b1;
        k_rd_pending   <= 1'b0;
        k_word_cnt     <= 7'd0;
        k_bank_q       <= cfg_k_bank;
        k_total_words  <= k_words_w;
        latched_K      <= cfg_K;
        latched_gap    <= cfg_gap;
        latched_cols   <= cfg_active_cols;
        kreg0_cnt      <= 3'd0;
        start_col0_reg <= 1'b0;
      end else begin
        // Column 0 4-byte shift register pop/refill (timed read arrives right when kreg0_cnt == 1)
        if (gate_pop[0]) begin
          if (kreg0_cnt == 3'd1) begin
            if (k_rd_pending && !start_armed) begin
              kreg0     <= k_rd_data;
              kreg0_cnt <= 3'd4;
            end else begin
              kreg0     <= 32'd0;
              kreg0_cnt <= 3'd0;
            end
          end else if (kreg0_cnt > 3'd1) begin
            kreg0     <= {8'd0, kreg0[31:8]};
            kreg0_cnt <= kreg0_cnt - 3'd1;
          end
        end

        // Clear run_active once all words are fetched and Col 0 gate has finished
        if (run_active && !start_armed && !k_rd_pending && !start_col0_reg &&
            (k_word_cnt >= k_total_words) && !gate_active[0]) begin
          run_active <= 1'b0;
          kreg0_cnt  <= 3'd0;
        end
      end
    end
  end

endmodule
