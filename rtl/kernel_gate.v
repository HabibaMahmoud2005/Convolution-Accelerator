// Handles the kernel weight timing for one systolic column and packs each
// weight into a 24-bit packet before sending it to the processing element.
//
// The output packet depends on whether a valid kernel weight is being sent:
//
//   - When the gate is open (valid weight):
//     {8'hFF, 1'b1, is_last, GATE_SEED[3:0], 2'b00, w_byte}
//
//   - When the gate is closed (gap or inactive column):
//     24'hFF0000
//
// There is no stall support in this design (Option B), so the gate follows
// the scheduled timing without waiting for downstream signals.
//
// The combinational pop_next signal indicates when the next kernel weight
// is needed. It is used by kernel_feeder to schedule SRAM reads ahead of time.

module kernel_gate #(
  parameter [3:0] GATE_SEED = 4'd1  // Drain counter seed of this column (1, 3, 5 or 7)
) (
  input         clk,    // Clock, rising edge
  input         rst_n,  // Asynchronous active-low reset (gate closed)

  input         start_col,  // 1-cycle pulse: start streaming the K*K weights of this column
  input  [4:0]  cfg_K,      // K (2..16)
  input  [4:0]  cfg_gap,    // Idle cycles after each kernel row: L - K (0..10)
  input  [7:0]  w_byte,     // Current weight byte from the column register

  output        req_pop,     // Gate is open: w_byte is sent and consumed this cycle
  output reg    pop_next,    // Gate will be open next cycle (lookahead for timed reads)
  output        active_out,  // 1 while this column is streaming a pass
  output [23:0] w_pkt        // 24-bit packet to the array top: weight packet or idle FF0000
);

  reg       active;    // 1 while this column streams its K*K weights
  reg       in_gap;    // 1 during the L - K idle cycles after a kernel row
  reg [3:0] elem_cnt;  // Weights left in the current kernel row, minus 1 (K-1..0)
  reg [3:0] gap_cnt;   // Gap cycles left, minus 1
  reg [3:0] row_cnt;   // Kernel rows left after the current one (K-1..0)

  wire [4:0] k_m1   = cfg_K - 5'd1;    // K - 1: reload value of elem_cnt and row_cnt
  wire [4:0] gap_m1 = cfg_gap - 5'd1;  // cfg_gap - 1: reload value of gap_cnt

  // Last weight of the pass (sets end = 1). Only used inside w_pkt while req_pop = 1, which already
  // means active && !in_gap, so those two terms are left out of this path.
  wire is_last = (row_cnt == 4'd0) && (elem_cnt == 4'd0);

  // req_pop == (active && !in_gap) every cycle, but taken straight from a flop:
  // pop_next is exactly next cycle's (active && !in_gap). Removes the AND gate and
  // the active->req_pop->k_valid fanout tree from the critical path into PE row 0.
  (* keep *) reg req_q;
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) req_q <= 1'b0;
    else        req_q <= pop_next;
  end
  assign req_pop    = req_q;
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
