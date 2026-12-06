// row_feeder.v - 8-Row Image Pixel Feeders (Verilog-2005)
//
// 8 row lanes (R0..R7), each with a 4-byte staging/shift register:
//   - Accepts up to 2 simultaneous word loads per cycle (from image_sram Port A & Port B).
//   - Supports ld_skip (0..3) via explicit 4-way mux (in normal tile mode C0 is a multiple of 8
//     so skip is always 0, kept here because it is in simulator.html).
//   - No stall support by design (Option B: controller ensures output SRAM half is free
//     before starting a block's passes, so passes never stall mid-flight).
//   - Shifts 1 pixel/cycle (LSB first) onto x_out[8*r +: 8] when shift_en[r] is high.

module row_feeder (
  input         clk,    // Clock, rising edge
  input         rst_n,  // Asynchronous active-low reset (lanes cleared to 0)

  // Load port 0 (from image_sram Port A)
  input         ld0_en,    // Load ld0_data into lane ld0_row this cycle
  input  [2:0]  ld0_row,   // Lane (PE row 0..7) loaded from port A
  input  [31:0] ld0_data,  // Word read by image_sram port A
  input  [1:0]  ld0_skip,  // Leading bytes to drop (0..3); 0 in tile mode

  // Load port 1 (from image_sram Port B)
  input         ld1_en,    // Load ld1_data into lane ld1_row this cycle (ld0 wins on the same lane)
  input  [2:0]  ld1_row,   // Lane (PE row 0..7) loaded from port B
  input  [31:0] ld1_data,  // Word read by image_sram port B
  input  [1:0]  ld1_skip,  // Leading bytes to drop (0..3); 0 in tile mode

  input  [7:0]  shift_en,  // Per lane: move to the next pixel (a load on the same lane wins)
  output [63:0] x_out      // Pixel of each lane to the array: x_out[8r +: 8] = byte 0 of lane r
);

  reg [31:0] lane_reg [0:7];  // Lane r staging word; byte 0 is the pixel on x_out

  function [31:0] shift_skip;
    input [31:0] data;  // Word to load
    input [1:0]  skip;  // Leading bytes to drop
    begin
      case (skip)
        2'd0: shift_skip = data;
        2'd1: shift_skip = {8'd0,  data[31:8]};
        2'd2: shift_skip = {16'd0, data[31:16]};
        2'd3: shift_skip = {24'd0, data[31:24]};
      endcase
    end
  endfunction

  genvar g;  // Lane index for the x_out assigns
  generate
    for (g = 0; g < 8; g = g + 1) begin : gen_xout
      assign x_out[8*g +: 8] = lane_reg[g][7:0];
    end
  endgenerate

  integer r;  // Lane loop index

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
