// kernel_sram_before_revise_2.v - 1 KB Kernel SRAM Wrapper (Verilog-2005)
//
// Wraps sky130_sram_1kbyte_1rw1r_32x256_8 (256 x 32-bit words, active-low csb/web):
//   - Port 0 (RW): dedicated write port (wr_en, wr_addr, wr_data, wr_mask)
//   - Port 1 (R):  dedicated read port  (rd_en, rd_addr -> rd_data next cycle)

module kernel_sram (
  input         clk,

  input         wr_en,
  input  [7:0]  wr_addr,
  input  [31:0] wr_data,
  input  [3:0]  wr_mask,

  input         rd_en,
  input  [7:0]  rd_addr,
  output [31:0] rd_data
);

  wire [31:0] unused_dout0;

  sky130_sram_1kbyte_1rw1r_32x256_8 u_sram (
    .clk0   (clk),
    .csb0   (~wr_en),
    .web0   (1'b0),
    .wmask0 (wr_mask),
    .addr0  (wr_addr),
    .din0   (wr_data),
    .dout0  (unused_dout0),

    .clk1   (clk),
    .csb1   (~rd_en),
    .addr1  (rd_addr),
    .dout1  (rd_data)
  );

endmodule
