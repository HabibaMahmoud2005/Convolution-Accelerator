// Wrapper for the image SRAM, combining two 2 KB memory macros into one
// 4 KB memory.
//
// The memory is divided into two units, with each unit storing 32 rows:
//
//   - Unit 0 (wr_unit/rd_unit == 0): Stores rows 0..31.
//   - Unit 1 (wr_unit/rd_unit == 1): Stores rows 32..63.
//
// Each unit contains 32 rows with 16 words per row, giving 512 words
// (2 KB) per unit.
//
// Address format:
//   {row[4:0], word_in_row[3:0]}  // 9-bit address
//
// Each SRAM macro has two ports:
//   - Port 0 handles writes when wr_en is asserted. Otherwise, it can be
//     used for read port A when rd0_en is high.
//   - Port 1 is dedicated to read port B and works independently of writes.
//
// The SRAM read data is available one cycle after the read request.
// Registered unit-select signals are used to select the correct macro output
// and route it to rd0_data or rd1_data.

module image_sram (
  input         clk,    // Clock for both macros and ports
  input         rst_n,  // Asynchronous active-low reset (unit-select registers)

  // Write port (shares Port 0; takes priority over rd0_en)
  input         wr_en,    // Write on port 0 (has priority over read port A)
  input         wr_unit,  // Macro to write = row[5]
  input  [8:0]  wr_addr,  // Write address {row[4:0], word[3:0]}
  input  [31:0] wr_data,  // Word to write
  input  [3:0]  wr_mask,  // Byte write enables (tie to 4'hF)

  // Read port A (Port 0 when !wr_en)
  input         rd0_en,    // Read port A request (dropped while wr_en is 1)
  input         rd0_unit,  // Macro for read A = row[5]
  input  [8:0]  rd0_addr,  // Read A address {row[4:0], word[3:0]}
  output [31:0] rd0_data,  // Read A data, valid only in the cycle after rd0_en

  // Read port B (Port 1)
  input         rd1_en,    // Read port B request (port 1, never blocked)
  input         rd1_unit,  // Macro for read B = row[5]
  input  [8:0]  rd1_addr,  // Read B address {row[4:0], word[3:0]}
  output [31:0] rd1_data   // Read B data, valid only in the cycle after rd1_en
);

`ifdef OVERLAPPED
  wire wr_u0 = wr_en && !wr_unit;  // The write goes to macro 0 (rows 0..31)
  wire wr_u1 = wr_en &&  wr_unit;  // The write goes to macro 1 (rows 32..63)

  // Port 0 write only blocks Port A read on the SAME macro; the other macro can read concurrently.
  wire rd0_u0 = !wr_u0 && rd0_en && !rd0_unit;  // Read A uses port 0 of macro 0
  wire rd0_u1 = !wr_u1 && rd0_en &&  rd0_unit;  // Read A uses port 0 of macro 1

  // Port 1 is a separate read-only port: a write on Port 0 does not block it.
  wire rd1_u0 = rd1_en && !rd1_unit;  // Read B uses port 1 of macro 0
  wire rd1_u1 = rd1_en &&  rd1_unit;  // Read B uses port 1 of macro 1

  wire [31:0] u0_dout0;  // Macro 0, port 0 read data
  wire [31:0] u0_dout1;  // Macro 0, port 1 read data
  wire [31:0] u1_dout0;  // Macro 1, port 0 read data
  wire [31:0] u1_dout1;  // Macro 1, port 1 read data

  reg rd0_unit_q;  // Macro of the read A in flight: picks rd0_data next cycle
  reg rd1_unit_q;  // Macro of the read B in flight: picks rd1_data next cycle

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rd0_unit_q <= 1'b0;
      rd1_unit_q <= 1'b0;
    end else begin
      // Track the unit whenever a Port A read really happens on either macro.
      if (rd0_u0 || rd0_u1) rd0_unit_q <= rd0_unit;
      if (rd1_en) rd1_unit_q <= rd1_unit;
    end
  end

  assign rd0_data = rd0_unit_q ? u1_dout0 : u0_dout0;
  assign rd1_data = rd1_unit_q ? u1_dout1 : u0_dout1;

  wire u0_p0_en = wr_u0 || rd0_u0;
  wire u1_p0_en = wr_u1 || rd0_u1;
  wire u0_clk0, u0_clk1, u1_clk0, u1_clk1;

  clk_gate u_u0_cg0 (.clk(clk), .en(u0_p0_en), .gclk(u0_clk0));
  clk_gate u_u0_cg1 (.clk(clk), .en(rd1_u0),   .gclk(u0_clk1));
  clk_gate u_u1_cg0 (.clk(clk), .en(u1_p0_en), .gclk(u1_clk0));
  clk_gate u_u1_cg1 (.clk(clk), .en(rd1_u1),   .gclk(u1_clk1));

  sky130_sram_2kbyte_1rw1r_32x512_8 u_sram0 (
    .clk0   (u0_clk0),
    .csb0   (!u0_p0_en),
    .web0   (!wr_u0),
    .wmask0 (wr_mask),
    .addr0  (wr_u0 ? wr_addr : rd0_addr),
    .din0   (wr_data),
    .dout0  (u0_dout0),

    .clk1   (u0_clk1),
    .csb1   (!rd1_u0),
    .addr1  (rd1_addr),
    .dout1  (u0_dout1)
  );

  sky130_sram_2kbyte_1rw1r_32x512_8 u_sram1 (
    .clk0   (u1_clk0),
    .csb0   (!u1_p0_en),
    .web0   (!wr_u1),
    .wmask0 (wr_mask),
    .addr0  (wr_u1 ? wr_addr : rd0_addr),
    .din0   (wr_data),
    .dout0  (u1_dout0),

    .clk1   (u1_clk1),
    .csb1   (!rd1_u1),
    .addr1  (rd1_addr),
    .dout1  (u1_dout1)
  );

`else
  // Base build: 32-row ring buffer (row slot = row % 32) in ONE 2 KB macro.
  // The unit inputs are ignored. The controller never lets a write and a read A meet:
  // the loader writes only while image_reader has no read pending (see controller img_allow).
  wire p0_en = wr_en || rd0_en;
  wire clk0_g, clk1_g;

  clk_gate u_cg0 (.clk(clk), .en(p0_en),  .gclk(clk0_g));
  clk_gate u_cg1 (.clk(clk), .en(rd1_en), .gclk(clk1_g));

  sky130_sram_2kbyte_1rw1r_32x512_8 u_sram0 (
    .clk0   (clk0_g),
    .csb0   (!p0_en),
    .web0   (!wr_en),
    .wmask0 (wr_mask),
    .addr0  (wr_en ? wr_addr : rd0_addr),
    .din0   (wr_data),
    .dout0  (rd0_data),

    .clk1   (clk1_g),
    .csb1   (!rd1_en),
    .addr1  (rd1_addr),
    .dout1  (rd1_data)
  );
`endif

endmodule
