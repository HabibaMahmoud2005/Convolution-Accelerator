// output_streamer.v - Output Streamer: output SRAM -> output stream
//
// Reads finished 8-row blocks from output_sram in raster order, removes the padding bytes
// of every row (a row has S = N-K+1 pixels, stored in ceil(S/4) words), and repacks the
// pixels into dense 32-bit words (continuous row-major, first pixel in bits 7:0). A 0..3 byte
// carry register joins pixels across row ends; the last word is zero-padded.
//
// Handshakes
//   - blk_push (in):  one pulse per finished output block (8 output rows, the last block may have
//     fewer). It may be raised in the same cycle as the last write of the block into output_sram.
//     Blocks must be pushed in order; at most 2 blocks may be waiting (one per memory half).
//   - blk_done (out): one pulse per block, the cycle after its last word was requested from the
//     SRAM. The memory half of that block may be overwritten from this cycle on.
//   - last_sent (out): one pulse, the cycle after the last output word was transferred
//     (the controller raises done from it).
//   - out_valid/out_data/out_ready: valid/ready stream. out_valid is never withdrawn and out_data
//     never changes before the transfer (the words wait in a 3-entry FIFO).
//
// SRAM read timing: a read requested in cycle t has its data in cycle t+1 only (the PDK model
// turns dout to X after the next edge), so the word is merged and pushed in that cycle.
// A read is requested only when the FIFO is guaranteed a free entry for it (credit rule), so no
// word is lost when out_ready = 0.
//
// out_size = S (1..63) must stay stable from the first blk_push of a job until its last_sent.

module output_streamer (
  input         clk,
  input         rst_n,

  input  [5:0]  out_size,      // S = N - K + 1

  input         blk_push,
  output        blk_done,
  output        last_sent,
  output        busy,

  // output_sram read port
  output        rd_en,
  output [3:0]  rd_row,        // output row % 16
  output [3:0]  rd_word,
  input  [31:0] rd_data,

  // output stream
  output [31:0] out_data,
  output        out_valid,
  input         out_ready
);

  // ---------------- read address generation ----------------
  reg  [5:0] cur_row;                         // output row of the next read, 0..S-1
  reg  [3:0] cur_word;                        // word of that row
  reg  [1:0] pend;                            // finished blocks not yet fully requested
  reg        issued_all;                      // the last word of the job was requested

  wire [6:0] sum3     = {1'b0, out_size} + 7'd3;
  wire [4:0] w4       = sum3[6:2];            // words per row = ceil(S/4), 1..16
  wire [5:0] s_m1     = out_size - 6'd1;
  wire       last_word = ({1'b0, cur_word} == (w4 - 5'd1));
  wire       last_row  = (cur_row == s_m1);
  wire [2:0] vb_last   = {1'b0, s_m1[1:0]} + 3'd1;      // bytes of the last word of a row
  wire [2:0] vb_cur    = last_word ? vb_last : 3'd4;
  wire       blk_end   = last_word && ((cur_row[2:0] == 3'd7) || last_row);
  wire       job_end   = last_word && last_row;

  // ---------------- output FIFO (3 words + last flag) ----------------
  reg  [32:0] fifo [0:2];
  reg  [1:0]  wr_ptr, rd_ptr;
  reg  [1:0]  count;

  // pipeline register of the read in flight
  reg        st1_v;
  reg  [2:0] st1_vb;
  reg        st1_last;

  // credit: entries in the FIFO + the read in flight + the new read must fit in 3
  wire       credit = ({1'b0, count} + {2'b00, st1_v}) <= 3'd2;
  wire       issue  = (pend != 2'd0) && !issued_all && credit;

  assign rd_en   = issue;
  assign rd_row  = cur_row[3:0];
  assign rd_word = cur_word;

  // ---------------- merge: carry bytes + valid bytes of the new word ----------------
  reg  [1:0]  carry_len;                      // 0..3 bytes kept
  reg  [23:0] carry_data;                     // kept bytes, first byte in bits 7:0
  reg         flush_pend;                     // job ended with bytes left: send them zero-padded

  reg  [31:0] bmask;
  always @(*) begin
    case (st1_vb)
      3'd1:    bmask = 32'h0000_00FF;
      3'd2:    bmask = 32'h0000_FFFF;
      3'd3:    bmask = 32'h00FF_FFFF;
      default: bmask = 32'hFFFF_FFFF;
    endcase
  end
  wire [31:0] nd = rd_data & bmask;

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

  wire [2:0]  total    = {1'b0, carry_len} + st1_vb;
  wire        push_m   = st1_v && total[2];                       // a full word is ready
  wire [1:0]  new_len  = total[1:0];                              // total - 4 (when >= 4) or total
  wire [23:0] new_data = total[2] ? comb[55:32] : comb[23:0];
  wire        last_m   = st1_last && (new_len == 2'd0);

  wire        flush_do = flush_pend && (count != 2'd3);
  wire        push     = push_m || flush_do;
  wire [32:0] push_d   = push_m ? {last_m, comb[31:0]} : {1'b1, 8'd0, carry_data};

  // ---------------- stream side ----------------
  wire        xfer     = (count != 2'd0) && out_ready;
  wire [32:0] head     = fifo[rd_ptr];
  assign out_valid = (count != 2'd0);
  assign out_data  = out_valid ? head[31:0] : 32'd0;

  reg blk_done_r, last_sent_r;
  assign blk_done  = blk_done_r;
  assign last_sent = last_sent_r;
  assign busy      = (pend != 2'd0) || issued_all || st1_v || flush_pend || (count != 2'd0);

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      cur_row     <= 6'd0;
      cur_word    <= 4'd0;
      pend        <= 2'd0;
      issued_all  <= 1'b0;
      st1_v       <= 1'b0;
      st1_vb      <= 3'd0;
      st1_last    <= 1'b0;
      carry_len   <= 2'd0;
      carry_data  <= 24'd0;
      flush_pend  <= 1'b0;
      wr_ptr      <= 2'd0;
      rd_ptr      <= 2'd0;
      count       <= 2'd0;
      blk_done_r  <= 1'b0;
      last_sent_r <= 1'b0;
    end else begin
      // read requests
      st1_v      <= issue;
      st1_vb     <= vb_cur;
      st1_last   <= job_end;
      blk_done_r <= issue && blk_end;
      pend       <= pend + {1'b0, blk_push} - {1'b0, (issue && blk_end)};
      if (issue) begin
        if (last_word) begin
          cur_word <= 4'd0;
          cur_row  <= job_end ? 6'd0 : (cur_row + 6'd1);
        end else begin
          cur_word <= cur_word + 4'd1;
        end
        if (job_end) issued_all <= 1'b1;
      end

      // merge / flush
      if (st1_v) begin
        carry_len  <= new_len;
        carry_data <= new_data;
        if (st1_last && (new_len != 2'd0)) flush_pend <= 1'b1;
      end else if (flush_do) begin
        carry_len  <= 2'd0;
        carry_data <= 24'd0;
        flush_pend <= 1'b0;
      end

      // FIFO
      if (push) begin
        fifo[wr_ptr] <= push_d;
        wr_ptr       <= (wr_ptr == 2'd2) ? 2'd0 : (wr_ptr + 2'd1);
      end
      if (xfer) rd_ptr <= (rd_ptr == 2'd2) ? 2'd0 : (rd_ptr + 2'd1);
      count <= count + {1'b0, push} - {1'b0, xfer};

      // end of job
      last_sent_r <= xfer && head[32];
      if (xfer && head[32]) issued_all <= 1'b0;
    end
  end

endmodule