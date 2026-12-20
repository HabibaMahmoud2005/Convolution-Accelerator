// Feeds image pixels to the 8 rows of the systolic array.
//
// The module contains 8 independent row lanes (R0..R7). Each lane has a
// 4-byte staging register that holds the pixels before sending them to the
// corresponding processing elements. Together, the 8 registers use 256 FFs.
//
// Each lane supports the following operations:
//
//   - Word Loading:
//     Accepts up to two word loads in the same cycle, using the two read ports
//     of image_sram (Port A and Port B).
//
//   - Skip Handling:
//     Supports ld_skip values from 0 to 3 using a 4-way mux to select the
//     correct starting byte when loading a word.
//
//   - Pixel Shifting:
//     Shifts one pixel per cycle, with the least significant byte coming out
//     first on x_out[8*r +: 8], whenever shift_en[r] is asserted.
//
// Power optimization (#4):
//   Each lane's 32-bit register has its own depth-1 Integrated Clock Gating
//   (ICG) cell. Its clock is enabled only when that lane needs to load or
//   shift pixels.
//
//   This prevents unnecessary clock switching while a lane is inactive,
//   including during load/flush gaps and when its row is not being used.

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

  wire [31:0] ld0_shifted = shift_skip(ld0_data, ld0_skip);
  wire [31:0] ld1_shifted = shift_skip(ld1_data, ld1_skip);

  genvar g;
  generate
    for (g = 0; g < 8; g = g + 1) begin : gen_lane
      wire       hit0    = ld0_en && (ld0_row == g[2:0]);
      wire       hit1    = ld1_en && (ld1_row == g[2:0]);
      wire       lane_en = hit0 || hit1 || shift_en[g];
      wire       lane_clk;
      reg [31:0] lane_reg;

      clk_gate u_lane_cg (.clk(clk), .en(lane_en), .gclk(lane_clk));

      always @(posedge lane_clk or negedge rst_n) begin
        if (!rst_n) begin
          lane_reg <= 32'd0;
        end else if (hit0) begin
          lane_reg <= ld0_shifted;
        end else if (hit1) begin
          lane_reg <= ld1_shifted;
        end else begin
          lane_reg <= {8'd0, lane_reg[31:8]};
        end
      end

      assign x_out[8*g +: 8] = lane_reg[7:0];
    end
  endgenerate

endmodule
