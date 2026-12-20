// Top-level 8x8 output-stationary systolic array.
//
// Instantiates 64 identical processing elements (PEs), arranged in 8 rows
// and 8 columns. Each PE performs its computation and passes data to its
// neighboring PEs through horizontal and vertical connections.
//
// Data movement:
//
//   - Horizontal (input pixels):
//     8-bit pixels enter from the left side at column 0 and move one PE
//     to the right every cycle.
//
//   - Vertical (partial sums):
//     A 24-bit bus enters from the top at row 0 and moves one PE down
//     every cycle. The bottom row (row 7) provides the final accumulated
//     sums through bus_out.
//
//   - Right edge:
//     The x_out signals from column 7 (x_d[r][8]) are not connected because
//     there are no PEs beyond the rightmost column to receive them.
//     No output port is needed for these signals, allowing synthesis to
//     remove the unused x_out registers in the last column.

module systolic_array (
  input         clk,
  input         rst_n,
  input         pipe_en,         // global array pipeline enable

  input  [63:0]  x_in,           // 8 bits per row: x_in[8*r +: 8]
  input  [191:0] bus_in,         // 24 bits per col: bus_in[24*c +: 24]

  output [191:0] bus_out         // 24 bits per col from row 7: bus_out[24*c +: 24]
);

  wire [7:0]  x_d [0:7][0:8];
  wire [23:0] bus_d [0:8][0:7];

  genvar r, c;
  generate
    for (r = 0; r < 8; r = r + 1) begin : gen_left_edge
      assign x_d[r][0] = x_in[8*r +: 8];
    end

    for (c = 0; c < 8; c = c + 1) begin : gen_tb_edge
      assign bus_d[0][c]         = bus_in[24*c +: 24];
      assign bus_out[24*c +: 24] = bus_d[8][c];
    end

    for (r = 0; r < 8; r = r + 1) begin : gen_row
      // One shared depth-1 ICG per row for x_out/bus_out/director (replaces 64 duplicate PE ICGs
      // gated by the same global pipe_en, collapsing 64 CTS clock roots -> 8)
      wire row_reg_clk;
      clk_gate u_row_cg (.clk(clk), .en(pipe_en), .gclk(row_reg_clk));

      for (c = 0; c < 8; c = c + 1) begin : gen_col
        pe #(.EXT_REG_CLK(1)) u_pe (
          .clk        (clk),
          .rst_n      (rst_n),
          .pipe_en    (pipe_en),
          .reg_clk_in (row_reg_clk),
          .x_in       (x_d[r][c]),
          .bus_in     (bus_d[r][c]),
          .x_out      (x_d[r][c+1]),
          .bus_out    (bus_d[r+1][c])
        );
      end
    end
  endgenerate

endmodule

