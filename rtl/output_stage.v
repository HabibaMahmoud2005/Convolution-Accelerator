// Handles the output data after it leaves the systolic array.
//
// The output stage selects the required columns, scales their values, and
// shifts them into the final pixel format before sending them to the output
// SRAM.
//
// Pipeline structure:
//
//   - First, mux_director selects 4 columns out of the 8 available columns.
//     Its output is stored in a 96-bit register (mux_q), along with
//     scaler_en_q.
//
//     This register splits a long timing path that originally went from
//     director_reg[3], through the 96-bit mux select logic, and into the
//     24x8 multiplier. That path was 11.1 ns at the typical corner and was
//     the worst full-cycle path after the scaler optimization.
//
//     The mux_q register is clock-gated, so it only captures new data while
//     scaler_en is active.
//
//   - Next, four independent scaler.v instances process the selected values.
//     Each scaler takes 2 cycles: one for multiplication and one for addition.
//     They are enabled by scaler_en_q.
//
//   - Finally, four independent shifter.v instances format the scaled values.
//     This stage takes 1 cycle and each shifter is enabled by its corresponding
//     scaler's shifter_en signal.
//
// Overall latency:
//   It takes 4 cycles for data to travel from down_pass to the final pixels.
//   The controller accounts for this latency by counting only cycles where
//   pix_valid is asserted.

module output_stage (
  input          clk,
  input          rst_n,

  input  [7:0]   cfg_scale,
  input  [4:0]   cfg_shift,
  input  [30:0]  cfg_bias,      // round bias 2^(s-1), pre-computed once per job by the controller
  input  [191:0] down_pass,

  output [3:0]   pix_valid,
  output [31:0]  pixels
);

  wire        scaler_en;    // mux_director: the 4 lanes of mux_out hold drained sums this cycle
  wire [95:0] mux_out;      // mux_director: 4 x 24-bit selected column sums (combinational)
  reg         scaler_en_q;  // scaler_en delayed 1 cycle: mux_q is valid
  reg  [95:0] mux_q;        // Registered mux_out (loaded only while scaler_en == 1)

  wire [3:0]  lane_shifter_en;
  wire [32:0] s1_scaled [0:3];

  mux_director u_mux_director (
    .clk       (clk),
    .rst_n     (rst_n),
    .down_pass (down_pass),
    .scaler_en (scaler_en),
    .mux_out   (mux_out)
  );

  wire mux_clk;  // Gated clock for mux_q
  clk_gate u_mux_cg (.clk(clk), .en(scaler_en), .gclk(mux_clk));

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) scaler_en_q <= 1'b0;
    else        scaler_en_q <= scaler_en;
  end

  always @(posedge mux_clk or negedge rst_n) begin
    if (!rst_n) mux_q <= 96'd0;
    else        mux_q <= mux_out;
  end

  genvar k;
  generate
    for (k = 0; k < 4; k = k + 1) begin : gen_lanes
      // Local per-lane copy of cfg_scale on the existing gated mux_clk: breaks the
      // high-fanout job_M -> 4x 24x8 multiplier path with 0 extra cycles and 0 idle power.
      (* keep = "true" *) reg [7:0] scale_q;
      always @(posedge mux_clk or negedge rst_n) begin
        if (!rst_n) scale_q <= 8'd0;
        else        scale_q <= cfg_scale;
      end

      scaler u_scaler (
        .clk        (clk),
        .rst_n      (rst_n),
        .en         (scaler_en_q),
        .cfg_scale  (scale_q),
        .cfg_bias   (cfg_bias),
        .acc_in     (mux_q[24*k +: 24]),
        .shifter_en (lane_shifter_en[k]),
        .s1_scaled  (s1_scaled[k])
      );

      shifter u_shifter (
        .clk       (clk),
        .rst_n     (rst_n),
        .en        (lane_shifter_en[k]),
        .cfg_shift (cfg_shift),
        .scaled    (s1_scaled[k]),
        .pix_valid (pix_valid[k]),
        .pixel     (pixels[8*k +: 8])
      );
    end
  endgenerate

endmodule