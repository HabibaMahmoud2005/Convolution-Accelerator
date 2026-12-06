// input_loader.v - Input Stream Loader & Row Aligner (Verilog-2005)
//
// Accepts 32-bit packed input words (4 pixels/word, LSB first) over valid/ready:
//   1. Kernel part: ceil(K^2 / 4) words -> written linearly to kernel_sram.
//   2. Image part:  ceil(N^2 / 4) words (starts on a new word) -> unpacked through
//      a 0..3 byte carry register and written row-aligned to image_sram:
//      unit = cur_row[5], addr = {cur_row[4:0], cur_col[5:2]} (fixed 16-word slot per row).
//      When a row ends mid-word, a 1-cycle flush (in_ready=0) writes remaining
//      bytes with trailing zeros before advancing to the next row.

module input_loader (
  input         clk,    // Clock, rising edge
  input         rst_n,  // Asynchronous active-low reset

  input         start_load,       // 1-cycle pulse: start a new job (cfg_* sampled on this edge)
  input  [6:0]  cfg_image_size,   // N (16..64), sampled on start_load
  input  [4:0]  cfg_kernel_size,  // K (2..16), sampled on start_load

  input  [31:0] in_data,   // Input word: 4 weights/pixels, first one in bits 7:0
  input         in_valid,  // Sender has a word on in_data
  output        in_ready,  // Loader can take a word this cycle (0 in IDLE and on flush cycles)

  // Kernel SRAM write port
  output reg        k_wr_en,    // Write one kernel word to kernel_sram this cycle
  output reg [7:0]  k_wr_addr,  // Kernel SRAM word address (0..63)
  output reg [31:0] k_wr_data,  // Kernel word, stored exactly as received (dense)

  // Image SRAM write port (unit 0: rows 0..31, unit 1: rows 32..63)
  output reg        img_wr_en,    // Write one row-aligned word to image_sram this cycle
  output reg        img_wr_unit,  // Image macro = row[5] (0: rows 0..31, 1: rows 32..63)
  output reg [8:0]  img_wr_addr,  // {row[4:0], word-in-row[3:0]}: 16-word slot per row
  output reg [31:0] img_wr_data,  // Row-aligned image word; bytes after column N-1 are 0

  output reg        kernel_done,  // 1 once all kernel words are written (cleared on start_load)
  output reg        load_done,    // 1-cycle pulse when the last image word is written
  output            busy          // 1 while a job is loading (state != ST_IDLE)
);

  localparam ST_IDLE   = 2'd0;  // Waiting for start_load (in_ready = 0)
  localparam ST_KERNEL = 2'd1;  // Receiving the ceil(K^2/4) kernel words
  localparam ST_IMAGE  = 2'd2;  // Receiving the ceil(N^2/4) image words, re-aligning rows

  reg [1:0]  state;          // Current state: ST_IDLE / ST_KERNEL / ST_IMAGE
  reg [6:0]  img_N;          // Latched N
  reg [6:0]  k_total_words;  // Latched ceil(K^2/4) (max 64)
  reg [6:0]  k_wcnt;         // Address of the next kernel word to store (stops at ceil(K^2/4)-1)

  reg [6:0]  cur_row;    // Image row of the SRAM word being written (0..N-1)
  reg [6:0]  cur_col;    // First column of that SRAM word (0, 4, 8, ...)
  reg [23:0] carry_buf;  // 0..3 leftover input bytes for the next SRAM word (oldest in [7:0])
  reg [1:0]  carry_cnt;  // Number of valid bytes in carry_buf (0..3)

  wire [6:0] rem_in_row = img_N - cur_col;                    // Bytes left in the current row from cur_col (1..64)
  wire [2:0] need_bytes = (rem_in_row >= 7'd4) ? 3'd4 : rem_in_row[2:0];  // Bytes of this row that go into the current SRAM word (1..4)
  wire       is_flush   = ({1'b0, carry_cnt} >= need_bytes);  // carry_buf alone fills this word: write it, do not take in_data
  wire       row_last   = (rem_in_row <= 7'd4);               // Current SRAM word is the last one of the row
  wire       img_last   = row_last && (cur_row == (img_N - 7'd1));  // Current SRAM word is the last one of the image

  // Combinational byte assembly for ST_IMAGE consume cycle
  reg [55:0] comb;  // carry_buf bytes followed by the 4 in_data bytes (up to 7 bytes)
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
    input [31:0] raw;  // Assembled word before masking
    input [2:0]  nb;   // Bytes to keep (1..4); the higher bytes become 0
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
    input [4:0] k;  // Kernel size K (2..16)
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

  wire [6:0] k_words_w      = k_words_lut(cfg_kernel_size);  // ceil(K^2/4) for the cfg_kernel_size input
  wire [2:0] next_carry_cnt = {1'b0, carry_cnt} + (3'd4 - need_bytes);  // carry_cnt after taking in_data and writing need_bytes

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
