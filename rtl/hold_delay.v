// hold_delay.v - Hold-fix delay on top-level input ports (Verilog-2005)
//
// Every bit passes through two sky130_fd_sc_hd__dlygate4sd3_1 delay cells during synthesis
// (Yosys/LibreLane define SYNTHESIS); in RTL simulation it is a plain wire.
//
// Why: at CLOCK_PERIOD = 15 ns the default SDC gives the inputs only 0.2 x 15 = 3.0 ns of input
// delay, while the clock reaches the first registers 4.4+ ns after the clk pin at the slow
// corner (long clk-pin wire plus the clock tree). Hold on the input-port -> first-register
// paths then fails by up to 0.87 ns at the ss corners after detailed routing. The resizer cannot
// see this before routing (its global-route estimate of the clk-pin wire is too optimistic),
// and a global hold margin large enough to cover it would add thousands of buffers to internal
// paths. Two delay cells per input add ~2.0 ns (ss) / ~1.0 ns (tt) / ~0.7 ns (ff) only on these
// ~60 input paths, which have plenty of setup slack at the typical corner.
//
// The cells are kept by Yosys (instantiated cells) and protected from OpenROAD's
// remove_buffers / resizing by RSZ_DONT_TOUCH_RX = ".*u_hold_dly.*" in config/config*.json.

module hold_delay #(
  parameter W = 1  // Number of bits
) (
  input  [W-1:0] a,  // From the input port
  output [W-1:0] y   // To the design, delayed
);

`ifdef SYNTHESIS
  genvar i;
  generate
    for (i = 0; i < W; i = i + 1) begin : g_bit
      wire mid0, mid1, mid2;  // Four delay cells keep ss input hold safe down to CLK=10 ns
      sky130_fd_sc_hd__dlygate4sd3_1 u_d0 (.A(a[i]), .X(mid0));
      sky130_fd_sc_hd__dlygate4sd3_1 u_d1 (.A(mid0), .X(mid1));
      sky130_fd_sc_hd__dlygate4sd3_1 u_d2 (.A(mid1), .X(mid2));
      sky130_fd_sc_hd__dlygate4sd3_1 u_d3 (.A(mid2), .X(y[i]));
    end
  endgenerate
`else
  assign y = a;
`endif

endmodule
