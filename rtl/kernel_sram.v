// Wrapper for the kernel SRAM using a 1 KB Sky130 memory macro.
//
// The memory stores 256 words, with each word being 32 bits wide.
// The macro uses active-low chip select (csb) and write enable (web) signals.
//
// The two ports have separate responsibilities:
//
//   - Port 0 (RW): Handles writing kernel data using wr_en, wr_addr,
//     wr_data, and wr_mask.
//
//   - Port 1 (R): Handles kernel reads using rd_en and rd_addr.
//     The requested data appears on rd_data one cycle later.

module kernel_sram (
  input         clk,  // Clock for both macro ports

  input         wr_en,    // Write wr_data at wr_addr this cycle (port 0)
  input  [7:0]  wr_addr,  // Write word address (0..255; the kernel uses 0..63)
  input  [31:0] wr_data,  // Word to write
  input  [3:0]  wr_mask,  // Byte write enables (tie to 4'hF)

  input         rd_en,    // Read rd_addr this cycle (port 1)
  input  [7:0]  rd_addr,  // Read word address
  output [31:0] rd_data   // Read data, valid only in the cycle after rd_en
);

  wire [31:0] unused_dout0;  // Port 0 read data, unused (port 0 only writes)
  wire        clk0_g, clk1_g;

  clk_gate u_cg0 (.clk(clk), .en(wr_en), .gclk(clk0_g));
  clk_gate u_cg1 (.clk(clk), .en(rd_en), .gclk(clk1_g));

  sky130_sram_1kbyte_1rw1r_32x256_8 u_sram (
    .clk0   (clk0_g),
    .csb0   (~wr_en),
    .web0   (1'b0),
    .wmask0 (wr_mask),
    .addr0  (wr_addr),
    .din0   (wr_data),
    .dout0  (unused_dout0),

    .clk1   (clk1_g),
    .csb1   (~rd_en),
    .addr1  (rd_addr),
    .dout1  (rd_data)
  );

endmodule
