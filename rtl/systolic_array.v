// systolic_array.v - 8x8 Output-Stationary Systolic Array (Verilog-2005)
//
// Instantiates 8x8 = 64 identical `pe` cells.
// - Horizontal: pixels (8-bit) enter left edge (col 0), 1 hop/cycle right.
// - Vertical:   24-bit bus enters top edge (row 0), 1 hop/cycle down;
//               bottom edge (row 7) outputs drained 24-bit sums on down_pass.

module systolic_array (
  input         clk,
  input         rst_n,
  input         en,             // global array pipeline enable

  input  [63:0]  x_in,          // 8 bits per row: x_in[8*r +: 8]
  input  [191:0] w_in,          // 24 bits per col: w_in[24*c +: 24]

  output [191:0] down_pass      // 24 bits per col from row 7: down_pass[24*c +: 24]
);

  wire [7:0]  x_d [0:7][0:8];
  wire [23:0] w_d [0:8][0:7];

  genvar r, c;
  generate
    for (r = 0; r < 8; r = r + 1) begin : gen_left_edge
      assign x_d[r][0] = x_in[8*r +: 8];
    end

    for (c = 0; c < 8; c = c + 1) begin : gen_tb_edge
      assign w_d[0][c]             = w_in[24*c +: 24];
      assign down_pass[24*c +: 24] = w_d[8][c];
    end

    for (r = 0; r < 8; r = r + 1) begin : gen_row
      for (c = 0; c < 8; c = c + 1) begin : gen_col
        pe u_pe (
          .clk       (clk),
          .rst_n     (rst_n),
          .en        (en),
          .x_in      (x_d[r][c]),
          .w_in      (w_d[r][c]),
          .x_out     (x_d[r][c+1]),
          .down_pass (w_d[r+1][c])
        );
      end
    end
  endgenerate

endmodule

// we don't need the output for the right edge and this is true but is it right to don't make it 
