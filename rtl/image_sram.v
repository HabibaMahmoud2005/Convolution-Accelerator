// image_sram.v - 4 KB Image SRAM Wrapper (Verilog-2005)
//
// Wraps two sky130_sram_2kbyte_1rw1r_32x512_8 macros (total 4 KB):
//   - Unit 0 (wr_unit/rd_unit == 0): rows 0..31  (32 rows x 16 words/row = 512 words)
//   - Unit 1 (wr_unit/rd_unit == 1): rows 32..63 (32 rows x 16 words/row = 512 words)
//   - Address format: {row[4:0], word_in_row[3:0]} (9 bits).
//   - Port 0 of each macro serves writes (wr_en) OR read port A (!wr_en && rd0_en).
//   - Port 1 of each macro serves read port B (rd1_en); it is independent of writes.
//   - Registered unit-select bits mux the 1-cycle-delayed macro dout onto rd0_data/rd1_data.

module image_sram (
  input         clk,
  input         rst_n,

  // Write port (shares Port 0; takes priority over rd0_en)
  input         wr_en,
  input         wr_unit,
  input  [8:0]  wr_addr,
  input  [31:0] wr_data,
  input  [3:0]  wr_mask,

  // Read port A (Port 0 when !wr_en)
  input         rd0_en,
  input         rd0_unit,
  input  [8:0]  rd0_addr,
  output [31:0] rd0_data,

  // Read port B (Port 1)
  input         rd1_en,
  input         rd1_unit,
  input  [8:0]  rd1_addr,
  output [31:0] rd1_data
);

  wire wr_u0 = wr_en && !wr_unit;
  wire wr_u1 = wr_en &&  wr_unit;

  wire rd0_u0 = !wr_en && rd0_en && !rd0_unit;
  wire rd0_u1 = !wr_en && rd0_en &&  rd0_unit;

  // Port 1 is a separate read-only port: a write on Port 0 does not block it.
  wire rd1_u0 = rd1_en && !rd1_unit;
  wire rd1_u1 = rd1_en &&  rd1_unit;

  wire [31:0] u0_dout0, u0_dout1;
  wire [31:0] u1_dout0, u1_dout1;

  reg rd0_unit_q;
  reg rd1_unit_q;

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rd0_unit_q <= 1'b0;
      rd1_unit_q <= 1'b0;
    end else begin
      // Track the unit only when the Port A read really happens (a write has priority).
      if (rd0_en && !wr_en) rd0_unit_q <= rd0_unit;
      if (rd1_en) rd1_unit_q <= rd1_unit;
    end
  end

  assign rd0_data = rd0_unit_q ? u1_dout0 : u0_dout0;
  assign rd1_data = rd1_unit_q ? u1_dout1 : u0_dout1;

  sky130_sram_2kbyte_1rw1r_32x512_8 u_sram0 (
    .clk0   (clk),
    .csb0   (!(wr_u0 || rd0_u0)),
    .web0   (!wr_u0),
    .wmask0 (wr_mask),
    .addr0  (wr_u0 ? wr_addr : rd0_addr),
    .din0   (wr_data),
    .dout0  (u0_dout0),

    .clk1   (clk),
    .csb1   (!rd1_u0),
    .addr1  (rd1_addr),
    .dout1  (u0_dout1)
  );

  sky130_sram_2kbyte_1rw1r_32x512_8 u_sram1 (
    .clk0   (clk),
    .csb0   (!(wr_u1 || rd0_u1)),
    .web0   (!wr_u1),
    .wmask0 (wr_mask),
    .addr0  (wr_u1 ? wr_addr : rd0_addr),
    .din0   (wr_data),
    .dout0  (u1_dout0),

    .clk1   (clk),
    .csb1   (!rd1_u1),
    .addr1  (rd1_addr),
    .dout1  (u1_dout1)
  );

endmodule
