// tb_output_stage.v - Comprehensive self-checking testbench for output_stage.v (Verilog-2005)
`timescale 1ns/1ps

module tb_output_stage;

  // Clock and active-low reset signals
  reg          clk       = 1'b0;
  reg          rst_n     = 1'b0;

  // Configuration and data inputs to the DUT
  reg  [7:0]   cfg_scale = 8'd1;
  reg  [4:0]   cfg_shift = 5'd0;
  reg  [191:0] down_pass = {8{24'hFF0000}};

  // Round bias 2^(s-1) (0 when s == 0). In the full design the controller computes this once
  // per job at the accept edge; here it follows cfg_shift, which is constant during a pass.
  wire [30:0]  cfg_bias  = (cfg_shift == 5'd0) ? 31'd0 : (31'd1 << (cfg_shift - 5'd1));

  // Outputs observed from the DUT
  wire [3:0]   pix_valid;
  wire [31:0]  pixels;

  // Instantiate the Device Under Test (output_stage)
  output_stage dut (
    .clk       (clk),
    .rst_n     (rst_n),
    .cfg_scale (cfg_scale),
    .cfg_shift (cfg_shift),
    .cfg_bias  (cfg_bias),
    .down_pass (down_pass),
    .pix_valid (pix_valid),
    .pixels    (pixels)
  );

  // Generate a 100 MHz clock (10 ns period)
  always #5 clk = ~clk;

  // Counters for tracking test status and pseudo-random seed
  integer errors      = 0;
  integer checks      = 0;
  integer seed        = 32'hC0FFEE42;
  integer i;
  integer rand_pass;

  // Storage for one 16-cycle pass of 8-column inputs and their expected 4-byte outputs
  reg [191:0] pass_frames [0:15];
  reg [31:0]  exp_pixels  [0:15];

  // Golden reference model matching scaler.v (mult stage + add stage) + shifter.v exact arithmetic
  function [7:0] ref_pixel;
    input [23:0] acc;
    input [7:0]  scale;
    input [4:0]  shift;
    reg   [31:0] prod;
    reg   [32:0] bias;
    reg   [32:0] sum;
    reg   [32:0] shifted;
    begin
      // Compute 32-bit unsigned product
      prod    = acc * scale;
      // Compute round-half-up bias (0 when shift == 0)
      bias    = (shift == 5'd0) ? 33'd0 : (33'd1 << (shift - 5'd1));
      // Add bias in 33-bit precision to prevent overflow at large shifts
      sum     = {1'b0, prod} + bias;
      // Logical right-shift by cfg_shift
      shifted = sum >> shift;
      // Clamp any value >= 256 to 255
      ref_pixel = (|shifted[32:8]) ? 8'hFF : shifted[7:0];
    end
  endfunction

  // Helper function to pack 4 expected pixels from a 96-bit (4x24-bit) half-bus
  function [31:0] ref_word;
    input [95:0] half_bus;
    input [7:0]  scale;
    input [4:0]  shift;
    begin
      // Lane 3 (MSB) down to Lane 0 (LSB) matching output_stage.v generate loop
      ref_word = {
        ref_pixel(half_bus[95:72], scale, shift),
        ref_pixel(half_bus[71:48], scale, shift),
        ref_pixel(half_bus[47:24], scale, shift),
        ref_pixel(half_bus[23:0],  scale, shift)
      };
    end
  endfunction

  // Helper task to compare DUT outputs against expected valid mask and pixel word
  task check_out;
    input [3:0]   exp_v;
    input [31:0]  exp_p;
    input         check_data;
    input [127:0] tag;
    begin
      // Increment total assertion count
      checks = checks + 1;
      // Fail if pix_valid mismatches or if data mismatches when checked
      if (pix_valid !== exp_v || (check_data && (pixels !== exp_p))) begin
        $display("FAIL [%0s] t=%0t: pix_valid=%b (exp %b), pixels=%h (exp %h)",
                 tag, $time, pix_valid, exp_v, pixels, exp_p);
        errors = errors + 1;
      end
    end
  endtask

  // Helper task to build a 24-bit end_of_kernel header for column 1
  function [191:0] make_eok_bus;
    input [3:0] init_val;
    begin
      // [191:184]=8'hFF, [183]=1 (valid), [182]=1 (end), [181:178]=init_val, [177:168]=0
      make_eok_bus = {8'hFF, 1'b1, 1'b1, init_val, 10'd0, {7{24'hFF0000}}};
    end
  endfunction

  // Reusable task to run a complete 16-cycle pass and verify every single cycle
  task run_pass;
    input [3:0]   init_val;
    input [7:0]   scale;
    input [4:0]   shift;
    input         inject_mid_eok;
    input [127:0] tag;
    integer wait_cycles;
    integer w;
    integer c;
    begin
      // Precompute expected 32-bit pixel words for all 16 active cycles
      for (c = 0; c < 16; c = c + 1) begin
        // Cycles 0..7 select cols 1..4 [191:96]; cycles 8..15 select cols 5..8 [95:0]
        if (c < 8)
          exp_pixels[c] = ref_word(pass_frames[c][191:96], scale, shift);
        else
          exp_pixels[c] = ref_word(pass_frames[c][95:0], scale, shift);
      end

      // Drive configuration and end_of_kernel trigger cleanly on negedge clk
      @(negedge clk);
      cfg_scale = scale;
      cfg_shift = shift;
      down_pass = make_eok_bus(init_val);

      // Posedge loads director_reg = {1'b0, init_val}; output must remain invalid
      @(posedge clk);
      #1;
      check_out(4'b0000, 32'd0, 1'b0, tag);

      // Count up from init_val until director_reg reaches 5'b10000 (16)
      wait_cycles = 16 - init_val;
      for (w = 0; w < wait_cycles; w = w + 1) begin
        // Return bus to idle during countdown
        @(negedge clk);
        down_pass = {8{24'hFF0000}};
        // Verify pix_valid stays low throughout the countdown
        @(posedge clk);
        #1;
        check_out(4'b0000, 32'd0, 1'b0, tag);
      end

      // Stream all 16 active frames (8 cycles cols 1..4, 8 cycles cols 5..8)
      for (c = 0; c < 16; c = c + 1) begin
        // Drive frame c on negedge before the scaler samples it
        @(negedge clk);
        down_pass = pass_frames[c];
        // Optionally inject a spurious end_of_kernel on col 1 while cols 5..8 are active
        if (inject_mid_eok && (c == 10)) begin
          down_pass[191:168] = 24'hFFE400;
        end

        // Sample outputs after posedge
        @(posedge clk);
        #1;
        // Cycles 0..2 fill the pipeline only (mux_q register, scaler multiply, scaler add);
        // cycles 3..15 emit shifter outputs for frame c-3
        if (c < 3)
          check_out(4'b0000, 32'd0, 1'b0, tag);
        else
          check_out(4'b1111, exp_pixels[c - 3], 1'b1, tag);
      end

      // Drain cycle 0: shifter emits frame 13; director_reg is now 0
      @(negedge clk);
      down_pass = {8{24'hFF0000}};
      @(posedge clk);
      #1;
      check_out(4'b1111, exp_pixels[13], 1'b1, tag);

      // Drain cycle 1: shifter emits frame 14
      @(negedge clk);
      @(posedge clk);
      #1;
      check_out(4'b1111, exp_pixels[14], 1'b1, tag);

      // Drain cycle 2: shifter emits the final frame (frame 15)
      @(negedge clk);
      @(posedge clk);
      #1;
      check_out(4'b1111, exp_pixels[15], 1'b1, tag);

      // Drain cycle 3: pix_valid drops to 0 and pixels holds its last value
      @(negedge clk);
      @(posedge clk);
      #1;
      check_out(4'b0000, exp_pixels[15], 1'b1, tag);
    end
  endtask

  // Independent spec model: integer quotient and remainder, no bias trick.
  // Exact halves round up: remainder*2 >= 2^shift  ->  quotient + 1
  function [7:0] spec_pixel;
    input [23:0] acc;
    input [7:0]  scale;
    input [4:0]  shift;
    reg   [63:0] p;
    reg   [63:0] q;
    reg   [63:0] rem;
    reg   [63:0] half;
    begin
      p    = acc * scale;
      q    = p >> shift;
      rem  = p - (q << shift);
      half = 64'd1 << shift;
      if ((rem * 2) >= half)
        q = q + 1;
      spec_pixel = (q > 64'd255) ? 8'hFF : q[7:0];
    end
  endfunction

  // Check one hard-coded expected value against both the bias model and the spec model
  task check_const;
    input [23:0] acc;
    input [7:0]  scale;
    input [4:0]  shift;
    input [7:0]  exp;
    begin
      checks = checks + 1;
      if (ref_pixel(acc, scale, shift) !== exp || spec_pixel(acc, scale, shift) !== exp) begin
        $display("FAIL [T7_CONST] acc=%0d M=%0d s=%0d: ref=%0d spec=%0d exp=%0d",
                 acc, scale, shift, ref_pixel(acc, scale, shift), spec_pixel(acc, scale, shift), exp);
        errors = errors + 1;
      end
    end
  endtask

  // Check that the bias model used by this testbench agrees with the spec model
  task check_agree;
    input [23:0] acc;
    input [7:0]  scale;
    input [4:0]  shift;
    begin
      checks = checks + 1;
      if (ref_pixel(acc, scale, shift) !== spec_pixel(acc, scale, shift)) begin
        $display("FAIL [T7_AGREE] acc=%0d M=%0d s=%0d: ref=%0d spec=%0d",
                 acc, scale, shift, ref_pixel(acc, scale, shift), spec_pixel(acc, scale, shift));
        errors = errors + 1;
      end
    end
  endtask

  // Values used by run_tie_pass: tie_val[l] is rotated across the 8 columns frame by frame
  reg [23:0] tie_val [0:7];
  integer    tie_f;
  integer    tie_l;

  // Fill all 16 frames from tie_val, check the models agree, then run the full pass
  task run_tie_pass;
    input [3:0]   init_val;
    input [7:0]   scale;
    input [4:0]   shift;
    input         inject_mid_eok;
    input [127:0] tag;
    begin
      for (tie_f = 0; tie_f < 16; tie_f = tie_f + 1)
        for (tie_l = 0; tie_l < 8; tie_l = tie_l + 1)
          pass_frames[tie_f][24*tie_l +: 24] = tie_val[(tie_l + tie_f) % 8];
      for (tie_l = 0; tie_l < 8; tie_l = tie_l + 1)
        check_agree(tie_val[tie_l], scale, shift);
      run_pass(init_val, scale, shift, inject_mid_eok, tag);
    end
  endtask

  // Main test sequence
  initial begin
    // Enable VCD waveform dumping for GTKWave inspection
    $dumpfile("tb_output_stage.vcd");
    $dumpvars(0, tb_output_stage);

    // -------------------------------------------------------------------------
    // TEST 1: Reset, Idle Stability, and False-Trigger Immunity
    // -------------------------------------------------------------------------
    rst_n     = 1'b0;
    cfg_scale = 8'd1;
    cfg_shift = 5'd0;
    down_pass = {8{24'hFF0000}};
    repeat (2) @(posedge clk);
    #1;
    // Verify reset clears outputs
    check_out(4'b0000, 32'd0, 1'b1, "T1_RESET");

    // Release reset on negedge
    @(negedge clk);
    rst_n = 1'b1;

    // Drive max legal accumulator (255*255*16*16 = 24'hFE0100) while idle
    @(negedge clk);
    down_pass = {8{24'hFE0100}};
    repeat (4) begin
      @(posedge clk);
      #1;
      check_out(4'b0000, 32'd0, 1'b1, "T1_MAX_ACC_IDLE");
    end

    // Drive partial header patterns (valid=1/end=0 and valid=0/end=1) while idle
    @(negedge clk);
    down_pass = {24'hFF8000, {7{24'hFF0000}}};
    @(posedge clk);
    #1;
    check_out(4'b0000, 32'd0, 1'b1, "T1_NO_END_BIT");

    @(negedge clk);
    down_pass = {24'hFF4000, {7{24'hFF0000}}};
    @(posedge clk);
    #1;
    check_out(4'b0000, 32'd0, 1'b1, "T1_NO_VAL_BIT");

    // -------------------------------------------------------------------------
    // TEST 2: Rounding Half-Up, Saturation, Mux Isolation, & Mid-Pass EOK Ignore
    // -------------------------------------------------------------------------
    // Scale=77, Shift=9 (bias=256):
    //   acc=10  -> 10*77=770   -> without bias: 1, with bias: (770+256)>>9 = 2
    //   acc=100 -> 100*77=7700 -> (7700+256)>>9 = 15
    //   acc=1693 -> 1693*77=130361 -> (130361+256)>>9 = 255 (exact max before sat)
    //   acc=1700 -> 1700*77=130900 -> (130900+256)>>9 = 256 -> clamped to 255
    for (i = 0; i < 16; i = i + 1) begin
      if (i < 8) begin
        // Put real test data in cols 1..4 [191:96] and decoy values in cols 5..8 [95:0]
        pass_frames[i] = {
          24'd10   + i[23:0],
          24'd1693 + i[23:0],
          24'd0    + (i[23:0] * 24'd3),
          24'd1700 + i[23:0],
          {4{24'h123456}}
        };
      end else begin
        // Put decoy values in cols 1..4 [191:96] and real test data in cols 5..8 [95:0]
        pass_frames[i] = {
          {4{24'h654321}},
          24'd10   + (i[23:0] * 24'd7),
          24'd3    + i[23:0],
          24'd500  + i[23:0],
          24'd4000 + i[23:0]
        };
      end
    end
    // Run pass with init_val=9 and mid-pass spurious EOK injection enabled
    run_pass(4'd9, 8'd77, 5'd9, 1'b1, "T2_ROUND_SAT");

    // -------------------------------------------------------------------------
    // TEST 3: Zero-Shift Edge Case (cfg_shift = 0 -> bias must be 0)
    // -------------------------------------------------------------------------
    for (i = 0; i < 16; i = i + 1) begin
      pass_frames[i] = {
        24'd0, 24'd1, 24'd255, 24'd256,
        24'd85, 24'd86, 24'd128, 24'hFE0100
      };
    end
    // Test with scale=1, shift=0 (exact pass-through + clamp at 256)
    run_pass(4'd9, 8'd1, 5'd0, 1'b0, "T3_SHIFT0_S1");
    // Test with scale=3, shift=0 (85*3=255, 86*3=258->255)
    run_pass(4'd12, 8'd3, 5'd0, 1'b0, "T3_SHIFT0_S3");

    // -------------------------------------------------------------------------
    // TEST 4: Maximum Shift & 33-bit Sum Boundary (cfg_shift = 31, scale = 255)
    // -------------------------------------------------------------------------
    for (i = 0; i < 16; i = i + 1) begin
      pass_frames[i] = {
        24'hFE0100, 24'hFFFFFF, 24'h800000, 24'h400000,
        24'h000000, 24'h7FFFFF, 24'hC00000, 24'hFE0100
      };
    end
    // Verify 33-bit (acc*255 + 2^30) >> 31 does not overflow or truncate
    run_pass(4'd1, 8'd255, 5'd31, 1'b0, "T4_MAX_SHIFT31");

    // -------------------------------------------------------------------------
    // TEST 5: Zero-Bubble Back-to-Back Pass (re-trigger while Pass A drains)
    // -------------------------------------------------------------------------
    for (i = 0; i < 16; i = i + 1) begin
      pass_frames[i] = {
        24'd100 + i[23:0], 24'd200 + i[23:0], 24'd300 + i[23:0], 24'd400 + i[23:0],
        24'd500 + i[23:0], 24'd600 + i[23:0], 24'd700 + i[23:0], 24'd800 + i[23:0]
      };
    end
    // Precompute Pass A expected words (scale=64, shift=8 -> divide by 4)
    for (i = 0; i < 16; i = i + 1) begin
      if (i < 8)
        exp_pixels[i] = ref_word(pass_frames[i][191:96], 8'd64, 5'd8);
      else
        exp_pixels[i] = ref_word(pass_frames[i][95:0], 8'd64, 5'd8);
    end

    // Launch Pass A with init_val = 15 (minimum 1-cycle countdown)
    @(negedge clk);
    cfg_scale = 8'd64;
    cfg_shift = 5'd8;
    down_pass = make_eok_bus(4'd15);
    @(posedge clk); #1;
    check_out(4'b0000, 32'd0, 1'b0, "T5_B2B_A_LOAD");

    // 1 wait cycle (15 -> 16)
    @(negedge clk);
    down_pass = {8{24'hFF0000}};
    @(posedge clk); #1;
    check_out(4'b0000, 32'd0, 1'b0, "T5_B2B_A_WAIT");

    // Stream Pass A frames 0..15
    for (i = 0; i < 16; i = i + 1) begin
      @(negedge clk);
      down_pass = pass_frames[i];
      @(posedge clk); #1;
      if (i < 3)
        check_out(4'b0000, 32'd0, 1'b0, "T5_B2B_A_ACT0");
      else
        check_out(4'b1111, exp_pixels[i - 3], 1'b1, "T5_B2B_A_ACT");
    end

    // Immediately assert Pass B EOK on Pass A's Drain 0 cycle (director_reg == 0)
    @(negedge clk);
    down_pass = make_eok_bus(4'd15);
    @(posedge clk); #1;
    // Pass A's frame-13 word must still exit cleanly while Pass B loads director_reg = 15
    check_out(4'b1111, exp_pixels[13], 1'b1, "T5_B2B_OVERLAP");

    // Pass B wait cycle (15 -> 16) coincides with Pass A's Drain 1 (frame 14)
    @(negedge clk);
    down_pass = {8{24'hFF0000}};
    @(posedge clk); #1;
    check_out(4'b1111, exp_pixels[14], 1'b1, "T5_B2B_B_WAIT");

    // Stream Pass B frames 0..15 and verify every word
    for (i = 0; i < 16; i = i + 1) begin
      @(negedge clk);
      down_pass = pass_frames[i];
      @(posedge clk); #1;
      if (i == 0)       // Pass A's Drain 2: its final word (frame 15)
        check_out(4'b1111, exp_pixels[15], 1'b1, "T5_B2B_B_ACT0");
      else if (i < 3)   // Pass B fills the pipeline; pixels holds Pass A's last word
        check_out(4'b0000, exp_pixels[15], 1'b1, "T5_B2B_B_ACT1");
      else
        check_out(4'b1111, exp_pixels[i - 3], 1'b1, "T5_B2B_B_ACT");
    end
    // Drain Pass B
    @(negedge clk);
    down_pass = {8{24'hFF0000}};
    @(posedge clk); #1;
    check_out(4'b1111, exp_pixels[13], 1'b1, "T5_B2B_B_DR0");
    @(negedge clk);
    @(posedge clk); #1;
    check_out(4'b1111, exp_pixels[14], 1'b1, "T5_B2B_B_DR1");
    @(negedge clk);
    @(posedge clk); #1;
    check_out(4'b1111, exp_pixels[15], 1'b1, "T5_B2B_B_DR2");
    @(negedge clk);
    @(posedge clk); #1;
    check_out(4'b0000, exp_pixels[15], 1'b1, "T5_B2B_B_DR3");

    // -------------------------------------------------------------------------
    // TEST 6: Randomized Stress Test (10 passes across random configs & data)
    // -------------------------------------------------------------------------
    for (rand_pass = 0; rand_pass < 10; rand_pass = rand_pass + 1) begin : gen_rand_passes
      reg [3:0] r_init;
      reg [7:0] r_scale;
      reg [4:0] r_shift;
      reg [23:0] r_acc [0:7];
      integer lane;

      // Pick valid random init_val (1..15), scale (1..255), and shift (0..31)
      r_init  = ({$random(seed)} % 15) + 1;
      r_scale = ({$random(seed)} % 255) + 1;
      r_shift = {$random(seed)} % 32;

      // Populate 16 frames with random legal accumulators (0 .. 24'hFE0100)
      for (i = 0; i < 16; i = i + 1) begin
        for (lane = 0; lane < 8; lane = lane + 1) begin
          r_acc[lane] = {$random(seed)} % 24'hFE0101;
        end
        pass_frames[i] = {
          r_acc[7], r_acc[6], r_acc[5], r_acc[4],
          r_acc[3], r_acc[2], r_acc[1], r_acc[0]
        };
      end

      // Execute and verify the randomized pass
      run_pass(r_init, r_scale, r_shift, 1'b1, "T6_RANDOM");
    end

    // -------------------------------------------------------------------------
    // TEST 7: Exact .5 ties must round UP (hard-coded values + independent spec model)
    // -------------------------------------------------------------------------
    // Hard-coded ties (acc*M / 2^s ends in exactly .5):
    check_const(24'd6,       8'd3,   5'd2,  8'd5);    //   4.5 ->   5
    check_const(24'd2,       8'd1,   5'd2,  8'd1);    //   0.5 ->   1 (truncation would give 0)
    check_const(24'd1,       8'd1,   5'd1,  8'd1);    //   0.5 ->   1
    check_const(24'd3,       8'd1,   5'd1,  8'd2);    //   1.5 ->   2
    check_const(24'd10,      8'd1,   5'd2,  8'd3);    //   2.5 ->   3
    check_const(24'd507,     8'd1,   5'd1,  8'd254);  // 253.5 -> 254
    check_const(24'd509,     8'd1,   5'd1,  8'd255);  // 254.5 -> 255
    check_const(24'd511,     8'd1,   5'd1,  8'd255);  // 255.5 -> 256 -> clamped to 255
    check_const(24'd8388608, 8'd128, 5'd31, 8'd1);    //   0.5 ->   1 (large shift)
    check_const(24'd6291456, 8'd128, 5'd29, 8'd2);    //   1.5 ->   2 (large shift)

    // Pass A: M=3, s=2, every column is a tie (x.5)
    tie_val[0] = 24'd2;  tie_val[1] = 24'd6;  tie_val[2] = 24'd10; tie_val[3] = 24'd14;
    tie_val[4] = 24'd18; tie_val[5] = 24'd22; tie_val[6] = 24'd26; tie_val[7] = 24'd30;
    run_tie_pass(4'd9, 8'd3, 5'd2, 1'b0, "T7_TIE_A");

    // Pass B: M=1, s=1, odd sums are ties, including those around the clamp at 255
    tie_val[0] = 24'd1;   tie_val[1] = 24'd3;   tie_val[2] = 24'd5;   tie_val[3] = 24'd507;
    tie_val[4] = 24'd509; tie_val[5] = 24'd511; tie_val[6] = 24'd253; tie_val[7] = 24'd255;
    run_tie_pass(4'd15, 8'd1, 5'd1, 1'b0, "T7_TIE_B");

    // Pass C: M=128, s=31, ties with values just below and just above the tie
    tie_val[0] = 24'd8388608; tie_val[1] = 24'd8388607; tie_val[2] = 24'd8388609; tie_val[3] = 24'd8388608;
    tie_val[4] = 24'd8388607; tie_val[5] = 24'd8388609; tie_val[6] = 24'd8388608; tie_val[7] = 24'd8388608;
    run_tie_pass(4'd1, 8'd128, 5'd31, 1'b1, "T7_TIE_C");

    // Pass D: M=128, s=29, ties 0.5 / 1.5 / 2.5 / 3.5 with values just below a tie
    tie_val[0] = 24'd2097152;  tie_val[1] = 24'd6291456;  tie_val[2] = 24'd10485760; tie_val[3] = 24'd14680064;
    tie_val[4] = 24'd2097151;  tie_val[5] = 24'd6291455;  tie_val[6] = 24'd2097152;  tie_val[7] = 24'd6291456;
    run_tie_pass(4'd12, 8'd128, 5'd29, 1'b0, "T7_TIE_D");

    // Print final summary
    if (errors == 0)
      $display("ALL TESTS PASSED (%0d checks verified, 0 errors)", checks);
    else
      $display("FAILED with %0d errors out of %0d checks", errors, checks);

    $finish;
  end

endmodule