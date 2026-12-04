// pe.v - Output-stationary Processing Element with 24-bit vertical bus & 4-bit Director (Verilog-2005)
//
// Vertical bus w_in / down_pass (24 bits):
//   - Output sum packet: w_bus[23:16] != 8'hFF (max sum = 256*255*255 = 0xFE0100 <= 8'hFE in [23:16])
//   - Kernel packet:     w_bus[23:16] == 8'hFF
//                        w_bus[15]    = valid (also gates MAC; x_in is valid whenever k_valid == 1)
//                        w_bus[14]    = end (last kernel element of pass)
//                        w_bus[13:10] = counter (4 bits, incremented per row hop)
//                        w_bus[9:8]   = 2'b00 (spare)
//                        w_bus[7:0]   = 8-bit unsigned weight
//
// Director (4 bits, init 4'b0000):
//   - If 0000: stays 0000 unless (valid & end) kernel packet arrives -> loads counter.
//   - If != 0000 and != 1111: increments by 1 each cycle.
//   - If == 1111: drives acc onto down_pass, clears acc, and wraps director to 0000.

module pe (
  input         clk,
  input         rst_n,
  input         en,           // pipeline advance enable

  input  [7:0]  x_in,         // 8-bit pixel from left neighbour
  input  [23:0] w_in,         // 24-bit vertical bus from top neighbour

  output reg [7:0]  x_out,    // pixel to right neighbour
  output reg [23:0] down_pass // 24-bit vertical bus to bottom neighbour
);

  // Decode incoming 24-bit vertical bus
  wire        is_kernel = (w_in[23:16] == 8'hFF);
  wire        k_valid   = is_kernel && w_in[15];
  wire        k_end     = is_kernel && w_in[14];
  wire [3:0]  k_cnt     = w_in[13:10];
  wire [7:0]  k_val     = w_in[7:0];

  reg [23:0]  acc;
  reg [3:0]   director;

  wire [15:0] prod      = x_in * k_val; // TODO need optimization in future after the first demo DON'T make it now
  wire        drain_now = (director == 4'b1111);

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      x_out     <= 8'd0;
      down_pass <= 24'hFF0000;
      acc       <= 24'd0;
      director  <= 4'b0000;
    end else if (en) begin
      // Horizontal pixel propagation 
      x_out <= x_in;

      // Accumulator update (clears on drain_now)
      if (drain_now) begin
        acc <= 24'd0;
      end else if (k_valid) begin
        acc <= acc + {8'd0, prod};
      end

      // Director state machine
      if (drain_now) begin
        director <= 4'b0000;
      end else if (director != 4'b0000) begin
        director <= director + 4'd1;
      end else if (k_valid && k_end) begin
        director <= k_cnt;
      end

      // Vertical 24-bit bus output
      if (drain_now) begin
        down_pass <= acc;
      end else if (k_valid && k_end) begin
        down_pass <= {w_in[23:14], (k_cnt + 4'd1), w_in[9:0]};
      end else begin
        down_pass <= w_in;
      end
    end
  end

endmodule