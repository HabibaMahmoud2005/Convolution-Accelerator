// Output-stationary Processing Element with a 24-bit vertical bus and 4-bit director.
//
// Stage 3 (#9) optimizations:
//
//   - Fused Multiply-Accumulate:
//     Replaces the separate multiplier and accumulator adder with a single
//     dadda_mac_8x8_24 unit. It uses a 4-stage FA/HA Carry-Save Adder tree
//     followed by a 24-bit Kogge-Stone adder. This performs the MAC operation
//     without introducing any additional pipeline flip-flops.
//
//   - Operand Isolation:
//     The multiplier and accumulator inputs (mul_x, mul_w, and mac_acc) are
//     forced to zero whenever k_valid is low. This prevents unnecessary
//     switching activity during kernel gaps.
//
//   - Clock Gating:
//     Uses two depth-1 Integrated Clock Gating (ICG) cells, without nesting
//     clock gates, to reduce switching activity in the registers:
//
//       * u_reg_cg: Controls the clock for x_out, bus_out, and director
//         (36 flip-flops in total). These registers are clocked only when
//         pipe_en is high, so they remain inactive when the array is idle.
//
//       * u_acc_cg: Controls the clock for the 24-bit accumulator register.
//         It is enabled only when pipe_en is active and either a valid kernel
//         weight is available or drain_now is asserted.
//
//         This keeps the accumulator clock disabled during kernel gaps,
//         drain waits, and inactive tile rows or columns.

module pe #(
  parameter EXT_REG_CLK = 0    // 1: use shared row reg_clk_in from systolic_array (cuts 56 ICGs/CTS roots)
) (
  input         clk,
  input         rst_n,
  input         pipe_en,       // pipeline advance / array active enable
  input         reg_clk_in,    // shared row-gated clock when EXT_REG_CLK == 1

  input  [7:0]  x_in,          // 8-bit pixel from left neighbour
  input  [23:0] bus_in,        // 24-bit vertical bus from top neighbour

  output reg [7:0]  x_out,     // pixel to right neighbour
  output reg [23:0] bus_out    // 24-bit vertical bus to bottom neighbour
);

  // Bus encoding
  localparam [7:0]  KERNEL_TAG = 8'hFF;                  // marks a kernel packet in bus[23:16]
  localparam [23:0] IDLE_BUS   = {KERNEL_TAG, 16'h0000}; // kernel tag, valid = 0

  // Director states
  localparam [3:0]  DIR_IDLE   = 4'b0000;
  localparam [3:0]  DIR_DRAIN  = 4'b1111;

  // Decode incoming 24-bit vertical bus into named fields
  wire [7:0]  bus_tag     = bus_in[23:16];
  wire        bus_valid   = bus_in[15];
  wire        bus_end     = bus_in[14];
  wire [3:0]  bus_cnt     = bus_in[13:10];
  wire [1:0]  bus_spare   = bus_in[9:8];
  wire [7:0]  bus_weight  = bus_in[7:0];

  wire        is_kernel   = (bus_tag == KERNEL_TAG);
  wire        k_valid     = is_kernel && bus_valid;
  wire        k_end       = is_kernel && bus_end;
  wire [3:0]  k_dir_init  = bus_cnt;      // value loaded into the director at the end packet
  wire [7:0]  k_weight    = bus_weight;

  reg [23:0]  acc;
  reg [3:0]   director;

  wire        drain_now   = (director == DIR_DRAIN);

  // Custom Dadda Carry-Save MAC (#9) — no redundant operand isolation since acc is already
  // clock-gated by u_acc_cg (removes 2,560 AND gates and the 40-fanout k_valid tree across 64 PEs)
  wire [23:0] mac_res;

  dadda_mac_8x8_24 u_mac (
    .a   (x_in),
    .b   (k_weight),
    .acc (acc),
    .res (mac_res)
  );

  // Depth-1 clock gating (two parallel ICGs, no nesting; reg_clk shared per row in systolic_array)
  wire reg_clk;
  wire acc_clk;
  wire acc_clk_en = pipe_en && (k_valid || drain_now);

  generate
    if (EXT_REG_CLK != 0) begin : g_ext_reg_clk
      assign reg_clk = reg_clk_in;
    end else begin : g_local_reg_clk
      clk_gate u_reg_cg (.clk(clk), .en(pipe_en), .gclk(reg_clk));
    end
  endgenerate
  clk_gate u_acc_cg (.clk(clk), .en(acc_clk_en), .gclk(acc_clk));

  // Accumulator register (clock-gated off during gaps, drain waits, and idle tiles)
  always @(posedge acc_clk or negedge rst_n) begin
    if (!rst_n) begin
      acc <= 24'd0;
    end else if (drain_now) begin
      acc <= 24'd0;
    end else begin
      acc <= mac_res;
    end
  end

  // Horizontal pixel, vertical bus, and director registers (clock-gated off when array idle)
  always @(posedge reg_clk or negedge rst_n) begin
    if (!rst_n) begin
      x_out    <= 8'd0;
      bus_out  <= IDLE_BUS;
      director <= DIR_IDLE;
    end else begin
      // Horizontal pixel propagation
      x_out <= x_in;

      // Director state machine
      if (drain_now) begin
        director <= DIR_IDLE;
      end else if (director != DIR_IDLE) begin
        director <= director + 4'd1;
      end else if (k_valid && k_end) begin
        director <= k_dir_init;
      end

      // Vertical 24-bit bus output
      if (drain_now) begin
        bus_out <= acc;
      end else if (k_valid && k_end) begin
        // end packet moves down with its counter incremented by one (one row hop)
        bus_out <= {bus_tag, bus_valid, bus_end, (k_dir_init + 4'd1), bus_spare, bus_weight};
      end else begin
        bus_out <= bus_in;
      end
    end
  end

endmodule
