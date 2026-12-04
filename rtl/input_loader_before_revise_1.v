// input_loader_before_revise_1.v - Input Stream Loader & Row Aligner (Verilog-2005)
//
// Accepts 32-bit packed input words (4 pixels/word, LSB first) over valid/ready:
//   1. Kernel part: ceil(K^2 / 4) words -> written linearly to kernel_sram.
//   2. Image part:  ceil(N^2 / 4) words (starts on a new word) -> unpacked through
//      a 0..3 byte carry register and written row-aligned to image_sram:
//      unit = cur_row[5], addr = {cur_row[4:0], cur_col[5:2]} (STR = ceil(N/4)*4).
//      When a row ends mid-word, a 1-cycle flush (in_ready=0) writes remaining
//      bytes with trailing zeros before advancing to the next row.

module input_loader (
  input         clk,
  input         rst_n,

  input         start_load,       // 1-cycle pulse to begin accepting a new job's input stream
  input  [6:0]  cfg_image_size,   // N: 16..64
  input  [4:0]  cfg_kernel_size,  // K: 2..16

  input  [31:0] in_data,
  input         in_valid,
  output        in_ready,

  // Kernel SRAM write port
  output reg        k_wr_en,
  output reg [7:0]  k_wr_addr,
  output reg [31:0] k_wr_data,

  // Image SRAM write port (unit 0: rows 0..31, unit 1: rows 32..63)
  output reg        img_wr_en,
  output reg        img_wr_unit,
  output reg [8:0]  img_wr_addr,
  output reg [31:0] img_wr_data,

  output reg        kernel_done,  // goes high when last kernel word is written
  output reg        load_done,    // 1-cycle pulse when last image word is written
  output            busy
);

  localparam ST_IDLE   = 2'd0;
  localparam ST_KERNEL = 2'd1;
  localparam ST_IMAGE  = 2'd2;

  reg [1:0]  state;
  reg [6:0]  img_N;
  reg [6:0]  k_total_words;   // max ceil(256/4) = 64
  reg [6:0]  k_wcnt;

  reg [6:0]  cur_row;
  reg [6:0]  cur_col;
  reg [23:0] carry_buf;       // 0..3 leftover bytes (byte 0 in [7:0])
  reg [1:0]  carry_cnt;

  // Remaining bytes in the current image row (1..64) and bytes needed for this SRAM word (1..4)
  wire [6:0] rem_in_row = img_N - cur_col;
  wire [2:0] need_bytes = (rem_in_row >= 7'd4) ? 3'd4 : rem_in_row[2:0];
  wire       is_flush   = ({1'b0, carry_cnt} >= need_bytes);
  wire       row_last   = (rem_in_row <= 7'd4);
  wire       img_last   = row_last && (cur_row == (img_N - 7'd1));

  // Combinational byte assembly for ST_IMAGE consume cycle
  reg [55:0] comb;
  always @(*) begin
    case (carry_cnt)
      2'd0: comb = {24'd0, in_data};
      2'd1: comb = {16'd0, in_data, carry_buf[7:0]};
      2'd2: comb = {8'd0,  in_data, carry_buf[15:0]};
      2'd3: comb = {       in_data, carry_buf[23:0]};
    endcase
  end

  // Helper to zero-pad bytes above need_bytes
  function [31:0] mask_word;
    input [31:0] raw;
    input [2:0]  nb;
    begin
      case (nb)
        3'd1:    mask_word = {24'd0, raw[7:0]};
        3'd2:    mask_word = {16'd0, raw[15:0]};
        3'd3:    mask_word = {8'd0,  raw[23:0]};
        default: mask_word = raw;
      endcase
    end
  endfunction

  // LUT for ceil(K^2 / 4), K in 2..16 (avoids 5x5 multiplier)
  function [6:0] k_words_lut;
    input [4:0] k;
    begin
      case (k)
        5'd2:  k_words_lut = 7'd1;
        5'd3:  k_words_lut = 7'd3;
        5'd4:  k_words_lut = 7'd4;
        5'd5:  k_words_lut = 7'd7;
        5'd6:  k_words_lut = 7'd9;
        5'd7:  k_words_lut = 7'd13;
        5'd8:  k_words_lut = 7'd16;
        5'd9:  k_words_lut = 7'd21;
        5'd10: k_words_lut = 7'd25;
        5'd11: k_words_lut = 7'd31;
        5'd12: k_words_lut = 7'd36;
        5'd13: k_words_lut = 7'd43;
        5'd14: k_words_lut = 7'd49;
        5'd15: k_words_lut = 7'd57;
        5'd16: k_words_lut = 7'd64;
        default: k_words_lut = 7'd1;
      endcase
    end
  endfunction

  wire [6:0] k_words_w      = k_words_lut(cfg_kernel_size);
  wire [2:0] next_carry_cnt = {1'b0, carry_cnt} + (3'd4 - need_bytes);

  assign busy     = (state != ST_IDLE);
  assign in_ready = (state == ST_KERNEL) || ((state == ST_IMAGE) && !is_flush);

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state         <= ST_IDLE;
      img_N         <= 7'd0;
      k_total_words <= 7'd0;
      k_wcnt        <= 7'd0;
      cur_row       <= 7'd0;
      cur_col       <= 7'd0;
      carry_buf     <= 24'd0;
      carry_cnt     <= 2'd0;
      k_wr_en       <= 1'b0;
      k_wr_addr     <= 8'd0;
      k_wr_data     <= 32'd0;
      img_wr_en     <= 1'b0;
      img_wr_unit   <= 1'b0;
      img_wr_addr   <= 9'd0;
      img_wr_data   <= 32'd0;
      kernel_done   <= 1'b0;
      load_done     <= 1'b0;
    end else begin
      // Default single-cycle write strobes & pulse
      k_wr_en   <= 1'b0;
      img_wr_en <= 1'b0;
      load_done <= 1'b0;

      case (state)
        ST_IDLE: begin
          if (start_load) begin
            img_N         <= cfg_image_size;
            k_total_words <= k_words_w;
            k_wcnt        <= 7'd0;
            cur_row       <= 7'd0;
            cur_col       <= 7'd0;
            carry_buf     <= 24'd0;
            carry_cnt     <= 2'd0;
            kernel_done   <= 1'b0;
            state         <= ST_KERNEL;
          end
        end

        ST_KERNEL: begin
          if (in_valid) begin
            k_wr_en   <= 1'b1;
            k_wr_addr <= {1'b0, k_wcnt};
            k_wr_data <= in_data;
            if (k_wcnt == (k_total_words - 7'd1)) begin
              kernel_done <= 1'b1;
              state       <= ST_IMAGE;
            end else begin
              k_wcnt <= k_wcnt + 7'd1;
            end
          end
        end

        ST_IMAGE: begin
          if (is_flush) begin
            // Flush leftover bytes from carry_buf without consuming in_data
            img_wr_en   <= 1'b1;
            img_wr_unit <= cur_row[5];
            img_wr_addr <= {cur_row[4:0], cur_col[5:2]};
            img_wr_data <= mask_word({8'd0, carry_buf}, need_bytes);

            if (img_last) begin
              carry_buf <= 24'd0;
              carry_cnt <= 2'd0;
              load_done <= 1'b1;
              state     <= ST_IDLE;
            end else begin
              case (need_bytes)
                3'd1:    carry_buf <= {8'd0,  carry_buf[23:8]};
                3'd2:    carry_buf <= {16'd0, carry_buf[23:16]};
                default: carry_buf <= 24'd0;
              endcase
              carry_cnt <= carry_cnt - need_bytes[1:0];
              if (row_last) begin
                cur_row <= cur_row + 7'd1;
                cur_col <= 7'd0;
              end else begin
                cur_col <= cur_col + 7'd4;
              end
            end
          end else if (in_valid) begin
            // Consume 1 input word and emit 1 row-aligned SRAM word
            img_wr_en   <= 1'b1;
            img_wr_unit <= cur_row[5];
            img_wr_addr <= {cur_row[4:0], cur_col[5:2]};
            img_wr_data <= mask_word(comb[31:0], need_bytes);

            if (img_last) begin
              carry_buf <= 24'd0;
              carry_cnt <= 2'd0;
              load_done <= 1'b1;
              state     <= ST_IDLE;
            end else begin
              case (need_bytes)
                3'd1: carry_buf <= comb[31:8];
                3'd2: carry_buf <= comb[39:16];
                3'd3: carry_buf <= comb[47:24];
                default: carry_buf <= comb[55:32];
              endcase
              carry_cnt <= next_carry_cnt[1:0];
              if (row_last) begin
                cur_row <= cur_row + 7'd1;
                cur_col <= 7'd0;
              end else begin
                cur_col <= cur_col + 7'd4;
              end
            end
          end
        end

        default: state <= ST_IDLE;
      endcase
    end
  end

endmodule
