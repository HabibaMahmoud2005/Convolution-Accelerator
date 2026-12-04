// kernel_gate_before_revise_5.v - Single-Column Kernel Gate & 24-bit Packetizer (Verilog-2005)
//
// Controls element/gap timing for one systolic column and emits 24-bit packets:
//   - Open (valid kernel weight): {8'hFF, 1'b1, is_last, GATE_SEED[3:0], 2'b00, w_byte}
//   - Closed / Idle (gap or inactive): 24'hFF0000
// No stall support by design (Option B); exposes combinational pop_next for timed SRAM reads.

module kernel_gate #(
  parameter [3:0] GATE_SEED = 4'd1
) (
  input         clk,
  input         rst_n,

  input         start_col,      // 1-cycle pulse to begin streaming KxK weights for this column
  input  [4:0]  cfg_K,          // K: 2..16
  input  [4:0]  cfg_gap,        // gap cycles between kernel rows: L - K (0..10)
  input  [7:0]  w_byte,         // current weight byte from staging register

  output        req_pop,        // 1 when gate is open and consumes w_byte on this cycle
  output reg    pop_next,       // 1 when gate will be open on the next cycle
  output        active_out,     // 1 while this column is executing a pass
  output [23:0] w_pkt           // 24-bit vertical bus packet to systolic_array top edge
);

  reg       active;
  reg       in_gap;
  reg [3:0] elem_cnt;
  reg [3:0] gap_cnt;
  reg [3:0] row_cnt;

  wire [4:0] k_m1   = cfg_K - 5'd1;
  wire [4:0] gap_m1 = cfg_gap - 5'd1;

  wire is_last = active && !in_gap && (row_cnt == 4'd0) && (elem_cnt == 4'd0);

  assign req_pop    = active && !in_gap;
  assign active_out = active;
  assign w_pkt      = req_pop ? {8'hFF, 1'b1, is_last, GATE_SEED, 2'b00, w_byte} : 24'hFF0000;

  always @(*) begin
    if (start_col) begin
      pop_next = 1'b1;
    end else if (active && !in_gap) begin
      if (elem_cnt == 4'd0) begin
        if (row_cnt == 4'd0)        pop_next = 1'b0;
        else if (cfg_gap == 5'd0)   pop_next = 1'b1;
        else                        pop_next = 1'b0;
      end else begin
        pop_next = 1'b1;
      end
    end else if (active && in_gap) begin
      pop_next = (gap_cnt == 4'd0);
    end else begin
      pop_next = 1'b0;
    end
  end

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      active   <= 1'b0;
      in_gap   <= 1'b0;
      elem_cnt <= 4'd0;
      gap_cnt  <= 4'd0;
      row_cnt  <= 4'd0;
    end else begin
      if (start_col) begin
        active   <= 1'b1;
        in_gap   <= 1'b0;
        elem_cnt <= k_m1[3:0];
        row_cnt  <= k_m1[3:0];
        gap_cnt  <= 4'd0;
      end else if (active) begin
        if (!in_gap) begin
          if (elem_cnt == 4'd0) begin
            if (row_cnt == 4'd0) begin
              active <= 1'b0;
            end else if (cfg_gap == 5'd0) begin
              row_cnt  <= row_cnt - 4'd1;
              elem_cnt <= k_m1[3:0];
            end else begin
              in_gap   <= 1'b1;
              gap_cnt  <= gap_m1[3:0];
              row_cnt  <= row_cnt - 4'd1;
            end
          end else begin
            elem_cnt <= elem_cnt - 4'd1;
          end
        end else begin
          if (gap_cnt == 4'd0) begin
            in_gap   <= 1'b0;
            elem_cnt <= k_m1[3:0];
          end else begin
            gap_cnt <= gap_cnt - 4'd1;
          end
        end
      end
    end
  end

endmodule
