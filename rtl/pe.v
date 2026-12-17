// pe.v - Output-stationary Processing Element with 24-bit vertical bus & 4-bit Director
//
// Vertical bus bus_in / bus_out (24 bits):
//   - Output sum packet: bus[23:16] != KERNEL_TAG (max sum = 256*255*255 = 0xFE0100, so [23:16] <= 8'hFE)
//   - Kernel packet:     bus[23:16] == KERNEL_TAG (8'hFF)
//                        bus[15]    = valid (also gates MAC; x_in is valid whenever k_valid == 1)
//                        bus[14]    = end (last kernel element of pass)
//                        bus[13:10] = counter (4 bits, incremented per row hop)
//                        bus[9:8]   = 2'b00 (spare)
//                        bus[7:0]   = 8-bit unsigned weight
//   - Idle bus value (reset / no packet) = IDLE_BUS: kernel tag with valid = 0
//
// Director (4 bits, init DIR_IDLE = 4'b0000):
//   - If DIR_IDLE: stays idle unless a (valid & end) kernel packet arrives -> loads counter.
//   - If != DIR_IDLE and != DIR_DRAIN: increments by 1 each cycle.
//   - If == DIR_DRAIN: drives acc onto bus_out, clears acc, and wraps director to DIR_IDLE.

module pe (
  input         clk,
  input         rst_n,
  input         pipe_en,       // pipeline advance enable (global stall when 0)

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

  // Operand isolation (#5b): mute multiplier inputs when k_valid == 0 (gaps, idle, drain)
  wire [7:0]  mul_x       = k_valid ? x_in     : 8'd0;
  wire [7:0]  mul_w       = k_valid ? k_weight : 8'd0;
  wire [15:0] prod        = mul_x * mul_w; // TODO Stage 3 (#9): custom adder tree / carry-save MAC
  wire        drain_now   = (director == DIR_DRAIN);

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      x_out     <= 8'd0;
      bus_out   <= IDLE_BUS;
      acc       <= 24'd0;
      director  <= DIR_IDLE;
    end else if (pipe_en) begin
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