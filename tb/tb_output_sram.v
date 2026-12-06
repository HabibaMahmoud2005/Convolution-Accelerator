// tb_output_sram.v - Unit testbench for output_sram (uses the PDK SRAM Verilog model)
//
// Verifies:
//   T1  every word of the 16 x 16 memory: write (full byte enable), read back, byte order reversed
//   T2  partial byte enables: unused bytes are stored as 0, also over old data (no stale bytes)
//   T3  overwrite of one address returns the newest data
//   T4  both 8-row halves are independent: half 1 is written while half 0 is read, every cycle
//   T5  reads every cycle on consecutive addresses; rd_vld is 1 exactly one cycle after rd_en
//   Data is checked at the edge that ends the cycle after the request, like the real consumer.
`timescale 1ns/1ps

module tb_output_sram;
  reg         clk = 1'b0;
  reg         rst_n = 1'b0;

  reg         wr_en = 1'b0;
  reg  [3:0]  wr_row = 4'd0, wr_word = 4'd0;
  reg  [31:0] wr_pixels = 32'd0;
  reg  [3:0]  wr_byte_en = 4'hF;
  reg         rd_en = 1'b0;
  reg  [3:0]  rd_row = 4'd0, rd_word = 4'd0;
  wire [31:0] rd_data;
  wire        rd_vld;

  output_sram dut (
    .clk(clk), .rst_n(rst_n),
    .wr_en(wr_en), .wr_row(wr_row), .wr_word(wr_word),
    .wr_pixels(wr_pixels), .wr_byte_en(wr_byte_en),
    .rd_en(rd_en), .rd_row(rd_row), .rd_word(rd_word),
    .rd_data(rd_data), .rd_vld(rd_vld));

  always #5 clk = ~clk;

  // ---------------- golden model ----------------
  reg [31:0] gold [0:255];
  integer errors = 0, checks = 0;

  function [31:0] gword(input [31:0] pix, input [3:0] en);   // reversed bytes, padding = 0
    begin
      gword[7:0]   = en[0] ? pix[31:24] : 8'd0;
      gword[15:8]  = en[1] ? pix[23:16] : 8'd0;
      gword[23:16] = en[2] ? pix[15:8]  : 8'd0;
      gword[31:24] = en[3] ? pix[7:0]   : 8'd0;
    end
  endfunction

  // drives one write at a negedge; the write is latched at the next posedge
  task do_write(input [3:0] row, input [3:0] word, input [31:0] pix, input [3:0] en);
    begin
      wr_en = 1'b1; wr_row = row; wr_word = word; wr_pixels = pix; wr_byte_en = en;
      gold[{row, word}] = gword(pix, en);
    end
  endtask

  // drives one read request at a negedge; expected data is queued for the check below
  reg [31:0] exp_pend, exp_q;
  reg        req_pend, req_q;
  task do_read(input [3:0] row, input [3:0] word);
    begin
      rd_en = 1'b1; rd_row = row; rd_word = word;
      exp_pend = gold[{row, word}];
    end
  endtask

  // request at the edge E0, data visible during the next cycle, captured at E1
  always @(posedge clk) begin
    if (rst_n && rd_vld) begin
      checks = checks + 1;
      if (!req_q) begin
        errors = errors + 1;
        $display("[FAIL] rd_vld high without a request at %0t", $time);
      end else if (rd_data !== exp_q) begin
        errors = errors + 1;
        $display("[FAIL] %0t read %h expected %h", $time, rd_data, exp_q);
      end
    end else if (rst_n && !rd_vld && req_q) begin
      errors = errors + 1;
      $display("[FAIL] rd_vld low one cycle after a read at %0t", $time);
    end
    exp_q <= exp_pend;
    req_q <= rd_en;
  end

  task idle;                      // one cycle with no write and no read
    begin
      @(negedge clk);
      wr_en = 1'b0; rd_en = 1'b0;
    end
  endtask

  integer i, rw, wd, seed;
  reg [31:0] p;

  initial begin
    exp_pend = 32'd0; exp_q = 32'd0; req_q = 1'b0; seed = 7;
    for (i = 0; i < 256; i = i + 1) gold[i] = 32'd0;
    #3; @(negedge clk); rst_n = 1'b1;

    // T1: all 256 words, random pixels, full byte enable; then read back all
    for (rw = 0; rw < 16; rw = rw + 1)
      for (wd = 0; wd < 16; wd = wd + 1) begin
        @(negedge clk); do_write(rw[3:0], wd[3:0], $random(seed), 4'hF);
      end
    idle;
    for (rw = 0; rw < 16; rw = rw + 1)
      for (wd = 0; wd < 16; wd = wd + 1) begin
        @(negedge clk); wr_en = 1'b0; do_read(rw[3:0], wd[3:0]);
      end
    idle; idle; idle;
    // explicit byte-order check: lane 0 = 8'h44 (column 4), lane 3 = 8'h11 (column 1)
    @(negedge clk); wr_en = 1'b0; rd_en = 1'b0;
    @(negedge clk); do_write(4'd3, 4'd5, 32'h11223344, 4'hF);   // lane3=11 lane2=22 lane1=33 lane0=44
    idle;
    @(negedge clk); wr_en = 1'b0; do_read(4'd3, 4'd5);
    idle; idle;
    if (gold[8'h35] !== 32'h44332211) begin errors = errors + 1; $display("[FAIL] golden byte order"); end

    // T2: partial byte enables over old data (rows hold random data from T1)
    for (i = 0; i < 16; i = i + 1) begin
      @(negedge clk); do_write(4'd2, i[3:0], 32'hA1B2C3D4, i[3:0]);   // every enable pattern
    end
    idle;
    for (i = 0; i < 16; i = i + 1) begin
      @(negedge clk); wr_en = 1'b0; do_read(4'd2, i[3:0]);
    end
    idle; idle; idle;

    // T3: overwrite one address, newest wins
    @(negedge clk); do_write(4'd9, 4'd15, 32'hDEADBEEF, 4'hF);
    @(negedge clk); do_write(4'd9, 4'd15, 32'h01020304, 4'hF);
    idle;
    @(negedge clk); wr_en = 1'b0; do_read(4'd9, 4'd15);
    idle; idle;

    // T4: read half 0 (rows 0..7) every cycle while writing half 1 (rows 8..15) every cycle
    for (rw = 0; rw < 8; rw = rw + 1)
      for (wd = 0; wd < 16; wd = wd + 1) begin
        @(negedge clk);
        do_write(rw[3:0] + 4'd8, wd[3:0], $random(seed), 4'hF);
        do_read(rw[3:0], wd[3:0]);
      end
    idle; idle; idle;
    // then read half 1 back
    for (rw = 8; rw < 16; rw = rw + 1)
      for (wd = 0; wd < 16; wd = wd + 1) begin
        @(negedge clk); wr_en = 1'b0; do_read(rw[3:0], wd[3:0]);
      end
    idle; idle; idle;

    // T5: reads with gaps; rd_vld must follow rd_en
    for (i = 0; i < 40; i = i + 1) begin
      @(negedge clk); wr_en = 1'b0;
      if ($random(seed) & 1) do_read(($random(seed) & 15), ($random(seed) & 15));
      else rd_en = 1'b0;
    end
    idle; idle; idle;

    if (errors == 0) $display("ALL TESTS PASSED (%0d checks verified, 0 errors)", checks);
    else             $display("FAILED with %0d errors out of %0d checks", errors, checks);
    $finish;
  end

  initial begin #5000000; $display("[FAIL] timeout"); $finish; end
endmodule