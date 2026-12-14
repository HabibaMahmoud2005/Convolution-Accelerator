// tb_scaler.v - self-checking unit test of the 2-stage scaler (Verilog-2005)
// Expect: s1_scaled / shifter_en appear exactly 2 cycles after acc_in / en, with
// s1_scaled = acc*M + bias, bias = (s==0) ? 0 : 2^(s-1) (computed once, like the controller).
`timescale 1ns/1ps
module tb_scaler;
  reg         clk = 0, rst_n = 0, en = 0;
  reg  [7:0]  cfg_scale = 0;
  reg  [4:0]  cfg_shift = 0;
  reg  [30:0] cfg_bias  = 0;
  reg  [23:0] acc_in    = 0;
  wire        shifter_en;
  wire [32:0] s1_scaled;

  scaler dut (.clk(clk), .rst_n(rst_n), .en(en), .cfg_scale(cfg_scale),
              .cfg_bias(cfg_bias), .acc_in(acc_in),
              .shifter_en(shifter_en), .s1_scaled(s1_scaled));

  always #5 clk = ~clk;

  // reference pipeline: expected value / enable delayed by 2 cycles
  reg [32:0] exp1, exp2;   reg en1, en2;
  integer errs = 0, n = 0, job, i;

  always @(posedge clk) begin
    en1 <= en;   en2 <= en1;
    if (en)  exp1 <= acc_in * cfg_scale + cfg_bias;
    if (en1) exp2 <= exp1;
  end

  always @(negedge clk) if (rst_n) begin
    if (shifter_en !== en2) begin errs = errs + 1; $display("ERR shifter_en %b exp %b @%0t", shifter_en, en2, $time); end
    if (en2 && s1_scaled !== exp2) begin
      errs = errs + 1; $display("ERR s1_scaled %0d exp %0d @%0t", s1_scaled, exp2, $time);
    end
    if (en2) n = n + 1;
  end

  initial begin
    en1 = 0; en2 = 0; exp1 = 0; exp2 = 0;
    #22 rst_n = 1;
    for (job = 0; job < 200; job = job + 1) begin
      @(negedge clk);
      cfg_scale = (job < 2) ? 8'd255 : ($random % 255) + 1;
      cfg_shift = (job == 0) ? 5'd0 : (job == 1) ? 5'd31 : $random;
      cfg_bias  = (cfg_shift == 5'd0) ? 31'd0 : (31'd1 << (cfg_shift - 5'd1));  // once per job
      for (i = 0; i < 16; i = i + 1) begin         // 16 back-to-back enabled cycles
        @(negedge clk); en = 1; acc_in = (job == 0) ? 24'hFFFFFF : $random;
      end
      @(negedge clk); en = 0; acc_in = $random;    // junk while disabled
      cfg_scale = $random; cfg_shift = $random;     // config may change after the job starts
      repeat (5) @(negedge clk);
    end
    repeat (4) @(negedge clk);
    $display("[tb_scaler] %0d results checked, %0d errors -> %0s", n, errs, errs ? "FAIL" : "PASS");
    $finish;
  end
endmodule