// mux_director.v - 8-to-4 Combinational Multiplexer + 5-bit Director (Verilog-2005)
//
// Director (5-bit):
//   - Idle at 5'b00000.
//   - When end_of_kernel pulses, loads 5'b01001 (9) and counts up 1 per cycle:
//     01001..01111 (7 cycles) -> 10000..10111 (8 cycles, cols 0..3)
//     -> 11000..11111 (8 cycles, cols 4..7) -> wraps to 00000 and stops.
//   - director[4]   = scaler_en (active for 16 cycles).
//   - director[3]   = 0 selects cols 0..3, 1 selects cols 4..7 (combinational).
//   - shifter_en    = scaler_en delayed by 1 cycle.

module mux_director (
  input          clk,
  input          rst_n,
  input  [191:0] down_pass,     // 8x 24-bit vertical buses from systolic_array

  output         scaler_en,
  output [95:0]  mux_out     // 4x 24-bit selected lanes: mux_out[24*k +: 24]
);

  wire end_of_kernel = (down_pass[191:184] == 8'b11111111) && down_pass[183] && down_pass[182];
  reg [4:0] director_reg;

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      director_reg   <= 5'b00000;
    end else begin
      if (end_of_kernel && director_reg == 5'b00000) begin
        director_reg <= down_pass[181:178];
      end else if (director_reg != 5'b00000) begin
        director_reg <= director_reg + 5'd1; // wraps 5'b11111 -> 5'b00000 and stops
      end
    end
  end

  assign scaler_en = director_reg[4];

  // Combinational 8-to-4 selection: 0 cycles of extra latency
  // down_pass[23:0] is column 8 (LSB), so cols 1..4 are [191:96] and cols 5..8 are [95:0]
  assign mux_out = director_reg[3] ? down_pass[95:0] : down_pass[191:96];

endmodule


// 11111111 valid end (counter 4 bits) (2 unused) value