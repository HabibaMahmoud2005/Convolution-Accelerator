// Wrapper for the output SRAM using a 1 KB Sky130 memory macro.
//
// Stores the completed output pixels until output_streamer reads them back
// and sends them out.
//
// Memory layout (same as the "Output memory" in simulator.html):
//   - Organized as 16 rows x 16 words, with 4 pixels stored in each word.
//   - Address format: {row[3:0], word[3:0]}.
//     The row is output row R % 16, and the word index is the first output
//     column divided by 4.
//
//   - Rows 0..7 belong to half 0, while rows 8..15 belong to half 1.
//     The two halves are used alternately, with output block b assigned
//     to half b % 2.
//
//     The controller is responsible for making sure a half is not overwritten
//     until the streamer has finished reading it. This wrapper does not check
//     whether the half is still in use.
//
//   - Port 0 (RW) is used only for writing, while Port 1 (R) handles reads.
//
// Write side (connected to output_stage):
//   - wr_pixels contains the four output pixels to be stored. Each byte is
//     accessed using wr_pixels[8*k +: 8].
//
//     The lanes arrive in reverse column order: lane 0 contains the LAST
//     column (4 or 8), while lane 3 contains the FIRST column (1 or 5).
//     The bytes are therefore reordered before writing:
//       memory byte b = lane 3-b
//       output column = 4*word + b
//
//   - wr_byte_en[b] indicates whether byte b contains a valid output pixel.
//     Invalid bytes are written as zero for padding.
//
//     The entire word is written every time, so no leftover bytes from a
//     previous output block can remain in memory.
//
// Read side:
//   - rd_data is valid for only one cycle, immediately after the read request.
//     rd_vld is asserted during that cycle.
//
//   - The PDK SRAM model changes dout to X after the following clock edge.
//     Therefore, the receiving logic must capture rd_data at the edge that
//     ends the valid-data cycle.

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