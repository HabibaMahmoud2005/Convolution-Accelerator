// Selects 4 out of the 8 systolic columns and controls when the scaler is active.
//
// The director uses a 5-bit counter to track the output sequence:
//
//   - Stays at 5'b00000 while the design is idle.
//
//   - When end_of_kernel is detected in down_pass[191:182] (column 1),
//     it loads the initial value from down_pass[181:178] (e.g. 01001)
//     and starts counting once per cycle.
//
//   - The counter follows this sequence:
//       01001..01111  // 7 cycles
//       10000..10111  // 8 cycles, selecting columns 1..4
//       11000..11111  // 8 cycles, selecting columns 5..8
//
//     After the last cycle, it wraps back to 00000 and stops.
//
// The director register also controls the scaler and multiplexer selection:
//
//   - director_reg[4] acts as scaler_en and stays active for 16 cycles.
//   - director_reg[3] selects which group of 4 columns is sent to the output:
//       0: Selects columns 1..4 from down_pass[191:96].
//       1: Selects columns 5..8 from down_pass[95:0].

module mux_director (
  input          clk,
  input          rst_n,
  input  [191:0] down_pass,   // 8x 24-bit vertical buses from systolic_array

  output         scaler_en,
  output [95:0]  mux_out      // 4x 24-bit selected lanes: mux_out[24*k +: 24]
);

  wire end_of_kernel = (down_pass[191:184] == 8'b11111111) && down_pass[183] && down_pass[182];
  reg  [4:0] director_reg;

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      director_reg <= 5'b00000;
    end else begin
      if (end_of_kernel && director_reg == 5'b00000) begin
        director_reg <= {1'b0, down_pass[181:178]};
      end else if (director_reg != 5'b00000) begin
        director_reg <= director_reg + 5'd1;  // wraps 5'b11111 -> 5'b00000 and stops
      end
    end
  end

  assign scaler_en = director_reg[4];

  // Combinational 8-to-4 selection: 0 cycles of extra latency
  // down_pass[23:0] is column 8 (LSB), so cols 1..4 are [191:96] and cols 5..8 are [95:0]
  assign mux_out = director_reg[3] ? down_pass[95:0] : down_pass[191:96];

endmodule