// row_feeder_before_revise_4.v - 8-Row Image Pixel Feeders (Verilog-2005)
//
// 8 row lanes (R0..R7), each with a 4-byte staging/shift register:
//   - Accepts up to 2 simultaneous word loads per cycle (from image_sram Port A & Port B).
//   - Supports ld_skip (0..3) via explicit 4-way mux (in normal tile mode C0 is a multiple of 8
//     so skip is always 0, kept here because it is in simulator.html).
//   - No stall support by design (Option B: controller ensures output SRAM half is free
//     before starting a block's passes, so passes never stall mid-flight).
//   - Shifts 1 pixel/cycle (LSB first) onto x_out[8*r +: 8] when shift_en[r] is high.

module row_feeder (
  input         clk,
  input         rst_n,

  // Load port 0 (from image_sram Port A)
  input         ld0_en,
  input  [2:0]  ld0_row,
  input  [31:0] ld0_data,
  input  [1:0]  ld0_skip,       // leading bytes to skip (0..3)

  // Load port 1 (from image_sram Port B)
  input         ld1_en,
  input  [2:0]  ld1_row,
  input  [31:0] ld1_data,
  input  [1:0]  ld1_skip,

  input  [7:0]  shift_en,       // per-row advance (shifts right 8 bits if not loading)
  output [63:0] x_out           // 8x 8-bit pixels to systolic_array left edge
);

  reg [31:0] lane_reg [0:7];

  function [31:0] shift_skip;
    input [31:0] data;
    input [1:0]  skip;
    begin
      case (skip)
        2'd0: shift_skip = data;
        2'd1: shift_skip = {8'd0,  data[31:8]};
        2'd2: shift_skip = {16'd0, data[31:16]};
        2'd3: shift_skip = {24'd0, data[31:24]};
      endcase
    end
  endfunction

  genvar g;
  generate
    for (g = 0; g < 8; g = g + 1) begin : gen_xout
      assign x_out[8*g +: 8] = lane_reg[g][7:0];
    end
  endgenerate

  integer r;

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (r = 0; r < 8; r = r + 1) begin
        lane_reg[r] <= 32'd0;
      end
    end else begin
      for (r = 0; r < 8; r = r + 1) begin
        if (ld0_en && (ld0_row == r[2:0])) begin
          lane_reg[r] <= shift_skip(ld0_data, ld0_skip);
        end else if (ld1_en && (ld1_row == r[2:0])) begin
          lane_reg[r] <= shift_skip(ld1_data, ld1_skip);
        end else if (shift_en[r]) begin
          lane_reg[r] <= {8'd0, lane_reg[r][31:8]};
        end
      end
    end
  end

endmodule
