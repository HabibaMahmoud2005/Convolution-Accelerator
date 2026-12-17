// output_sram.v - 1 KB Output SRAM Wrapper (Verilog-2005)
//
// Wraps one sky130_sram_1kbyte_1rw1r_32x256_8 macro (256 x 32-bit words, active-low csb/web).
// Holds the finished output pixels until the output streamer sends them.
//
// Layout (matches simulator.html "Output memory"): 16 rows x 16 words, 4 pixels per word.
//   - address = {row[3:0], word[3:0]}, row = output row R % 16, word = first output column / 4.
//   - rows 0..7 are half 0 and rows 8..15 are half 1; the two halves are used in turns
//     (output block b uses half b % 2). The controller must not write a half before the
//     streamer has finished reading it: this wrapper does not check that.
//   - Port 0 (RW) is used only for writes, port 1 (R) only for reads.
//
// Write side (from output_stage):
//   - wr_pixels is the output_stage word: lane k = wr_pixels[8*k +: 8]. Lane 0 holds the LAST
//     column of the group (column 4 or 8) and lane 3 the FIRST (column 1 or 5), so the bytes are
//     reversed here: memory byte b (bits 8*b+7:8*b) = lane 3-b = output column 4*word + b.
//   - wr_byte_en[b] = 1 when memory byte b is a real pixel. Other bytes are stored as 0 (padding).
//     The whole word is always written, so old data of an earlier block never survives.
//
// Read side: rd_data is valid ONLY in the cycle after the request (rd_vld = 1 in that cycle).
//   The PDK model turns dout to X right after the next clock edge, so the consumer must
//   capture rd_data at the edge that ends that cycle.

module output_sram (
  input         clk,
  input         rst_n,

  // Write port
  input         wr_en,
  input  [3:0]  wr_row,        // output row % 16
  input  [3:0]  wr_word,       // output column / 4
  input  [31:0] wr_pixels,     // output_stage lane order
  input  [3:0]  wr_byte_en,    // bit b: memory byte b (column 4*word + b) is a real pixel

  // Read port
  input         rd_en,
  input  [3:0]  rd_row,
  input  [3:0]  rd_word,
  output [31:0] rd_data,       // memory word, first pixel in bits 7:0
  output reg    rd_vld         // rd_data is valid in this cycle (1 cycle after rd_en)
);

  // lane 3 -> byte 0 ... lane 0 -> byte 3, padding bytes forced to 0
  wire [31:0] rev = {wr_pixels[7:0], wr_pixels[15:8], wr_pixels[23:16], wr_pixels[31:24]};
  wire [31:0] wr_data = {rev[31:24] & {8{wr_byte_en[3]}},
                         rev[23:16] & {8{wr_byte_en[2]}},
                         rev[15:8]  & {8{wr_byte_en[1]}},
                         rev[7:0]   & {8{wr_byte_en[0]}}};

  wire [31:0] unused_dout0;
  wire        clk0_g, clk1_g;

  clk_gate u_cg0 (.clk(clk), .en(wr_en), .gclk(clk0_g));
  clk_gate u_cg1 (.clk(clk), .en(rd_en), .gclk(clk1_g));

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) rd_vld <= 1'b0;
    else        rd_vld <= rd_en;
  end

  sky130_sram_1kbyte_1rw1r_32x256_8 u_sram (
    .clk0   (clk0_g),
    .csb0   (~wr_en),
    .web0   (1'b0),
    .wmask0 (4'hF),
    .addr0  ({wr_row, wr_word}),
    .din0   (wr_data),
    .dout0  (unused_dout0),

    .clk1   (clk1_g),
    .csb1   (~rd_en),
    .addr1  ({rd_row, rd_word}),
    .dout1  (rd_data)
  );

endmodule