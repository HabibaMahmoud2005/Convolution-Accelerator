// shifter.v - Single-Lane Independent Shifter + Saturator Unit (Verilog-2005)
//
// Shifts 33-bit scaled value right by cfg_shift and clamps to 255
// in 1 registered cycle when en (shifter_en) is asserted, forwarding en to pix_valid.

module shifter (
  input            clk,
  input            rst_n,
  input            en,

  input      [4:0]  cfg_shift,   // s: 0..31
  input      [32:0] scaled,      // 33-bit scaled value

  output reg        pix_valid,
  output reg [7:0]  pixel        // 8-bit saturated pixel
);

  wire [32:0] shifted = scaled >> cfg_shift;
  wire [7:0]  sat_pix = (|shifted[32:8]) ? 8'b11111111 : shifted[7:0];

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      pix_valid <= 1'b0;
      pixel     <= 8'd0;
    end else begin
      pix_valid <= en;
      if (en) begin
        pixel <= sat_pix;
      end
    end
  end

endmodule