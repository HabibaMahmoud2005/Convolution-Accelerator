// tb_feeders.v - Unit testbench for Option B row_feeder, kernel_gate, and kernel_feeder + kernel_sram
//
// Verifies:
//   1. row_feeder: dual-port loads (skip=1, skip=3), shifting, and simultaneous load + shift on different rows.
//   2. kernel_feeder + kernel_sram (real PDK macro) with simulator-exact timed reads:
//      - (2,10,8), (3,9,5), (4,0,1), (3,1,1), (5,7,8), (7,9,8), (16,8,8) back-to-back without reset
//      - Cycle-exact 2*c column skew, GATE_SEED={1,3,5,7,1,3,5,7}, end=1 on m==ml, idle 24'hFF0000
//      - Exact k_rd_en count == ceil(K^2 / 4) per pass (no extra or missing reads)
//   3. Full sweep of every real tile configuration: K = 2..16 x active columns 1..8,
//      gap = ceil((sc+K-1)/4)*4 - K (120 passes), plus a pass started right after busy falls.
//   4. row_feeder priorities: load beats shift on the same lane, ld0 beats ld1, skip = 2.
//   5. w_in == FF0000 on every column during reset; start_pass is never given while busy.
`timescale 1ns/1ps

module tb_feeders;
  reg         clk = 1'b0;
  reg         rst_n = 1'b0;

  // --- row_feeder signals ---
  reg         ld0_en = 1'b0;
  reg  [2:0]  ld0_row = 3'd0;
  reg  [31:0] ld0_data = 32'd0;
  reg  [1:0]  ld0_skip = 2'd0;
  reg         ld1_en = 1'b0;
  reg  [2:0]  ld1_row = 3'd0;
  reg  [31:0] ld1_data = 32'd0;
  reg  [1:0]  ld1_skip = 2'd0;
  reg  [7:0]  shift_en = 8'd0;
  wire [63:0] rf_x_out;

  row_feeder u_rf (
    .clk(clk), .rst_n(rst_n),
    .ld0_en(ld0_en), .ld0_row(ld0_row), .ld0_data(ld0_data), .ld0_skip(ld0_skip),
    .ld1_en(ld1_en), .ld1_row(ld1_row), .ld1_data(ld1_data), .ld1_skip(ld1_skip),
    .shift_en(shift_en), .x_out(rf_x_out)
  );

  // --- kernel_sram + kernel_feeder signals ---
  reg         k_wr_en = 1'b0;
  reg  [7:0]  k_wr_addr = 8'd0;
  reg  [31:0] k_wr_data = 32'd0;
  wire        k_rd_en;
  wire [7:0]  k_rd_addr;
  wire [31:0] k_rd_data;

  kernel_sram u_ksram (
    .clk(clk),
    .wr_en(k_wr_en), .wr_addr(k_wr_addr), .wr_data(k_wr_data), .wr_mask(4'hF),
    .rd_en(k_rd_en), .rd_addr(k_rd_addr), .rd_data(k_rd_data)
  );

  reg         kf_start = 1'b0;
  reg  [4:0]  kf_K = 5'd3;
  reg  [4:0]  kf_gap = 5'd9;
  reg  [3:0]  kf_cols = 4'd8;
  wire [191:0] kf_w_in;
  wire        kf_busy;

  kernel_feeder u_kf (
    .clk(clk), .rst_n(rst_n),
    .start_pass(kf_start), .cfg_K(kf_K), .cfg_gap(kf_gap), .cfg_active_cols(kf_cols),
    .cfg_k_bank(1'b0),
    .k_rd_en(k_rd_en), .k_rd_addr(k_rd_addr), .k_rd_data(k_rd_data),
    .w_in(kf_w_in), .busy(kf_busy), .col0_busy()
  );

  always #5 clk = ~clk;

  integer errors = 0;
  integer c0, kk, ss, LL;
  reg [7:0] ker_bytes [0:255];

  integer quiet = 0;   // 1 = print only failing passes (used by the sweep)

  // A pass must only start when kernel_feeder is idle (start_pass clears its skew pipes).
  always @(posedge clk) begin
    if (rst_n && kf_start && kf_busy) begin
      $display("FAIL start_pass given while kernel_feeder busy at %0t", $time);
      errors = errors + 1;
    end
  end

  task test_kernel_pass;
    input integer K;
    input integer gap;
    input integer active_cols;
    input integer rewrite;   // 0 = keep the kernel already in SRAM and start at once
    integer nwords, widx, b, cyc, c, m, L, ml, seed_exp, rd_cnt, err0;
    reg [31:0] wd;
    reg [23:0] pkt, exp_pkt;
    begin
      L = K + gap;
      ml = (K - 1) * L + (K - 1);
      nwords = (K * K + 3) / 4;
      rd_cnt = 0;
      err0 = errors;

      if (rewrite) begin
      for (widx = 0; widx < K * K; widx = widx + 1)
        ker_bytes[widx] = ((widx * 13 + K * 5 + 1) % 250) + 1;

      for (widx = 0; widx < nwords; widx = widx + 1) begin
        wd = 32'd0;
        for (b = 0; b < 4; b = b + 1)
          if (widx * 4 + b < K * K) wd[8*b +: 8] = ker_bytes[widx * 4 + b];
        @(negedge clk);
        k_wr_en = 1'b1; k_wr_addr = widx[7:0]; k_wr_data = wd;
        @(posedge clk); #1;
      end
      @(negedge clk); k_wr_en = 1'b0;
      end

      // Start kernel_feeder
      @(negedge clk);
      kf_K = K[4:0]; kf_gap = gap[4:0]; kf_cols = active_cols[3:0];
      kf_start = 1'b1;
      if (k_rd_en) rd_cnt = rd_cnt + 1;
      @(posedge clk); #1;
      @(negedge clk);
      kf_start = 1'b0;

      // Wait 3 startup cycles and verify w_in is idle 24'hFF0000
      for (cyc = 0; cyc < 3; cyc = cyc + 1) begin
        for (c = 0; c < 8; c = c + 1) begin
          if (kf_w_in[24*c +: 24] !== 24'hFF0000) begin
            $display("FAIL K=%0d startup cyc=%0d col=%0d: got %06x, exp FF0000",
                     K, cyc, c, kf_w_in[24*c +: 24]);
            errors = errors + 1;
          end
        end
        if (k_rd_en) rd_cnt = rd_cnt + 1;
        @(posedge clk); #1;
      end

      // Check every cycle tt = 0 .. ml + 16
      for (cyc = 0; cyc <= ml + 16; cyc = cyc + 1) begin
        for (c = 0; c < 8; c = c + 1) begin
          pkt = kf_w_in[24*c +: 24];
          m = cyc - 2 * c;
          seed_exp = 1 + 2 * (c % 4);
          if (c < active_cols && m >= 0 && m <= ml && (m % L) < K) begin
            exp_pkt = {8'hFF, 1'b1, (m == ml), seed_exp[3:0], 2'b00, ker_bytes[(m / L) * K + (m % L)]};
          end else begin
            exp_pkt = 24'hFF0000;
          end
          if (pkt !== exp_pkt) begin
            $display("FAIL K=%0d gap=%0d cols=%0d tt=%0d col=%0d: got %06x, exp %06x",
                     K, gap, active_cols, cyc, c, pkt, exp_pkt);
            errors = errors + 1;
          end
        end
        if (k_rd_en) rd_cnt = rd_cnt + 1;
        @(posedge clk); #1;
      end

      if (kf_busy) begin
        $display("FAIL K=%0d: kf_busy still high after pass", K);
        errors = errors + 1;
      end
      if (rd_cnt !== nwords) begin
        $display("FAIL K=%0d gap=%0d: k_rd_en asserted %0d times, expected %0d",
                 K, gap, rd_cnt, nwords);
        errors = errors + 1;
      end
      if (errors != err0 || !quiet)
        $display("%s kernel_feeder K=%0d gap=%0d active_cols=%0d reads=%0d",
                 (errors == err0) ? "PASS" : "FAIL", K, gap, active_cols, rd_cnt);
    end
  endtask

  initial begin
    #3;
    // 0. During reset every column must show the idle packet 24'hFF0000
    for (c0 = 0; c0 < 8; c0 = c0 + 1) begin
      if (kf_w_in[24*c0 +: 24] !== 24'hFF0000) begin
        $display("FAIL reset: col %0d w_in=%06x, exp FF0000", c0, kf_w_in[24*c0 +: 24]);
        errors = errors + 1;
      end
    end
    @(negedge clk);
    rst_n = 1'b1;

    // 1. Test row_feeder: dual load with skip=1 & skip=3, shift twice, then simultaneous load + shift
    ld0_en = 1'b1; ld0_row = 3'd2; ld0_data = 32'h44_33_22_11; ld0_skip = 2'd1; // -> 00_44_33_22
    ld1_en = 1'b1; ld1_row = 3'd5; ld1_data = 32'hDD_CC_BB_AA; ld1_skip = 2'd3; // -> 00_00_00_DD
    @(posedge clk); #1;
    if (rf_x_out[8*2 +: 8] !== 8'h22 || rf_x_out[8*5 +: 8] !== 8'hDD) begin
      $display("FAIL row_feeder load/skip: row2=%02x row5=%02x",
               rf_x_out[8*2 +: 8], rf_x_out[8*5 +: 8]);
      errors = errors + 1;
    end

    // Shift row 2 twice (0x22 -> 0x33 -> 0x44), loading row 7 simultaneously on the 2nd shift
    @(negedge clk); ld0_en = 1'b0; ld1_en = 1'b0; shift_en = 8'b0000_0100;
    @(posedge clk); #1;
    if (rf_x_out[8*2 +: 8] !== 8'h33) begin
      $display("FAIL row_feeder shift1: got %02x, exp 33", rf_x_out[8*2 +: 8]);
      errors = errors + 1;
    end

    @(negedge clk);
    ld0_en = 1'b1; ld0_row = 3'd7; ld0_data = 32'h99_88_77_66; ld0_skip = 2'd0;
    shift_en = 8'b0000_0100; // shift row 2 while loading row 7
    @(posedge clk); #1;
    if (rf_x_out[8*2 +: 8] !== 8'h44 || rf_x_out[8*7 +: 8] !== 8'h66) begin
      $display("FAIL row_feeder shift2+simul_load: row2=%02x row7=%02x",
               rf_x_out[8*2 +: 8], rf_x_out[8*7 +: 8]);
      errors = errors + 1;
    end
    @(negedge clk); ld0_en = 1'b0; shift_en = 8'd0;

    // Refill case: load and shift on the SAME lane in the same cycle -> the load must win
    @(negedge clk);
    ld0_en = 1'b1; ld0_row = 3'd2; ld0_data = 32'h0D_0C_0B_0A; ld0_skip = 2'd0;
    shift_en = 8'b0000_0100;
    @(posedge clk); #1;
    if (rf_x_out[8*2 +: 8] !== 8'h0A) begin
      $display("FAIL row_feeder load+shift same lane: got %02x, exp 0A", rf_x_out[8*2 +: 8]);
      errors = errors + 1;
    end

    // ld0 and ld1 to the same lane -> ld0 wins; skip = 2 on ld0
    @(negedge clk);
    ld0_en = 1'b1; ld0_row = 3'd4; ld0_data = 32'h54_53_52_51; ld0_skip = 2'd2;
    ld1_en = 1'b1; ld1_row = 3'd4; ld1_data = 32'hE4_E3_E2_E1; ld1_skip = 2'd0;
    shift_en = 8'd0;
    @(posedge clk); #1;
    if (rf_x_out[8*4 +: 8] !== 8'h53) begin
      $display("FAIL row_feeder ld0 priority/skip2: got %02x, exp 53", rf_x_out[8*4 +: 8]);
      errors = errors + 1;
    end
    @(negedge clk); ld0_en = 1'b0; ld1_en = 1'b0; shift_en = 8'b0001_0000;
    @(posedge clk); #1;
    if (rf_x_out[8*4 +: 8] !== 8'h54) begin
      $display("FAIL row_feeder shift after skip2: got %02x, exp 54", rf_x_out[8*4 +: 8]);
      errors = errors + 1;
    end
    @(negedge clk); shift_en = 8'd0;

    // 2. Test kernel_feeder + kernel_sram back-to-back without reset (Option B timed reads)
    test_kernel_pass(2,  10, 8, 1); // K=2, L=12, gap=10 (1 word)
    test_kernel_pass(3,  9,  5, 1); // K=3, L=12, gap=9, active_cols=5
    test_kernel_pass(4,  0,  1, 1); // K=4, sc=1 -> L=4, zero gap!
    test_kernel_pass(3,  1,  1, 1); // K=3, sc=1 -> L=4, gap=1!
    test_kernel_pass(5,  7,  8, 1); // K=5, L=12, gap=7
    test_kernel_pass(7,  9,  8, 1); // K=7, sc=8 -> L=16, gap=9
    test_kernel_pass(16, 8,  8, 1); // K=16, sc=8 -> L=24, gap=8 (64 words)


    // Start the same kernel again right after busy falls (minimum spacing, no SRAM rewrite)
    test_kernel_pass(16, 8, 8, 0);
    test_kernel_pass(16, 8, 8, 0);

    // 3. Sweep every real tile configuration (K x active columns)
    quiet = 1;
    for (kk = 2; kk <= 16; kk = kk + 1)
      for (ss = 1; ss <= 8; ss = ss + 1) begin
        LL = ((ss + kk - 1 + 3) / 4) * 4;
        test_kernel_pass(kk, LL - kk, ss, 1);
      end
    $display("Sweep of 120 (K, active_cols) configurations done");

    if (errors == 0) begin
      $display("tb_feeders: ALL TESTS PASSED");
    end else begin
      $display("tb_feeders: FAILED with %0d errors", errors);
    end
    $finish;
  end

endmodule
