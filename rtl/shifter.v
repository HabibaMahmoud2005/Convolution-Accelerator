// shifter.v - Stage 2 of Output Stage: Shifter + Saturator (Verilog-2005)
//
// Shifts each 33-bit scaled value right by cfg_shift and clamps to 255.

module shifter (
  input         clk,
  input         rst_n,
  input         en,

  input  [4:0]   cfg_shift,     // s: 0..31
  input  [3:0]   s1_valid,
  input  [131:0] s1_scaled,     // 4x 33-bit scaled values: s1_scaled[33*k +: 33]

  output reg [3:0]  pix_valid,
  output reg [31:0] pix_data    // 4x 8-bit pixels: pix_data[8*k +: 8]
);

  wire [32:0] shifted [0:3];
  wire [7:0]  sat_pix [0:3];

  genvar k;
  generate
    for (k = 0; k < 4; k = k + 1) begin : gen_shift
      assign shifted[k] = s1_scaled[33*k +: 33] >> cfg_shift;
      assign sat_pix[k] = (|shifted[k][32:8]) ? 8'd255 : shifted[k][7:0];
    end
  endgenerate

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      pix_valid <= 4'd0;
      pix_data  <= 32'd0;
    end else if (en) begin
      pix_valid <= s1_valid;
      pix_data  <= {sat_pix[3], sat_pix[2], sat_pix[1], sat_pix[0]};
    end
  end

endmodule
