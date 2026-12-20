// Adds a small delay to the top-level input signals to fix hold violations.
//
// During synthesis, each input bit passes through two
// sky130_fd_sc_hd__dlygate4sd3_1 delay cells. In RTL simulation, the module
// behaves like a normal wire since the actual delay is only needed in the
// physical implementation.
//
// Why this is needed:
// With CLOCK_PERIOD = 15 ns, the default SDC assigns only 3.0 ns of input
// delay (0.2 x 15 ns). However, at the slow corner, the clock takes more than
// 4.4 ns to reach the first registers due to the clk-pin wire and clock tree.
//
// This creates hold violations on input-to-register paths, reaching up to
// 0.87 ns at the ss corners after detailed routing.
//
// The resizer does not catch these violations early enough because its
// global-route estimate of the clock-pin wire is too optimistic. Increasing
// the global hold margin to cover the issue would also introduce thousands
// of unnecessary buffers on internal paths.
//
// Instead, two delay cells are added only to the input paths. They provide
// approximately:
//   - 2.0 ns delay at ss
//   - 1.0 ns delay at tt
//   - 0.7 ns delay at ff
//
// This affects only around 60 input paths, which have enough setup slack at
// the typical corner to handle the added delay.
//
// Yosys keeps these cells because they are explicitly instantiated. The
// RSZ_DONT_TOUCH_RX = ".*u_hold_dly.*" setting in config/config*.json also
// prevents OpenROAD from removing or resizing them.

module hold_delay #(
  parameter W = 1,       // Number of bits
  parameter STAGES = 4   // Number of dlygate4sd3_1 cells in series per bit (1..4)
) (
  input  [W-1:0] a,  // From the input port
  output [W-1:0] y   // To the design, delayed
);

`ifdef SYNTHESIS
  genvar i, s;
  generate
    for (i = 0; i < W; i = i + 1) begin : g_bit
      wire [STAGES:0] chain;
      assign chain[0] = a[i];
      for (s = 0; s < STAGES; s = s + 1) begin : g_st
        sky130_fd_sc_hd__dlygate4sd3_1 u_d (.A(chain[s]), .X(chain[s+1]));
      end
      assign y[i] = chain[STAGES];
    end
  endgenerate
`else
  assign y = a;
`endif

endmodule
