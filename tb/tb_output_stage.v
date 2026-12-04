// tb_output_stage.v - Unit testbench for output_stage.v (Verilog-2005)
//
// Tests:
//   1. End-of-kernel encoding on down_pass[191:178] -> director 01001..01111 -> 10000..11111 -> 00000
//   2. 1-cycle combinational mux + scaler, 1-cycle shifter
//   3. Cols 1-4 (down_pass[191:96]) followed by Cols 5-8 (down_pass[95:0])
//   4. Scaling, shifting, and saturation to 255
`timescale 1ns/1ps

module tb_output_stage;
  reg          clk = 1'b0;
  reg          rst_n = 1'b0;
  reg  [7:0]   cfg_scale = 8'd1;
  reg  [4:0]   cfg_shift = 5'd0;
  reg  [191:0] down_pass = {8{24'hFF0000}};

  wire [3:0]   pix_valid;
  wire [31:0]  pixels;

  output_stage dut (
    .clk       (clk),
    .rst_n     (rst_n),
    .cfg_scale (cfg_scale),
    .cfg_shift (cfg_shift),
    .down_pass (down_pass),
    .pix_valid (pix_valid),
    .pixels    (pixels)
  );

  always #5 clk = ~clk;

  integer errors = 0;
  integer cyc;

  task check_word;
    input [3:0]  exp_v;
    input [31:0] exp_p;
    begin
      if (pix_valid !== exp_v || pixels !== exp_p) begin
        $display("FAIL t=%0t: pix_valid=%b(exp %b) pixels=%h(exp %h)",
                 $time, pix_valid, exp_v, pixels, exp_p);
        errors = errors + 1;
      end
    end
  endtask

  initial begin
    @(posedge clk);
    rst_n <= 1'b1;
    @(posedge clk);

    // Trigger end_of_kernel on col 1 (down_pass[191:168]):
    // [191:184]=8'hFF, [183]=1 (valid), [182]=1 (end), [181:178]=4'b1001 (9) -> 24'hFFE400
    cfg_scale <= 8'd77;
    cfg_shift <= 5'd9;
    down_pass <= {24'hFFE400, {7{24'hFF0000}}};
    @(posedge clk); // director_reg loads 5'b01001
    down_pass <= {8{24'hFF0000}};

    // Wait 7 cycles for director_reg 01001..01111 -> 10000 (scaler_en=1, cols 1..4)
    for (cyc = 0; cyc < 7; cyc = cyc + 1) begin
      @(posedge clk);
      check_word(4'b0000, 32'd0);
    end

    // Cycle 0 of 16: cols 1..4 active (down_pass[191:96]) = (1000, 4000, 0, 500)
    // (1000*77)>>9=150, (4000*77)>>9=255(sat), 0->0, (500*77)>>9=75
    down_pass <= {24'd500, 24'd0, 24'd4000, 24'd1000, {4{24'h000000}}};
    @(posedge clk); // scaler latches cols 1..4 (director 10000 -> 10001)
    // Drive cols 5..8 values early? No, wait 7 more cycles for cols 5..8
    down_pass <= {8{24'd0}};
    @(posedge clk); // shifter latches cols 1..4
    #1;
    check_word(4'b1111, {8'd75, 8'd0, 8'd255, 8'd150});

    // Advance remaining 6 cycles of cols 1..4 (director 10010..10111)
    repeat (6) @(posedge clk);

    // Cycle 8 of 16: cols 5..8 active (down_pass[95:0]) = (100, 200, 300, 400)
    // (100*77)>>9=15, (200*77)>>9=30, (300*77)>>9=45, (400*77)>>9=60
    down_pass <= {{4{24'd0}}, 24'd400, 24'd300, 24'd200, 24'd100};
    @(posedge clk); // scaler latches cols 5..8 (director 11000 -> 11001)
    @(posedge clk); // shifter latches cols 5..8
    #1;
    check_word(4'b1111, {8'd60, 8'd45, 8'd30, 8'd15});

    // Wait remaining cycles until pipeline drains and pix_valid returns to 0
    repeat (10) @(posedge clk);
    #1;
    check_word(4'b0000, pixels);

    if (errors == 0)
      $display("ALL TESTS PASSED");
    else
      $display("FAILED with %0d errors", errors);
    $finish;
  end

endmodule

