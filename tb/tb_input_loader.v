// tb_input_loader.v - Thorough unit testbench for input_loader (Verilog-2005)
//
// Verifies:
//   - Reset behavior (in_ready == 0 while rst_n == 0)
//   - Multiple N, K sizes covering all N%4 and K%4 remainders:
//       (N=16, K=2), (N=17, K=3), (N=18, K=4), (N=19, K=5), (N=35, K=7), (N=64, K=16)
//   - Exact word counts, row-aligned SRAM addressing ({row[4:0], word[3:0]}, unit = row[5])
//   - Flush cycles (in_ready == 0) with trailing zero-padding when N%4 != 0
//   - Heavy random in_valid == 0 gaps (with in_data carrying garbage during in_valid == 0)
//   - Back-to-back jobs without reset
//   - Full-speed input (in_valid always 1) with N%4 != 0, and the largest N with N%4 != 0 (61..63)
//   - Exact number of flush cycles (in_ready == 0), checked against a byte-count model
//   - No stray writes: every SRAM word outside the expected rows/words keeps its sentinel
`timescale 1ns/1ps

module tb_input_loader;
  reg         clk = 1'b0;
  reg         rst_n = 1'b0;
  reg         start_load = 1'b0;
  reg  [6:0]  cfg_image_size = 7'd0;
  reg  [4:0]  cfg_kernel_size = 5'd0;
  reg  [31:0] in_data = 32'd0;
  reg         in_valid = 1'b0;

  wire        in_ready;
  wire        k_wr_en;
  wire [7:0]  k_wr_addr;
  wire [31:0] k_wr_data;
  wire        img_wr_en;
  wire        img_wr_unit;
  wire [8:0]  img_wr_addr;
  wire [31:0] img_wr_data;
  wire        kernel_done;
  wire        load_done;
  wire        busy;

  input_loader dut (
    .clk               (clk),
    .rst_n             (rst_n),
    .start_load        (start_load),
    .cfg_image_size    (cfg_image_size),
    .cfg_kernel_size   (cfg_kernel_size),
    .base_unit         (1'b0),
    .k_bank            (1'b0),
    .allow_second_unit (1'b1),
    .in_data           (in_data),
    .in_valid          (in_valid),
    .in_ready          (in_ready),
    .k_wr_en           (k_wr_en),
    .k_wr_addr         (k_wr_addr),
    .k_wr_data         (k_wr_data),
    .img_wr_en         (img_wr_en),
    .img_wr_unit       (img_wr_unit),
    .img_wr_addr       (img_wr_addr),
    .img_wr_data       (img_wr_data),
    .kernel_done       (kernel_done),
    .first_unit_done   (),
    .load_done         (load_done),
    .busy              (busy)
  );

  always #5 clk = ~clk;

  // Shadow SRAM memories
  reg [31:0] shadow_k [0:255];
  reg [31:0] shadow_i0 [0:511];
  reg [31:0] shadow_i1 [0:511];

  // Expected flat pixels & packed input stream words
  reg [7:0]  exp_ker [0:255];
  reg [7:0]  exp_img [0:4095];
  reg [31:0] stream_words [0:2047];

  integer errors = 0;
  integer seed   = 32'h13572468;

  // Monitor writes on every posedge clk
  always @(posedge clk) begin
    if (rst_n) begin
      if (k_wr_en) shadow_k[k_wr_addr] <= k_wr_data;
      if (img_wr_en) begin
        if (img_wr_unit == 1'b0) shadow_i0[img_wr_addr] <= img_wr_data;
        else                     shadow_i1[img_wr_addr] <= img_wr_data;
      end
    end
  end

  task run_job;
    input integer N;
    input integer K;
    input integer gap_pct;
    input integer extremes_and_early_valid; // 1 = 0x00/0xFF patterns + in_valid=1 during start_load
    integer nk_words, ni_words, total_words, idx, b, r, c, str_words, cycles;
    integer flush_seen, done_pulses;
    integer exp_flush, carry, rem, need, err0;
    reg [31:0] w, got_w, exp_w;
    reg [7:0]  bval;
    begin
      err0 = errors;
      // Clear shadow memories with sentinel to verify trailing zeros are explicitly written
      for (idx = 0; idx < 256; idx = idx + 1)  shadow_k[idx]  = 32'hDEAD_BEEF;
      for (idx = 0; idx < 512; idx = idx + 1) begin
        shadow_i0[idx] = 32'hDEAD_BEEF;
        shadow_i1[idx] = 32'hDEAD_BEEF;
      end

      // Generate deterministic kernel & image bytes (0x00/0xFF extremes when requested)
      for (idx = 0; idx < K*K; idx = idx + 1)
        exp_ker[idx] = extremes_and_early_valid ? ((idx & 1) ? 8'hFF : 8'h00) : (((idx * 17 + N + K) % 255) + 1);
      for (idx = 0; idx < N*N; idx = idx + 1)
        exp_img[idx] = extremes_and_early_valid ? ((idx & 1) ? 8'h00 : 8'hFF) : (((idx * 29 + N * 3 + K) % 255) + 1);

      nk_words = (K*K + 3) / 4;
      ni_words = (N*N + 3) / 4;
      total_words = nk_words + ni_words;

      // Pack kernel words
      for (idx = 0; idx < nk_words; idx = idx + 1) begin
        w = 32'd0;
        for (b = 0; b < 4; b = b + 1) begin
          if (idx * 4 + b < K * K)
            w[8*b +: 8] = exp_ker[idx * 4 + b];
        end
        stream_words[idx] = w;
      end

      // Pack image words (starts on a new word)
      for (idx = 0; idx < ni_words; idx = idx + 1) begin
        w = 32'd0;
        for (b = 0; b < 4; b = b + 1) begin
          if (idx * 4 + b < N * N)
            w[8*b +: 8] = exp_img[idx * 4 + b];
        end
        stream_words[nk_words + idx] = w;
      end

      // Start job on falling edge (optionally with in_valid=1 already high -> must NOT consume while IDLE!)
      @(negedge clk);
      cfg_image_size  = N[6:0];
      cfg_kernel_size = K[4:0];
      start_load      = 1'b1;
      in_valid        = extremes_and_early_valid ? 1'b1 : 1'b0;
      in_data         = extremes_and_early_valid ? stream_words[0] : 32'hCAFE_BABE;
      if (in_ready !== 1'b0) begin
        $display("FAIL (N=%0d K=%0d): in_ready high in ST_IDLE during start_load", N, K);
        errors = errors + 1;
      end
      @(posedge clk); #1;
      if (!busy) begin
        $display("FAIL (N=%0d K=%0d): busy did not assert after start_load", N, K);
        errors = errors + 1;
      end

      idx = 0;
      cycles = 0;
      flush_seen = 0;
      done_pulses = 0;

      while (busy && cycles < 10000) begin
        @(negedge clk);
        start_load      = 1'b0;
        // Scramble cfg_* to verify input_loader latched them!
        cfg_image_size  = 7'd0;
        cfg_kernel_size = 5'd0;
        if (idx < total_words && ((cycles == 0 && extremes_and_early_valid) || (($random(seed) & 32'h7fffffff) % 100) >= gap_pct)) begin
          in_valid = 1'b1;
          in_data  = stream_words[idx];
        end else begin
          in_valid = 1'b0;
          in_data  = $random(seed); // garbage while in_valid == 0
        end

        // Sample handshake BEFORE posedge clk!
        if (in_valid && in_ready) idx = idx + 1;
        else if (!in_ready && busy) flush_seen = flush_seen + 1;

        @(posedge clk); #1;
        cycles = cycles + 1;
        if (load_done) done_pulses = done_pulses + 1;
      end

      // Check 1 more cycle to confirm load_done is strictly a 1-cycle pulse and busy is 0
      @(negedge clk); in_valid = 1'b0;
      @(posedge clk); #1;
      if (load_done || busy || in_ready) begin
        $display("FAIL (N=%0d K=%0d): post-done signals not idle (load_done=%b busy=%b in_ready=%b)",
                 N, K, load_done, busy, in_ready);
        errors = errors + 1;
      end
      if (done_pulses !== 1) begin
        $display("FAIL (N=%0d K=%0d): expected 1 load_done pulse, got %0d", N, K, done_pulses);
        errors = errors + 1;
      end
      if (idx !== total_words) begin
        $display("FAIL (N=%0d K=%0d): consumed %0d words, expected %0d", N, K, idx, total_words);
        errors = errors + 1;
      end
      if (!kernel_done) begin
        $display("FAIL (N=%0d K=%0d): kernel_done never asserted", N, K);
        errors = errors + 1;
      end

      // Verify every kernel SRAM word
      for (idx = 0; idx < nk_words; idx = idx + 1) begin
        if (shadow_k[idx] !== stream_words[idx]) begin
          $display("FAIL (N=%0d K=%0d) kernel word %0d: got %08x, exp %08x",
                   N, K, idx, shadow_k[idx], stream_words[idx]);
          errors = errors + 1;
        end
      end

      // Verify every row-aligned image SRAM word in Unit 0 and Unit 1
      str_words = (N + 3) / 4;
      for (r = 0; r < N; r = r + 1) begin
        for (c = 0; c < str_words; c = c + 1) begin
          exp_w = 32'd0;
          for (b = 0; b < 4; b = b + 1) begin
            if (c * 4 + b < N) exp_w[8*b +: 8] = exp_img[r * N + c * 4 + b];
          end
          got_w = (r < 32) ? shadow_i0[{r[4:0], c[3:0]}] : shadow_i1[{r[4:0], c[3:0]}];
          if (got_w !== exp_w) begin
            $display("FAIL (N=%0d K=%0d) img row=%0d word=%0d: got %08x, exp %08x",
                     N, K, r, c, got_w, exp_w);
            errors = errors + 1;
          end
        end
      end

      // Exact flush-cycle count: model the 0..3 byte carry register row by row
      exp_flush = 0; carry = 0;
      for (r = 0; r < N; r = r + 1) begin
        rem = N;
        while (rem > 0) begin
          need = (rem >= 4) ? 4 : rem;
          if (carry >= need) begin
            exp_flush = exp_flush + 1;
            carry = carry - need;
          end else begin
            carry = carry + 4 - need;
          end
          rem = rem - need;
        end
      end
      if (flush_seen !== exp_flush) begin
        $display("FAIL (N=%0d K=%0d): %0d flush cycles, expected %0d", N, K, flush_seen, exp_flush);
        errors = errors + 1;
      end

      // No stray writes: everything outside the expected words must still hold the sentinel
      for (idx = 0; idx < 512; idx = idx + 1) begin
        r = idx >> 4;
        c = idx & 15;
        if (!(r < N && c < str_words) && shadow_i0[idx] !== 32'hDEAD_BEEF) begin
          $display("FAIL (N=%0d K=%0d): stray image write unit 0 addr=%0d", N, K, idx);
          errors = errors + 1;
        end
        if (!((r + 32) < N && c < str_words) && shadow_i1[idx] !== 32'hDEAD_BEEF) begin
          $display("FAIL (N=%0d K=%0d): stray image write unit 1 addr=%0d", N, K, idx);
          errors = errors + 1;
        end
      end
      for (idx = nk_words; idx < 256; idx = idx + 1) begin
        if (shadow_k[idx] !== 32'hDEAD_BEEF) begin
          $display("FAIL (N=%0d K=%0d): stray kernel write addr=%0d", N, K, idx);
          errors = errors + 1;
        end
      end

      $display("%s job N=%0d K=%0d (gap=%0d%%, words=%0d, flush_cycles=%0d)",
               (errors == err0) ? "PASS" : "FAIL", N, K, gap_pct, total_words, flush_seen);
    end
  endtask

  initial begin
    #3;
    if (in_ready !== 1'b0 || busy !== 1'b0 || load_done !== 1'b0) begin
      $display("FAIL reset: outputs not 0 while rst_n==0");
      errors = errors + 1;
    end

    @(negedge clk);
    rst_n = 1'b1;

    run_job(16, 2,  0,  0);
    run_job(16, 16, 20, 1);  // O=1, 0x00/0xFF extremes + in_valid=1 during start_load
    run_job(17, 3,  35, 0);  // odd N%4==1, odd K, random gaps
    run_job(18, 4,  50, 0);  // N%4==2
    run_job(19, 5,  40, 0);  // N%4==3
    run_job(35, 7,  25, 0);  // crosses 32-row boundary between Unit 0 and Unit 1, N%4==3
    run_job(64, 16, 15, 0);  // max size (4096 B image across both units + 256 B kernel)
    run_job(17, 3,  0,  0);  // full speed (no in_valid gaps) with flush cycles
    run_job(63, 2,  0,  0);  // largest N%4==3: word 15 partial, rows 32..62 in Unit 1, full speed
    run_job(61, 15, 0,  0);  // N%4==1 near max, full speed
    run_job(62, 16, 60, 0);  // N%4==2 near max, heavy gaps, largest kernel
    run_job(33, 9,  0,  1);  // one row in Unit 1, extremes + in_valid early
    run_job(20, 6,  0,  0);  // N%4==0 that is not 16 or 64

    if (errors == 0) begin
      $display("tb_input_loader: ALL TESTS PASSED");
    end else begin
      $display("tb_input_loader: FAILED with %0d errors", errors);
    end
    $finish;
  end

endmodule
