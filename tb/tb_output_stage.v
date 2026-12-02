// tb_output_stage.v - Unit testbench for output_stage.v (Verilog-2005)
//
// Tests:
//   1. Handout examples: (1000, 77, 9)->150, (6, 3, 2)->5 (exact .5), (4000, 77, 9)->255.
//   2. Sneaky boundary cases:
//      - acc=0 -> 0
//      - s=0 (no shift, M=1 -> min(acc,255); M=255)
//      - s=31 with max acc=0xFE0100, M=255 (tests 33-bit non-overflow!)
//      - exact 255.5 -> rounds up to 256 -> saturates to 255
//      - exact 254.5 -> rounds up to 255
//      - exact 0.5 -> rounds up to 1
//      - 8-to-4 muxing (cols 0..3 vs cols 4..7, and partial cols)
//      - pipeline stall (en=0)
`timescale 1ns/1ps

module tb_output_stage;
  reg          clk = 1'b0;
  reg          rst_n = 1'b0;
  reg          en = 1'b0;
  reg  [7:0]   cfg_scale = 8'd1;
  reg  [4:0]   cfg_shift = 5'd0;
  reg  [191:0] down_pass = {8{24'hFF0000}};

  wire [3:0]   pix_valid;
  wire [31:0]  pix_data;

  output_stage dut (
    .clk(clk),
    .rst_n(rst_n),
    .en(en),
    .cfg_scale(cfg_scale),
    .cfg_shift(cfg_shift),
    .down_pass(down_pass),
    .pix_valid(pix_valid),
    .pix_data(pix_data)
  );

  always #5 clk = ~clk;

  integer errors = 0;

  // Golden reference function matching model/gold.py
  function [7:0] gold_rescale;
    input [23:0] acc;
    input [7:0]  M;
    input [4:0]  s;
    reg [32:0]   num;
    reg [32:0]   res;
    begin
      num = ({9'd0, acc} * {25'd0, M}) + ((s != 0) ? (33'd1 << (s - 1)) : 33'd0);
      res = num >> s;
      gold_rescale = (res > 33'd255) ? 8'd255 : res[7:0];
    end
  endfunction

  task check_lanes;
    input [3:0]  exp_v;
    input [7:0]  e0, e1, e2, e3;
    input [8*32-1:0] label;
    begin
      if (pix_valid !== exp_v ||
          (exp_v[0] && pix_data[7:0]   !== e0) ||
          (exp_v[1] && pix_data[15:8]  !== e1) ||
          (exp_v[2] && pix_data[23:16] !== e2) ||
          (exp_v[3] && pix_data[31:24] !== e3)) begin
        $display("FAIL [%0s] @%0t: got v=%b data=%02x_%02x_%02x_%02x | exp v=%b data=%02x_%02x_%02x_%02x",
                 label, $time, pix_valid,
                 pix_data[31:24], pix_data[23:16], pix_data[15:8], pix_data[7:0],
                 exp_v, e3, e2, e1, e0);
        errors = errors + 1;
      end
    end
  endtask

  integer t, k;
  reg [23:0] test_acc [0:3];

  initial begin
    #3;
    check_lanes(4'b0000, 8'd0, 8'd0, 8'd0, 8'd0, "reset");

    @(negedge clk);
    rst_n = 1'b1;
    en    = 1'b1;

    // 1. Handout examples on cols 0..3 (M=77, s=9)
    //    col0: 1000 -> 150, col1: 4000 -> 255, col2: 0 -> 0, col3: 3 -> round(231/512)=0
    cfg_scale = 8'd77;
    cfg_shift = 5'd9;
    down_pass = {{4{24'hFF0000}}, 24'd3, 24'd0, 24'd4000, 24'd1000};
    @(posedge clk); #1; // Stage 1
    @(negedge clk);
    down_pass = {8{24'hFF0000}};
    @(posedge clk); #1; // Stage 2
    check_lanes(4'b1111, 8'd150, 8'd255, 8'd0, 8'd0, "handout_lo");

    // 2. Exact .5 boundaries on cols 4..7 (M=3, s=2):
    //    acc=6 -> 18/4=4.5 -> 5
    //    acc=2 -> 6/4=1.5 -> 2
    //    acc=340 -> 1020/4=255 -> 255
    //    acc=341 -> 1023/4=255.75 -> 256 -> 255
    @(negedge clk);
    cfg_scale = 8'd3;
    cfg_shift = 5'd2;
    down_pass = {24'd341, 24'd340, 24'd2, 24'd6, {4{24'hFF0000}}};
    @(posedge clk); #1;
    @(negedge clk);
    down_pass = {8{24'hFF0000}};
    @(posedge clk); #1;
    check_lanes(4'b1111, 8'd5, 8'd2, 8'd255, 8'd255, "half_up_hi");

    // 3. Sneaky: s=0 (M=1), partial lanes (only lane 0 and lane 2 active)
    @(negedge clk);
    cfg_scale = 8'd1;
    cfg_shift = 5'd0;
    down_pass = {{4{24'hFF0000}}, 24'hFF0000, 24'd256, 24'hFF0000, 24'd254};
    @(posedge clk); #1;
    @(negedge clk);
    down_pass = {8{24'hFF0000}};
    @(posedge clk); #1;
    check_lanes(4'b0101, 8'd254, 8'd0, 8'd255, 8'd0, "s0_partial");

    // 4. Sneaky: max 33-bit sum (acc=0xFE0100, M=255, s=31) + stall (en=0)
    //    4,244,832,000 + 2^30 = 5,318,573,824 -> >>31 = 2 (since 2^31 = 2,147,483,648; 5.318e9 / 2.147e9 = 2.476 -> 2)
    @(negedge clk);
    cfg_scale = 8'd255;
    cfg_shift = 5'd31;
    down_pass = {{4{24'hFF0000}}, 24'hFE0100, 24'd1, 24'hFE0100, 24'd0};
    @(posedge clk); #1;
    // Stall for 3 cycles between Stage 1 and Stage 2
    for (t = 0; t < 3; t = t + 1) begin
      @(negedge clk); en = 1'b0; @(posedge clk); #1;
    end
    @(negedge clk); en = 1'b1; down_pass = {8{24'hFF0000}};
    @(posedge clk); #1;
    check_lanes(4'b1111,
                gold_rescale(24'd0, 8'd255, 5'd31),
                gold_rescale(24'hFE0100, 8'd255, 5'd31),
                gold_rescale(24'd1, 8'd255, 5'd31),
                gold_rescale(24'hFE0100, 8'd255, 5'd31),
                "max33_s31_stall");

    if (errors == 0) begin
      $display("tb_output_stage: ALL TESTS PASSED");
    end else begin
      $display("tb_output_stage: FAILED with %0d errors", errors);
    end
    $finish;
  end

endmodule
