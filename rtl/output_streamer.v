// Reads the completed output pixels from output_sram and prepares them
// for transmission through the output stream.
//
// The streamer reads output blocks in raster order (row by row), removes
// the padding bytes at the end of each row, and packs the remaining pixels
// into continuous 32-bit words.
//
// Each output row contains S = N-K+1 valid pixels and occupies
// ceil(S/4) words in SRAM.
//
// A 0..3 byte carry register is used to collect leftover pixels from one
// row and combine them with pixels from the next row, keeping the output
// stream continuous in row-major order. The first pixel is placed in bits
// [7:0] of each output word. Any unused bytes in the final word are padded
// with zeros.
//
// Timing optimization (#2):
//   The SRAM read control signals (rd_en, rd_row, and rd_word) are registered
//   and driven directly from flip-flops into output_sram.csb1 and addr1.
//   This avoids adding combinational logic to the SRAM read control paths.
//
//   A 4-entry output FIFO is used to handle the two SRAM pipeline stages:
//     - st0: SRAM read request (rd_en).
//     - st1: Returned SRAM data (rd_data).
//
//   The FIFO provides enough buffering to maintain a throughput of one
//   32-bit word per cycle, even while multiple SRAM reads are in flight.

module output_streamer (
  input         clk,
  input         rst_n,

  input  [5:0]  out_size,      // S = N - K + 1

  input         blk_push,
  output        blk_done,
  output        last_sent,
  output        busy,

  // output_sram read port (100% registered outputs)
  output reg        rd_en,
  output reg [3:0]  rd_row,    // output row % 16
  output reg [3:0]  rd_word,
  input      [31:0] rd_data,

  // output stream
  output [31:0] out_data,
  output        out_valid,
  input         out_ready
);

  // ============================== read address generation ==============================
  reg  [5:0] cur_row;                         // output row of the next read, 0..S-1
  reg  [3:0] cur_word;                        // word of that row
  reg  [1:0] pend;                            // finished blocks not yet fully queued
  reg        issued_all;                      // the last word of the job was queued

  wire [6:0] sum3      = {1'b0, out_size} + 7'd3;
  wire [4:0] w4        = sum3[6:2];           // words per row = ceil(S/4), 1..16
  wire [5:0] s_m1      = out_size - 6'd1;
  wire       last_word = ({1'b0, cur_word} == (w4 - 5'd1));
  wire       last_row  = (cur_row == s_m1);
  wire [2:0] vb_last   = {1'b0, s_m1[1:0]} + 3'd1;      // bytes of the last word of a row
  wire [2:0] vb_cur    = last_word ? vb_last : 3'd4;
  wire       blk_end   = last_word && ((cur_row[2:0] == 3'd7) || last_row);
  wire       job_end   = last_word && last_row;

  // ============================== output FIFO (5 words + last flag) ==============================
  // 5 entries sustain 1-word/cycle throughput with 3 in-flight pipeline stages
  // (st0 = rd_en, st1 = SRAM read, st2 = registered rd_data capture).
  reg  [32:0] fifo [0:4];
  reg  [2:0]  wr_ptr, rd_ptr;
  reg  [2:0]  count;                          // 0..5

  // Stage 0 (registered SRAM request: rd_en, rd_row, rd_word) sideband
  reg  [2:0] st0_vb;
  reg        st0_last;
  reg        st0_blk_end;

  // Stage 1 (SRAM read returning on rd_data; captured straight into st2_data with 0 muxes)
  reg        st1_v;
  reg  [2:0] st1_vb;
  reg        st1_last;

  // Stage 2 (registered rd_data -> full-cycle merge/barrel-shift/FIFO push)
  reg        st2_v;
  reg  [2:0] st2_vb;
  reg        st2_last;
  reg  [31:0] st2_data;

  // credit: entries in FIFO + 3 in-flight stages + new issue must fit in 5
  wire [3:0] inflight_sum = {1'b0, count} + {3'b000, st2_v} + {3'b000, st1_v} + {3'b000, rd_en};
  wire       credit       = (inflight_sum <= 4'd4);
  wire       issue        = (pend != 2'd0) && !issued_all && credit;

  // Clock-gate st2_data so rd_data -> st2_data/D has ZERO combinational muxes on the half-cycle path
  wire st2_clk;
  clk_gate u_st2_cg (.clk(clk), .en(st1_v), .gclk(st2_clk));

  always @(posedge st2_clk or negedge rst_n) begin
    if (!rst_n) st2_data <= 32'd0;
    else        st2_data <= rd_data;
  end

  // ============================== merge: carry bytes + valid bytes of the captured word ==============================
  reg  [1:0]  carry_len;                      // 0..3 bytes kept
  reg  [23:0] carry_data;                     // kept bytes, first byte in bits 7:0
  reg         flush_pend;                     // job ended with bytes left: send them zero-padded

  reg  [31:0] bmask;
  always @(*) begin
    case (st2_vb)
      3'd1:    bmask = 32'h0000_00FF;
      3'd2:    bmask = 32'h0000_FFFF;
      3'd3:    bmask = 32'h00FF_FFFF;
      default: bmask = 32'hFFFF_FFFF;
    endcase
  end
  wire [31:0] nd = st2_data & bmask;

  reg  [55:0] shifted;
  always @(*) begin
    case (carry_len)
      2'd0:    shifted = {24'd0, nd};
      2'd1:    shifted = {16'd0, nd, 8'd0};
      2'd2:    shifted = {8'd0, nd, 16'd0};
      default: shifted = {nd, 24'd0};
    endcase
  end
  wire [55:0] comb = {32'd0, carry_data} | shifted;

  wire [2:0]  total    = {1'b0, carry_len} + st2_vb;
  wire        push_m   = st2_v && total[2];                       // a full word is ready
  wire [1:0]  new_len  = total[1:0];                              // total - 4 (when >= 4) or total
  wire [23:0] new_data = total[2] ? comb[55:32] : comb[23:0];
  wire        last_m   = st2_last && (new_len == 2'd0);

  wire        flush_do = flush_pend && (count != 3'd5);
  wire        push     = push_m || flush_do;
  wire [32:0] push_d   = push_m ? {last_m, comb[31:0]} : {1'b1, 8'd0, carry_data};

  // ============================== stream side ==============================
  wire        xfer     = (count != 3'd0) && out_ready;
  wire [32:0] head     = fifo[rd_ptr];
  assign out_valid = (count != 3'd0);
  assign out_data  = out_valid ? head[31:0] : 32'd0;

  reg blk_done_r, last_sent_r;
  assign blk_done  = blk_done_r;
  assign last_sent = last_sent_r;
  assign busy      = (pend != 2'd0) || issued_all || rd_en || st1_v || st2_v || flush_pend || (count != 3'd0);

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      cur_row     <= 6'd0;
      cur_word    <= 4'd0;
      pend        <= 2'd0;
      issued_all  <= 1'b0;
      rd_en       <= 1'b0;
      rd_row      <= 4'd0;
      rd_word     <= 4'd0;
      st0_vb      <= 3'd0;
      st0_last    <= 1'b0;
      st0_blk_end <= 1'b0;
      st1_v       <= 1'b0;
      st1_vb      <= 3'd0;
      st1_last    <= 1'b0;
      st2_v       <= 1'b0;
      st2_vb      <= 3'd0;
      st2_last    <= 1'b0;
      carry_len   <= 2'd0;
      carry_data  <= 24'd0;
      flush_pend  <= 1'b0;
      wr_ptr      <= 3'd0;
      rd_ptr      <= 3'd0;
      count       <= 3'd0;
      blk_done_r  <= 1'b0;
      last_sent_r <= 1'b0;
    end else begin
      // Stage 0: registered SRAM read request
      rd_en       <= issue;
      if (issue) begin
        rd_row      <= cur_row[3:0];
        rd_word     <= cur_word;
        st0_vb      <= vb_cur;
        st0_last    <= job_end;
        st0_blk_end <= blk_end;
      end

      // Stage 1: track returning SRAM data; blk_done pulses 1 cycle after rd_en of last word
      st1_v       <= rd_en;
      st1_vb      <= st0_vb;
      st1_last    <= st0_last;
      blk_done_r  <= rd_en && st0_blk_end;

      // Stage 2: sideband aligned with captured st2_data
      st2_v       <= st1_v;
      st2_vb      <= st1_vb;
      st2_last    <= st1_last;

      pend <= pend + {1'b0, blk_push} - {1'b0, (issue && blk_end)};
      if (issue) begin
        if (last_word) begin
          cur_word <= 4'd0;
          cur_row  <= job_end ? 6'd0 : (cur_row + 6'd1);
        end else begin
          cur_word <= cur_word + 4'd1;
        end
        if (job_end) issued_all <= 1'b1;
      end

      // merge / flush (full-cycle path from registered st2_data)
      if (st2_v) begin
        carry_len  <= new_len;
        carry_data <= new_data;
        if (st2_last && (new_len != 2'd0)) flush_pend <= 1'b1;
      end else if (flush_do) begin
        carry_len  <= 2'd0;
        carry_data <= 24'd0;
        flush_pend <= 1'b0;
      end

      // 5-entry FIFO (mod-5 pointer wrap)
      if (push) begin
        fifo[wr_ptr] <= push_d;
        wr_ptr       <= (wr_ptr == 3'd4) ? 3'd0 : (wr_ptr + 3'd1);
      end
      if (xfer) rd_ptr <= (rd_ptr == 3'd4) ? 3'd0 : (rd_ptr + 3'd1);
      count <= count + {2'b00, push} - {2'b00, xfer};

      // end of job
      last_sent_r <= xfer && head[32];
      if (xfer && head[32]) issued_all <= 1'b0;
    end
  end

endmodule
