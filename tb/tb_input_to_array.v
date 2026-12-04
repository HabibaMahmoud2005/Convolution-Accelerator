// tb_input_to_array.v - End-to-End Option B Subteam 1 Integration Test into systolic_array
//
// Wires ALL 6 Subteam 1 modules + rtl/systolic_array.v + rtl/pe.v + real PDK SRAM models:
//   input_loader -> kernel_sram & image_sram -> row_feeder & kernel_feeder -> systolic_array (.en(1'b1))
//
// Tests real tile-mode tiles (R0, C0 multiples of 8, sr=min(8,O-R0), sc=min(8,O-C0)),
// verifies <= 2 image reads/cycle, 8 drained rows/col, and exact 24-bit convolution sums:
//   - Job 1: N=17, K=3 (O=15): (0,0,8,8), (0,8,8,7), (8,0,7,8), (8,8,7,7)
//   - Job 2: N=35, K=5 (O=31, back-to-back, no reset): (24,8,7,8), (24,24,7,7) [crosses Unit 0->1]
//   - Job 3: N=16, K=2 (O=15): (0,0,8,8), (8,8,7,7)
//   - Job 4: N=16, K=16 (O=1): (0,0,1,1)
//   - Job 5: N=64, K=3 (O=62): (24,32,8,8) [crosses row 32], (56,56,6,6)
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
    .in_data(in_data), .in_valid(in_valid), .in_ready(in_ready),
    .k_wr_en(k_wr_en), .k_wr_addr(k_wr_addr), .k_wr_data(k_wr_data),
    .img_wr_en(img_wr_en), .img_wr_unit(img_wr_unit),
    .img_wr_addr(img_wr_addr), .img_wr_data(img_wr_data),
    .kernel_done(kernel_done), .load_done(load_done), .busy(loader_busy)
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

  reg         kf_start = 1'b0;
  reg  [4:0]  kf_K = 5'd3;
  reg  [4:0]  kf_gap = 5'd9;
  reg  [3:0]  kf_cols = 4'd8;
  wire [191:0] w_in;
  wire        kf_busy;

  kernel_feeder u_kf (
    .clk(clk), .rst_n(rst_n),
    .start_pass(kf_start), .cfg_K(kf_K), .cfg_gap(kf_gap), .cfg_active_cols(kf_cols),
    .k_rd_en(k_rd_en), .k_rd_addr(k_rd_addr), .k_rd_data(k_rd_data),
    .w_in(w_in), .busy(kf_busy)
  );

  // Image SRAM + Row Feeder
  reg         i_rd0_en = 1'b0, i_rd0_unit = 1'b0;
  reg  [8:0]  i_rd0_addr = 9'd0;
  wire [31:0] i_rd0_data;
  reg         i_rd1_en = 1'b0, i_rd1_unit = 1'b0;
  reg  [8:0]  i_rd1_addr = 9'd0;
  wire [31:0] i_rd1_data;

  image_sram u_isram (
    .clk(clk), .rst_n(rst_n),
    .wr_en(img_wr_en), .wr_unit(img_wr_unit), .wr_addr(img_wr_addr),
    .wr_data(img_wr_data), .wr_mask(4'hF),
    .rd0_en(i_rd0_en), .rd0_unit(i_rd0_unit), .rd0_addr(i_rd0_addr), .rd0_data(i_rd0_data),
    .rd1_en(i_rd1_en), .rd1_unit(i_rd1_unit), .rd1_addr(i_rd1_addr), .rd1_data(i_rd1_data)
  );

  reg         ld0_en = 1'b0, ld1_en = 1'b0;
  reg  [2:0]  ld0_row = 3'd0, ld1_row = 3'd0;
  reg  [1:0]  ld0_skip = 2'd0, ld1_skip = 2'd0;
  reg  [7:0]  shift_en = 8'd0;
  wire [63:0] x_in;

  row_feeder u_rf (
    .clk(clk), .rst_n(rst_n),
    .ld0_en(ld0_en), .ld0_row(ld0_row), .ld0_data(i_rd0_data), .ld0_skip(ld0_skip),
    .ld1_en(ld1_en), .ld1_row(ld1_row), .ld1_data(i_rd1_data), .ld1_skip(ld1_skip),
    .shift_en(shift_en), .x_out(x_in)
  );

  // 8x8 Systolic Array (en tied to 1'b1 under Option B)
  wire [191:0] down_pass;

  systolic_array u_sa (
    .clk(clk), .rst_n(rst_n), .en(1'b1),
    .x_in(x_in), .w_in(w_in), .down_pass(down_pass)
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

  task load_job;
    input integer N;
    input integer K;
    integer idx, b, nk_w, ni_w, tot_w;
    reg [31:0] w;
    begin
      for (idx = 0; idx < K*K; idx = idx + 1)
        ker_buf[idx] = ((idx * 11 + N + K) % 200) + 1;
      for (idx = 0; idx < N*N; idx = idx + 1)
        img_buf[idx] = ((idx * 19 + N * 7) % 200) + 1;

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
    integer Lr, L, ml, tt, r, c, n, a, qi, ki, kj, sum;
    integer need_n [0:7];
    integer pending_rows [0:7];
    integer p_cnt, r_sel;
    reg     p0_active, p1_active;
    reg [2:0] p0_row, p1_row;
    reg [1:0] p0_skip, p1_skip;
    reg [23:0] col_bus;
    begin
      Lr = sc + K - 1;
      L  = ((Lr + 3) / 4) * 4;
      ml = (K - 1) * L + (K - 1);

      for (c = 0; c < 8; c = c + 1) got_cnt[c] = 0;

      // Kick off kernel_feeder at cyc=0; row_feeder aligned via tt from -3 (n=(tt+3)-r / (tt+1)-r)
      @(negedge clk);
      kf_K = K[4:0]; kf_gap = (L - K); kf_cols = sc[3:0];
      kf_start = 1'b1;
      p0_active = 1'b0; p1_active = 1'b0;
      @(posedge clk); #1;
      @(negedge clk); kf_start = 1'b0;

      for (tt = -3; tt <= ml + 35; tt = tt + 1) begin
        p_cnt = 0;
        for (r = 0; r < sr; r = r + 1) begin
          n = (tt + 3) - r;
          if (n >= 0 && n < K * L && (n % L) < Lr) begin
            qi = n % L;
            a  = C0 + qi;
            if (qi == 0 || (a % 4) == 0) begin
              pending_rows[p_cnt] = r;
              need_n[r] = n;
              p_cnt = p_cnt + 1;
            end
          end
        end

        if (p_cnt > 2) begin
          $display("FAIL tile (N=%0d K=%0d R0=%0d C0=%0d) tt=%0d: %0d > 2 image reads in one cycle!",
                   N, K, R0, C0, tt, p_cnt);
          errors = errors + 1;
        end

        @(negedge clk);
        // Load row_feeder from previous cycle's SRAM reads
        ld0_en = p0_active; ld0_row = p0_row; ld0_skip = p0_skip;
        ld1_en = p1_active; ld1_row = p1_row; ld1_skip = p1_skip;

        // Shift active rows
        shift_en = 8'd0;
        for (r = 0; r < sr; r = r + 1) begin
          n = (tt + 1) - r;
          if (n >= 0 && n < K * L && (n % L) < Lr) shift_en[r] = 1'b1;
        end

        // Issue up to 2 SRAM reads for pending_rows
        p0_active = 1'b0; p1_active = 1'b0;
        i_rd0_en  = 1'b0; i_rd1_en  = 1'b0;
        if (p_cnt >= 1) begin
          r_sel     = pending_rows[0];
          n         = need_n[r_sel];
          qi        = n % L;
          a         = C0 + qi;
          i_rd0_en  = 1'b1;
          i_rd0_unit = ((R0 + r_sel + (n / L)) >> 5) & 1'b1;
          i_rd0_addr = { (R0 + r_sel + (n / L)) & 5'h1F, (a[5:2]) };
          p0_active = 1'b1; p0_row = r_sel[2:0]; p0_skip = (qi == 0) ? a[1:0] : 2'd0;
        end
        if (p_cnt >= 2) begin
          r_sel     = pending_rows[1];
          n         = need_n[r_sel];
          qi        = n % L;
          a         = C0 + qi;
          i_rd1_en  = 1'b1;
          i_rd1_unit = ((R0 + r_sel + (n / L)) >> 5) & 1'b1;
          i_rd1_addr = { (R0 + r_sel + (n / L)) & 5'h1F, (a[5:2]) };
          p1_active = 1'b1; p1_row = r_sel[2:0]; p1_skip = (qi == 0) ? a[1:0] : 2'd0;
        end

        @(posedge clk); #1;

        for (c = 0; c < sc; c = c + 1) begin
          col_bus = down_pass[24*c +: 24];
          if (col_bus[23:16] != 8'hFF && got_cnt[c] < 8) begin
            got_out[7 - got_cnt[c]][c] = col_bus;
            got_cnt[c] = got_cnt[c] + 1;
          end
        end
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
      $display("PASS tile N=%0d K=%0d R0=%0d C0=%0d (%0dx%0d)", N, K, R0, C0, sr, sc);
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

    if (errors == 0) begin
      $display("tb_input_to_array: ALL TESTS PASSED");
    end else begin
      $display("tb_input_to_array: FAILED with %0d errors", errors);
    end
    $finish;
  end

endmodule
