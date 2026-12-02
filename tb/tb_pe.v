// tb_pe.v - Unit testbench for lean pe.v (24-bit vertical bus + 4-bit Director)
`timescale 1ns/1ps

module tb_pe;
  reg         clk = 1'b0;
  reg         rst_n = 1'b0;
  reg         en = 1'b0;
  reg  [7:0]  x_in = 8'd0;
  reg  [23:0] w_in = 24'hFF0000;

  wire [7:0]  x_out;
  wire [23:0] down_pass;

  pe dut (
    .clk(clk),
    .rst_n(rst_n),
    .en(en),
    .x_in(x_in),
    .w_in(w_in),
    .x_out(x_out),
    .down_pass(down_pass)
  );

  always #5 clk = ~clk;

  function [23:0] kpkt;
    input       valid;
    input       end_bit;
    input [3:0] cnt;
    input [7:0] val;
    begin
      kpkt = {8'hFF, valid, end_bit, cnt, 2'b00, val};
    end
  endfunction

  integer errors = 0;

  task check_vals;
    input [23:0] exp_down;
    input [7:0]  exp_xout;
    input [8*32-1:0] label;
    begin
      if (down_pass !== exp_down || x_out !== exp_xout) begin
        $display("FAIL [%0s] @%0t: got down_pass=%h x_out=%0d | exp down_pass=%h x_out=%0d",
                 label, $time, down_pass, x_out, exp_down, exp_xout);
        errors = errors + 1;
      end
    end
  endtask

  integer i;

  initial begin
    // 1. Reset check
    #3;
    check_vals(24'hFF0000, 8'd0, "reset");

    @(negedge clk);
    rst_n = 1'b1;
    en    = 1'b1;

    // 2. 2x2 MAC sequence: 1*1 + 2*2 + 4*0 + 1*1 = 6
    x_in = 8'd1; w_in = kpkt(1'b1, 1'b0, 4'd0, 8'd1); @(posedge clk); #1;
    check_vals(kpkt(1'b1, 1'b0, 4'd0, 8'd1), 8'd1, "mac1");

    @(negedge clk);
    x_in = 8'd2; w_in = kpkt(1'b1, 1'b0, 4'd0, 8'd2); @(posedge clk); #1;
    check_vals(kpkt(1'b1, 1'b0, 4'd0, 8'd2), 8'd2, "mac2");

    @(negedge clk);
    x_in = 8'd4; w_in = kpkt(1'b1, 1'b0, 4'd0, 8'd0); @(posedge clk); #1;
    check_vals(kpkt(1'b1, 1'b0, 4'd0, 8'd0), 8'd4, "mac3");

    // 4th MAC: end=1, counter=7 -> director loads 7, down_pass increments counter to 8
    @(negedge clk);
    x_in = 8'd1; w_in = kpkt(1'b1, 1'b1, 4'd7, 8'd1); @(posedge clk); #1;
    check_vals(kpkt(1'b1, 1'b1, 4'd8, 8'd1), 8'd1, "mac4_end");

    // 3. Director counts 7 -> 8 -> ... -> 15 (invalid kernel bubbles)
    for (i = 8; i <= 15; i = i + 1) begin
      @(negedge clk);
      x_in = 8'd0;
      w_in = kpkt(1'b0, 1'b0, 4'd0, 8'd0);
      @(posedge clk); #1;
      check_vals(kpkt(1'b0, 1'b0, 4'd0, 8'd0), 8'd0, "dir_count");
    end

    // 4. Next rising edge: director was 15 -> drives acc (6) onto down_pass
    @(negedge clk);
    w_in = kpkt(1'b0, 1'b0, 4'd0, 8'd99);
    @(posedge clk); #1;
    check_vals(24'd6, 8'd0, "drain_fire");

    // 5. Output packet from above (24'h123456) passes straight through
    @(negedge clk);
    w_in = 24'h123456;
    @(posedge clk); #1;
    check_vals(24'h123456, 8'd0, "pass_output");

    // 6. Sneaky: output packet with [15:14]=2'b11 (24'hFEC005) must NOT trigger kernel/director
    @(negedge clk);
    x_in = 8'd10; w_in = 24'hFEC005;
    @(posedge clk); #1;
    check_vals(24'hFEC005, 8'd10, "sneaky_out_bits15_14");

    // 7. Sneaky: kernel packet with valid=0, end=1 must NOT load director or increment counter
    @(negedge clk);
    x_in = 8'd10; w_in = kpkt(1'b0, 1'b1, 4'd5, 8'd99);
    @(posedge clk); #1;
    check_vals(kpkt(1'b0, 1'b1, 4'd5, 8'd99), 8'd10, "sneaky_invalid_end");

    // 8. Sneaky: stall (en=0) at dir=15, then simultaneous drain_now + new MAC (5*6=30)
    @(negedge clk);
    x_in = 8'd3; w_in = kpkt(1'b1, 1'b1, 4'd14, 8'd4); // acc=12, dir=14
    @(posedge clk); #1;
    check_vals(kpkt(1'b1, 1'b1, 4'd15, 8'd4), 8'd3, "dir14_load");

    @(negedge clk);
    x_in = 8'd0; w_in = kpkt(1'b0, 1'b0, 4'd0, 8'd0); // dir=15
    @(posedge clk); #1;
    check_vals(kpkt(1'b0, 1'b0, 4'd0, 8'd0), 8'd0, "dir15_ready");

    @(negedge clk);
    en = 1'b0; x_in = 8'd9; w_in = kpkt(1'b1, 1'b0, 4'd0, 8'd9); // stall
    @(posedge clk); #1;
    check_vals(kpkt(1'b0, 1'b0, 4'd0, 8'd0), 8'd0, "stall_at_dir15");

    @(negedge clk);
    en = 1'b1; x_in = 8'd5; w_in = kpkt(1'b0, 1'b0, 4'd0, 8'd6); // drain 12, acc clears to 0
    @(posedge clk); #1;
    check_vals(24'd12, 8'd5, "drain_clears_acc");

    // Verify acc=0 by draining it with end=1, cnt=15
    @(negedge clk);
    x_in = 8'd0; w_in = kpkt(1'b1, 1'b1, 4'd15, 8'd0);
    @(posedge clk); #1;
    @(negedge clk);
    w_in = kpkt(1'b0, 1'b0, 4'd0, 8'd0);
    @(posedge clk); #1;
    check_vals(24'd0, 8'd0, "verify_acc_cleared");

    if (errors == 0) begin
      $display("tb_pe: ALL TESTS PASSED");
    end else begin
      $display("tb_pe: FAILED with %0d errors", errors);
    end
    $finish;
  end

endmodule
