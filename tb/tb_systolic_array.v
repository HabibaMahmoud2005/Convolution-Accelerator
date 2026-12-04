// tb_systolic_array.v - Unit testbench for systolic_array.v
//
// Tests:
//   1. Full 8x8 output tile (K=3, N=10, L=12) with 2*c col skew, r row skew,
//      gap cycles, and Director 4-col wave draining (cols 0..3 then cols 4..7).
//   2. Sneaky zero-sum output (acc == 0) + mid-pass/mid-drain stall (pipe_en=0).
//   3. Partial tile (sr=3, sc=5) + K=16 max sum (256 * 255 * 255 = 0xFE0100).
`timescale 1ns/1ps

module tb_systolic_array;
  // Bus encoding (must match pe.v)
  localparam [7:0]  KERNEL_TAG = 8'hFF;
  localparam [23:0] IDLE_BUS   = {KERNEL_TAG, 16'h0000};

  reg          clk = 1'b0;
  reg          rst_n = 1'b0;
  reg          pipe_en = 1'b0;
  reg  [63:0]  x_in = 64'd0;
  reg  [191:0] bus_in = {8{IDLE_BUS}};

  wire [191:0] bus_out;

  systolic_array dut (
    .clk(clk),
    .rst_n(rst_n),
    .pipe_en(pipe_en),
    .x_in(x_in),
    .bus_in(bus_in),
    .bus_out(bus_out)
  );

  always #5 clk = ~clk;

  function [23:0] kpkt;
    input       valid;
    input       end_bit;
    input [3:0] cnt;
    input [7:0] val;
    begin
      kpkt = {KERNEL_TAG, valid, end_bit, cnt, 2'b00, val};
    end
  endfunction

  // Image and kernel storage for reference computation
  reg [7:0] img [0:31][0:31];
  reg [7:0] ker [0:15][0:15];
  reg [23:0] exp_out [0:7][0:7];
  reg [23:0] got_out [0:7][0:7];
  integer    got_cnt [0:7];

  integer errors = 0;

  // Task to run a systolic pass for an sr x sc output tile with kernel K
  task run_tile_pass;
    input integer K;
    input integer sr;
    input integer sc;
    input integer stall_cycle; // -1 for no stall, else cycle tt to stall 5 cycles
    input integer do_clear;    // 1 = assert clear & flush, 0 = back-to-back without clear/flush
    integer L, Lr, ml, total_tt, tt, r, c, n, m, ki, kj, i, j;
    integer dir_init;
    reg [23:0] col_bus;
    reg [7:0]  px;
    integer    sum;
    integer    flush;
    begin
      Lr = sc + K - 1;
      L  = ((Lr + 3) / 4) * 4;
      ml = (K - 1) * L + (K - 1);
      total_tt = ml + 35;

      // Compute expected outputs
      for (r = 0; r < sr; r = r + 1) begin
        for (c = 0; c < sc; c = c + 1) begin
          sum = 0;
          for (ki = 0; ki < K; ki = ki + 1)
            for (kj = 0; kj < K; kj = kj + 1)
              sum = sum + img[r + ki][c + kj] * ker[ki][kj];
          exp_out[r][c] = sum[23:0];
        end
      end

      for (c = 0; c < 8; c = c + 1) got_cnt[c] = 0;

      if (do_clear) begin
        @(negedge clk);
        pipe_en = 1'b1;
        x_in = 64'd0;
        bus_in = {8{IDLE_BUS}};
        for (flush = 0; flush < 8; flush = flush + 1) begin
          @(posedge clk); #1;
        end
      end else begin
        pipe_en = 1'b1;
      end

      // Stream pass cycles tt = 0 .. total_tt
      for (tt = 0; tt <= total_tt; tt = tt + 1) begin
        // Optional mid-pass stall
        if (tt == stall_cycle) begin
          for (i = 0; i < 5; i = i + 1) begin
            @(negedge clk);
            pipe_en = 1'b0;
            @(posedge clk); #1;
          end
        end

        @(negedge clk);
        pipe_en = 1'b1;
        // Drive left edge (rows 0..7)
        for (r = 0; r < 8; r = r + 1) begin
          n = tt - r;
          if (r < sr && n >= 0 && n < K * L && (n % L) < Lr) begin
            px = img[r + (n / L)][n % L];
            x_in[8*r +: 8] = px;
          end else begin
            x_in[8*r +: 8] = 8'd0;
          end
        end

        // Drive top edge (cols 0..7)
        for (c = 0; c < 8; c = c + 1) begin
          m = tt - 2 * c;
          dir_init = 1 + 2 * (c % 4);
          if (c < sc && m >= 0 && m <= ml && (m % L) < K) begin
            col_bus = kpkt(1'b1, (m == ml), dir_init[3:0], ker[m / L][m % L]);
          end else begin
            col_bus = IDLE_BUS;
          end
          bus_in[24*c +: 24] = col_bus;
        end

        @(posedge clk); #1;

        // Capture bottom edge outputs (when [23:16] != KERNEL_TAG)
        for (c = 0; c < sc; c = c + 1) begin
          col_bus = bus_out[24*c +: 24];
          if (col_bus[23:16] != KERNEL_TAG) begin
            if (got_cnt[c] < 8) begin
              // Row 7 exits first (got_cnt=0 -> r=7), Row 0 exits last (got_cnt=7 -> r=0)
              got_out[7 - got_cnt[c]][c] = col_bus;
              got_cnt[c] = got_cnt[c] + 1;
            end
          end
        end
      end

      // Verify all sr x sc outputs
      for (c = 0; c < sc; c = c + 1) begin
        if (got_cnt[c] !== 8) begin
          $display("FAIL col %0d: expected 8 drained rows, got %0d", c, got_cnt[c]);
          errors = errors + 1;
        end
        for (r = 0; r < sr; r = r + 1) begin
          if (got_out[r][c] !== exp_out[r][c]) begin
            $display("FAIL (%0d,%0d): got %0d, expected %0d", r, c, got_out[r][c], exp_out[r][c]);
            errors = errors + 1;
          end
        end
      end
    end
  endtask

  integer r, c;

  initial begin
    #3;
    @(negedge clk);
    rst_n = 1'b1;

    // Test 1: Full 8x8 tile, K=3, ramp image + sneaky zero region at (0,0)
    for (r = 0; r < 16; r = r + 1)
      for (c = 0; c < 16; c = c + 1)
        img[r][c] = (r < 3 && c < 3) ? 8'd0 : ((r * 13 + c * 7 + 1) & 8'hFF);
    for (r = 0; r < 3; r = r + 1)
      for (c = 0; c < 3; c = c + 1)
        ker[r][c] = (r * 3 + c + 1) & 8'hFF;

    $display("Running Test 1: Full 8x8 tile, K=3, zero-sum at (0,0) (no clear/flush)...");
    run_tile_pass(3, 8, 8, -1, 0);

    // Test 2: Full 8x8 tile, K=3, with mid-pass stall at cycle 20
    $display("Running Test 2: Full 8x8 tile, K=3, with 5-cycle mid-pass stall...");
    run_tile_pass(3, 8, 8, 20, 1);

    // Test 3: Partial edge tile (sr=3, sc=5), K=5
    for (r = 0; r < 16; r = r + 1)
      for (c = 0; c < 16; c = c + 1)
        img[r][c] = (r * 5 + c * 11) & 8'hFF;
    for (r = 0; r < 5; r = r + 1)
      for (c = 0; c < 5; c = c + 1)
        ker[r][c] = (r + c + 1) & 8'hFF;
    $display("Running Test 3: Partial tile (3x5), K=5...");
    run_tile_pass(5, 3, 5, -1, 1);

    // Test 4: K=16 worst-case max sum (255 * 255 * 256 = 0xFE0100) on 2x2 tile
    for (r = 0; r < 20; r = r + 1)
      for (c = 0; c < 20; c = c + 1)
        img[r][c] = 8'd255;
    for (r = 0; r < 16; r = r + 1)
      for (c = 0; c < 16; c = c + 1)
        ker[r][c] = 8'd255;
    $display("Running Test 4: K=16 max sum (0xFE0100)...");
    run_tile_pass(16, 2, 2, -1, 1);

    // Test 5: K=2 (min kernel), 8x8 tile, with mid-drain stall at tt = ml + 18 = 31
    for (r = 0; r < 16; r = r + 1)
      for (c = 0; c < 16; c = c + 1)
        img[r][c] = (r * 3 + c * 9 + 2) & 8'hFF;
    for (r = 0; r < 2; r = r + 1)
      for (c = 0; c < 2; c = c + 1)
        ker[r][c] = (r * 2 + c + 5) & 8'hFF;
    $display("Running Test 5: K=2, 8x8 tile, mid-drain stall...");
    run_tile_pass(2, 8, 8, 31, 1);

    // Test 6: Back-to-back pass WITHOUT clear=1 or 8-cycle flush
    for (r = 0; r < 16; r = r + 1)
      for (c = 0; c < 16; c = c + 1)
        img[r][c] = (r * 17 + c * 3 + 7) & 8'hFF;
    for (r = 0; r < 3; r = r + 1)
      for (c = 0; c < 3; c = c + 1)
        ker[r][c] = (r + c * 2 + 1) & 8'hFF;
    $display("Running Test 6: Back-to-back K=3 pass without clear or flush...");
    run_tile_pass(3, 8, 8, -1, 0);

    if (errors == 0) begin
      $display("tb_systolic_array: ALL TESTS PASSED");
    end else begin
      $display("tb_systolic_array: FAILED with %0d errors", errors);
    end
    $finish;
  end

endmodule