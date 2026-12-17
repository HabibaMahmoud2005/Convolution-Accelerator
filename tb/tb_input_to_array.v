// tb_input_to_array.v - End-to-End Option B Subteam 1 Integration Test into systolic_array
//
// Wires ALL 7 Subteam 1 modules + rtl/systolic_array.v + rtl/pe.v + real PDK SRAM models:
//   input_loader -> kernel_sram & image_sram -> image_reader + row_feeder & kernel_feeder
//   -> systolic_array (.pipe_en(1'b1))
// The testbench only plays the controller: one start_pass pulse per tile, with the tile's
// R0, C0, sr, sc and K. image_reader drives the image reads, loads and shifts (its exact
// cycle schedule is checked in tb_image_reader.v); kernel_feeder.cfg_gap = image_reader.pass_gap.
//
// Tests real tile-mode tiles (R0, C0 multiples of 8, sr=min(8,O-R0), sc=min(8,O-C0)),
// verifies 8 drained rows/col and exact 24-bit convolution sums:
//   - Job 1: N=17, K=3 (O=15): (0,0,8,8), (0,8,8,7), (8,0,7,8), (8,8,7,7)
//   - Job 2: N=35, K=5 (O=31, back-to-back, no reset): (24,8,7,8), (24,24,7,7) [crosses Unit 0->1]
//   - Job 3: N=16, K=2 (O=15): (0,0,8,8), (8,8,7,7)
//   - Job 4: N=16, K=16 (O=1): (0,0,1,1)
//   - Job 5: N=64, K=3 (O=62): (24,32,8,8) [crosses row 32], (56,56,6,6)
//   - Job 6: N=64, K=16, all data 255: largest sum 0xFE0100 must not look like a kernel packet
//   - Jobs 7..12: tile widths 1, 2, 3, 5, 7 and K = 4, 5, 7, 9, 12 (each changes L / the gap)
//   - Full jobs: every tile of passes(0), in order, for N=20 K=3, N=17 K=5 and N=24 K=16
//   - X monitor: w_in must never be X after reset, and x_in[r] must not be X while PE(r,0)
//     receives a valid weight (gate-level simulation would turn such an X into a stuck PE)
`timescale 1ns/1ps

module tb_input_to_array;
  reg         clk = 1'b0;
  reg         rst_n = 1'b0;

  // Input loader controls & stream
  reg         start_load = 1'b0;
  reg  [6:0]  cfg_N = 7'd0;
  reg  [4:0]  cfg_K = 5'd0;
  reg  [31:0] in_data = 32'd0;
  reg         in_valid = 1'b0;
  wire        in_ready;
  wire        kernel_done, load_done, loader_busy;

  wire        k_wr_en;
  wire [7:0]  k_wr_addr;
  wire [31:0] k_wr_data;
  wire        img_wr_en, img_wr_unit;
  wire [8:0]  img_wr_addr;
  wire [31:0] img_wr_data;

  input_loader u_loader (
    .clk(clk), .rst_n(rst_n), .start_load(start_load),
    .cfg_image_size(cfg_N), .cfg_kernel_size(cfg_K),
    .base_unit(1'b0), .k_bank(1'b0), .allow_second_unit(1'b1),
    .in_data(in_data), .in_valid(in_valid), .in_ready(in_ready),
    .k_wr_en(k_wr_en), .k_wr_addr(k_wr_addr), .k_wr_data(k_wr_data),
    .img_wr_en(img_wr_en), .img_wr_unit(img_wr_unit),
    .img_wr_addr(img_wr_addr), .img_wr_data(img_wr_data),
    .kernel_done(kernel_done), .first_unit_done(), .load_done(load_done), .busy(loader_busy)
  );

  // Kernel SRAM + Kernel Feeder
  wire        k_rd_en;
  wire [7:0]  k_rd_addr;
  wire [31:0] k_rd_data;

  kernel_sram u_ksram (
    .clk(clk),
    .wr_en(k_wr_en), .wr_addr(k_wr_addr), .wr_data(k_wr_data), .wr_mask(4'hF),
    .rd_en(k_rd_en), .rd_addr(k_rd_addr), .rd_data(k_rd_data)
  );

  // Per-pass configuration from the "controller" (this testbench)
  reg         pass_start = 1'b0;
  reg  [4:0]  pass_K = 5'd3;
  reg  [5:0]  pass_R0 = 6'd0;
  reg  [5:0]  pass_C0 = 6'd0;
  reg  [3:0]  pass_rows = 4'd8;
  reg  [3:0]  pass_cols = 4'd8;
  wire [4:0]  pass_gap;
  wire [191:0] w_in;
  wire        kf_busy;

  kernel_feeder u_kf (
    .clk(clk), .rst_n(rst_n),
    .start_pass(pass_start), .cfg_K(pass_K), .cfg_gap(pass_gap), .cfg_active_cols(pass_cols),
    .cfg_k_bank(1'b0),
    .k_rd_en(k_rd_en), .k_rd_addr(k_rd_addr), .k_rd_data(k_rd_data),
    .w_in(w_in), .busy(kf_busy), .col0_busy()
  );

  // Image SRAM + Row Feeder
  wire        i_rd0_en, i_rd0_unit;
  wire [8:0]  i_rd0_addr;
  wire [31:0] i_rd0_data;
  wire        i_rd1_en, i_rd1_unit;
  wire [8:0]  i_rd1_addr;
  wire [31:0] i_rd1_data;

  image_sram u_isram (
    .clk(clk), .rst_n(rst_n),
    .wr_en(img_wr_en), .wr_unit(img_wr_unit), .wr_addr(img_wr_addr),
    .wr_data(img_wr_data), .wr_mask(4'hF),
    .rd0_en(i_rd0_en), .rd0_unit(i_rd0_unit), .rd0_addr(i_rd0_addr), .rd0_data(i_rd0_data),
    .rd1_en(i_rd1_en), .rd1_unit(i_rd1_unit), .rd1_addr(i_rd1_addr), .rd1_data(i_rd1_data)
  );

  wire        ld0_en, ld1_en;
  wire [2:0]  ld0_row, ld1_row;
  wire [7:0]  shift_en;
  wire        ir_busy;

  image_reader u_ir (
    .clk(clk), .rst_n(rst_n), .start_pass(pass_start),
    .cfg_R0(pass_R0), .cfg_C0(pass_C0), .cfg_rows(pass_rows), .cfg_cols(pass_cols), .cfg_K(pass_K),
    .cfg_base_unit(1'b0), .cfg_agg_h(3'd0),
    .pass_gap(pass_gap),
    .rd0_en(i_rd0_en), .rd0_unit(i_rd0_unit), .rd0_addr(i_rd0_addr),
    .rd1_en(i_rd1_en), .rd1_unit(i_rd1_unit), .rd1_addr(i_rd1_addr),
    .ld0_en(ld0_en), .ld0_row(ld0_row), .ld1_en(ld1_en), .ld1_row(ld1_row),
    .shift_en(shift_en), .busy(ir_busy), .pipe_busy()
  );
  wire [63:0] x_in;

  row_feeder u_rf (
    .clk(clk), .rst_n(rst_n),
    .ld0_en(ld0_en), .ld0_row(ld0_row), .ld0_data(i_rd0_data), .ld0_skip(2'd0),
    .ld1_en(ld1_en), .ld1_row(ld1_row), .ld1_data(i_rd1_data), .ld1_skip(2'd0),
    .shift_en(shift_en), .x_out(x_in)
  );

  // 8x8 Systolic Array (en tied to 1'b1 under Option B)
  wire [191:0] down_pass;

  systolic_array u_sa (
    .clk(clk), .rst_n(rst_n), .pipe_en(1'b1),
    .x_in(x_in), .bus_in(w_in), .bus_out(down_pass)
  );

  always #5 clk = ~clk;

  // Test data buffers
  reg [7:0]  img_buf [0:4095];
  reg [7:0]  ker_buf [0:255];
  reg [31:0] stream_words [0:2047];
  reg [23:0] got_out [0:7][0:7];
  integer    got_cnt [0:7];

  integer errors = 0;
  integer seed   = 32'h2468ACE1;
  integer maxdata = 0;   // 1 = every pixel and weight is 255

  // X monitor (see header)
  integer xr;
  reg [23:0] pe_w;
  always @(posedge clk) begin
    if (rst_n) begin
      if (^w_in === 1'bx) begin
        $display("FAIL X on w_in at %0t", $time);
        errors = errors + 1;
      end
      for (xr = 0; xr < 8; xr = xr + 1) begin
        pe_w = u_sa.bus_d[xr][0];
        if (pe_w[23:16] == 8'hFF && pe_w[15] === 1'b1 && ^x_in[8*xr +: 8] === 1'bx) begin
          $display("FAIL X on x_in row %0d while PE(%0d,0) has a valid weight at %0t", xr, xr, $time);
          errors = errors + 1;
        end
      end
    end
  end

  task load_job;
    input integer N;
    input integer K;
    integer idx, b, nk_w, ni_w, tot_w;
    reg [31:0] w;
    begin
      for (idx = 0; idx < K*K; idx = idx + 1)
        ker_buf[idx] = maxdata ? 8'd255 : ((idx * 11 + N + K) % 200) + 1;
      for (idx = 0; idx < N*N; idx = idx + 1)
        img_buf[idx] = maxdata ? 8'd255 : ((idx * 19 + N * 7) % 200) + 1;

      nk_w = (K*K + 3) / 4;
      ni_w = (N*N + 3) / 4;
      tot_w = nk_w + ni_w;

      for (idx = 0; idx < nk_w; idx = idx + 1) begin
        w = 32'd0;
        for (b = 0; b < 4; b = b + 1)
          if (idx * 4 + b < K * K) w[8*b +: 8] = ker_buf[idx * 4 + b];
        stream_words[idx] = w;
      end
      for (idx = 0; idx < ni_w; idx = idx + 1) begin
        w = 32'd0;
        for (b = 0; b < 4; b = b + 1)
          if (idx * 4 + b < N * N) w[8*b +: 8] = img_buf[idx * 4 + b];
        stream_words[nk_w + idx] = w;
      end

      @(negedge clk);
      cfg_N = N[6:0]; cfg_K = K[4:0]; start_load = 1'b1; in_valid = 1'b0;
      @(posedge clk); #1;
      @(negedge clk); start_load = 1'b0;

      idx = 0;
      while (loader_busy) begin
        @(negedge clk);
        if (idx < tot_w && (($random(seed) & 32'h7fffffff) % 100) >= 25) begin
          in_valid = 1'b1; in_data = stream_words[idx];
        end else begin
          in_valid = 1'b0; in_data = 32'hBAD0_BEEF;
        end
        if (in_valid && in_ready) idx = idx + 1;
        @(posedge clk); #1;
      end
      @(negedge clk); in_valid = 1'b0;
      @(posedge clk); #1;
    end
  endtask

  task run_and_check_tile;
    input integer N;
    input integer K;
    input integer R0;
    input integer C0;
    input integer sr;
    input integer sc;
    integer Lr, L, ml, cyc, r, c, ki, kj, sum, err0;
    reg [23:0] col_bus;
    begin
      Lr = sc + K - 1;
      L  = ((Lr + 3) / 4) * 4;
      ml = (K - 1) * L + (K - 1);

      err0 = errors;
      for (c = 0; c < 8; c = c + 1) got_cnt[c] = 0;

      // One start_pass pulse to image_reader and kernel_feeder; the tile cfg changes afterwards
      @(negedge clk);
      if (ir_busy || kf_busy) begin
        $display("FAIL tile start while busy (image_reader=%b kernel_feeder=%b)", ir_busy, kf_busy);
        errors = errors + 1;
      end
      pass_K = K[4:0]; pass_R0 = R0[5:0]; pass_C0 = C0[5:0];
      pass_rows = sr[3:0]; pass_cols = sc[3:0];
      pass_start = 1'b1;
      @(posedge clk); #1;
      @(negedge clk);
      pass_start = 1'b0;
      pass_K = 5'd0; pass_R0 = 6'h3F; pass_C0 = 6'h3F; pass_rows = 4'd0; pass_cols = 4'd0;

      // Collect the drained sums at the bottom of the array (row 7 leaves first)
      for (cyc = 0; cyc <= ml + 40; cyc = cyc + 1) begin
        @(posedge clk); #1;
        for (c = 0; c < sc; c = c + 1) begin
          col_bus = down_pass[24*c +: 24];
          if (col_bus[23:16] != 8'hFF && got_cnt[c] < 8) begin
            got_out[7 - got_cnt[c]][c] = col_bus;
            got_cnt[c] = got_cnt[c] + 1;
          end
        end
      end
      if (ir_busy || kf_busy) begin
        $display("FAIL tile end: still busy (image_reader=%b kernel_feeder=%b)", ir_busy, kf_busy);
        errors = errors + 1;
      end

      // Verify all sr x sc outputs against golden convolution
      for (c = 0; c < sc; c = c + 1) begin
        if (got_cnt[c] !== 8) begin
          $display("FAIL tile (R0=%0d C0=%0d) col %0d: got %0d rows, exp 8", R0, C0, c, got_cnt[c]);
          errors = errors + 1;
        end
        for (r = 0; r < sr; r = r + 1) begin
          sum = 0;
          for (ki = 0; ki < K; ki = ki + 1)
            for (kj = 0; kj < K; kj = kj + 1)
              sum = sum + img_buf[(R0 + r + ki) * N + (C0 + c + kj)] * ker_buf[ki * K + kj];
          if (got_out[r][c] !== sum[23:0]) begin
            $display("FAIL tile (R0=%0d C0=%0d) (%0d,%0d): got %0d, exp %0d",
                     R0, C0, r, c, got_out[r][c], sum);
            errors = errors + 1;
          end
        end
      end
      $display("%s tile N=%0d K=%0d R0=%0d C0=%0d (%0dx%0d)",
               (errors == err0) ? "PASS" : "FAIL", N, K, R0, C0, sr, sc);
    end
  endtask

  // Every tile of passes(0), in raster order: together they cover the whole S x S output
  task run_full_job;
    input integer N;
    input integer K;
    integer S, br, bc, err0;
    begin
      err0 = errors;
      S = N - K + 1;
      load_job(N, K);
      for (br = 0; br < S; br = br + 8)
        for (bc = 0; bc < S; bc = bc + 8)
          run_and_check_tile(N, K, br, bc, (S - br < 8) ? S - br : 8, (S - bc < 8) ? S - bc : 8);
      $display("%s full job N=%0d K=%0d (%0dx%0d outputs)",
               (errors == err0) ? "PASS" : "FAIL", N, K, S, S);
    end
  endtask

  initial begin
    #3;
    @(negedge clk);
    rst_n = 1'b1;

    // Job 1: N=17, K=3 (O=15)
    load_job(17, 3);
    run_and_check_tile(17, 3, 0, 0, 8, 8);
    run_and_check_tile(17, 3, 0, 8, 8, 7);
    run_and_check_tile(17, 3, 8, 0, 7, 8);
    run_and_check_tile(17, 3, 8, 8, 7, 7);

    // Job 2: N=35, K=5 (O=31), back-to-back without reset (rows 24..34 cross Unit 0->1)
    load_job(35, 5);
    run_and_check_tile(35, 5, 24, 8,  7, 8);
    run_and_check_tile(35, 5, 24, 24, 7, 7);

    // Job 3: N=16, K=2 (O=15)
    load_job(16, 2);
    run_and_check_tile(16, 2, 0, 0, 8, 8);
    run_and_check_tile(16, 2, 8, 8, 7, 7);

    // Job 4: N=16, K=16 (O=1)
    load_job(16, 16);
    run_and_check_tile(16, 16, 0, 0, 1, 1);

    // Job 5: N=64, K=3 (O=62)
    load_job(64, 3);
    run_and_check_tile(64, 3, 24, 32, 8, 8);
    run_and_check_tile(64, 3, 56, 56, 6, 6);

    // Job 6: N=64, K=16, all 255 -> every sum is 256*255*255 = 0xFE0100
    maxdata = 1;
    load_job(64, 16);
    run_and_check_tile(64, 16, 0, 0, 8, 8);
    run_and_check_tile(64, 16, 48, 48, 1, 1);
    maxdata = 0;

    // Jobs 7..12: other tile widths and kernel sizes
    load_job(20, 3);   // S=18 -> sc=2
    run_and_check_tile(20, 3, 16, 16, 2, 2);
    run_and_check_tile(20, 3, 8, 16, 8, 2);
    load_job(27, 5);   // S=23 -> sc=7
    run_and_check_tile(27, 5, 16, 16, 7, 7);
    load_job(29, 9);   // S=21 -> sc=5
    run_and_check_tile(29, 9, 16, 16, 5, 5);
    load_job(30, 12);  // S=19 -> sc=3
    run_and_check_tile(30, 12, 16, 16, 3, 3);
    run_and_check_tile(30, 12, 0, 8, 8, 8);
    load_job(63, 7);   // S=57 -> sc=1, N%4=3, last row 62
    run_and_check_tile(63, 7, 56, 56, 1, 1);
    run_and_check_tile(63, 7, 24, 48, 8, 8);
    load_job(64, 4);   // S=61 -> sc=5
    run_and_check_tile(64, 4, 56, 56, 5, 5);

    // Full jobs (smaller N after larger ones: stale SRAM data must never be read)
    run_full_job(20, 3);
    run_full_job(17, 5);
    run_full_job(24, 16);

    if (errors == 0) begin
      $display("tb_input_to_array: ALL TESTS PASSED");
    end else begin
      $display("tb_input_to_array: FAILED with %0d errors", errors);
    end
    $finish;
  end

endmodule
