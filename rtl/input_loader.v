// Handles incoming data and arranges image pixels into the correct SRAM rows.
//
// The loader receives 32-bit input words through a valid/ready interface.
// Each word contains 4 pixels, with the least significant byte processed first.
//
// Loading happens in two stages:
//
//   1. Kernel loading:
//      Reads ceil(K^2 / 4) words and writes them directly to kernel_sram
//      in sequential order.
//
//   2. Image loading:
//      Reads ceil(N^2 / 4) words, starting from a fresh word after the kernel
//      data is complete. The pixels are unpacked using a 0..3 byte carry
//      register and then written to image_sram in row order.
//
//      The target SRAM location is calculated as:
//        unit = base_unit ^ cur_row[5]
//        addr = {cur_row[4:0], cur_word[3:0]}
//
//      Each row has a 16-word slot in SRAM.
//
//      If a row ends before all 4 bytes of the current input word are used,
//      the loader pauses input for one cycle (in_ready = 0) and flushes the
//      remaining bytes to SRAM, filling unused positions with zeros before
//      moving to the next row.
//
// Timing optimization (#4b):
//   Some values are calculated once when start_load is asserted instead of
//   being recomputed during every loading cycle.
//
//   These include img_N_m1, row_words_m1, last_need, last_bmask, and
//   k_words_m1. The row_last_q and last_row_q signals are also registered.
//
//   This removes the 7-bit (img_N - cur_col) subtractor from the combinational
//   paths driving in_ready and img_wr_data, reducing the amount of logic
//   needed in the critical loading paths.

module input_loader (
  input         clk,    // Clock, rising edge
  input         rst_n,  // Asynchronous active-low reset

  input         start_load,        // 1-cycle pulse: start a new job (cfg_* sampled on this edge)
  input  [6:0]  cfg_image_size,    // N (16..64), sampled on start_load
  input  [4:0]  cfg_kernel_size,   // K (2..16), sampled on start_load
  input         base_unit,         // Starting image SRAM unit for rows 0..31 (0 or 1), sampled on start_load
  input         k_bank,            // Kernel SRAM bank (0: 0..63, 1: 64..127), sampled on start_load
  input         allow_second_unit, // Overlapped: 1 when ~base_unit may receive rows 32..N-1
                                   // Base (ring buffer): 1 when the loader may write an image word

  input  [31:0] in_data,   // Input word: 4 weights/pixels, first one in bits 7:0
  input         in_valid,  // Sender has a word on in_data
  output        in_ready,  // Loader can take a word this cycle (0 in IDLE, flush, or second-unit stall)

  // Kernel SRAM write port
  output reg        k_wr_en,    // Write one kernel word to kernel_sram this cycle
  output reg [7:0]  k_wr_addr,  // Kernel SRAM word address ({1'b0, k_bank, word[5:0]})
  output reg [31:0] k_wr_data,  // Kernel word, stored exactly as received (dense)

  // Image SRAM write port (first unit = base_unit: rows 0..31, second unit = ~base_unit: rows 32..63)
  output reg        img_wr_en,    // Write one row-aligned word to image_sram this cycle
  output reg        img_wr_unit,  // Image macro = base_unit ^ row[5]
  output reg [8:0]  img_wr_addr,  // {row[4:0], word-in-row[3:0]}: 16-word slot per row
  output reg [31:0] img_wr_data,  // Row-aligned image word; bytes after column N-1 are 0

  output reg        kernel_done,      // 1 once all kernel words are written (cleared on start_load)
  output reg        first_unit_done,  // 1-cycle pulse when row 31 (or last row if N<=32) is written
  output reg        load_done,        // 1-cycle pulse when the last image word is written
  output     [5:0]  rows_written,     // Image rows 0..rows_written-1 are fully written (during ST_IMAGE)
  output            busy              // 1 while a job is loading (state != ST_IDLE)
);

  localparam ST_IDLE   = 2'd0;  // Waiting for start_load (in_ready = 0)
  localparam ST_KERNEL = 2'd1;  // Receiving the ceil(K^2/4) kernel words
  localparam ST_IMAGE  = 2'd2;  // Receiving the ceil(N^2/4) image words, re-aligning rows

  reg [1:0]  state;         // Current state: ST_IDLE / ST_KERNEL / ST_IMAGE
  reg [5:0]  img_N_m1;      // Latched N - 1 (15..63)
  reg [3:0]  row_words_m1;  // Latched ceil(N/4) - 1 (3..15)
  reg [2:0]  last_need;     // Latched bytes in the last word of each row: ((N-1) % 4) + 1 (1..4)
  reg [3:0]  last_bmask;    // Pre-decoded byte mask for last_need
  reg [5:0]  k_words_m1;    // Latched ceil(K^2/4) - 1 (0..63)
  reg [5:0]  k_wcnt;        // Address of the next kernel word to store (0..63)
  reg        base_unit_q;   // Latched starting image SRAM unit for rows 0..31
  reg        k_bank_q;      // Latched kernel SRAM bank (0 or 1)

  reg [5:0]  cur_row;       // Image row of the SRAM word being written (0..N-1)
  reg [3:0]  cur_word;      // Word index within the row (0..row_words_m1)
  reg        row_last_q;    // Registered (cur_word == row_words_m1)
  reg        last_row_q;    // Registered (cur_row == img_N_m1)
  reg [23:0] carry_buf;     // 0..3 leftover input bytes for the next SRAM word (oldest in [7:0])
  reg [1:0]  carry_cnt;     // Number of valid bytes in carry_buf (0..3)

  // Fast combinational control directly from registers (no 7-bit subtractor)
  wire [2:0] need_bytes = row_last_q ? last_need : 3'd4;
  wire [3:0] bmask      = row_last_q ? last_bmask : 4'b1111;
  wire       is_flush   = row_last_q && ({1'b0, carry_cnt} >= last_need);
  wire       img_last   = row_last_q && last_row_q;
  wire [1:0] nxt_ccnt   = carry_cnt - need_bytes[1:0];  // Exact mod-4 update for both flush & consume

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

  // Masked words for flush and consume paths (single level of AND gates via bmask)
  // byte 3 is always 0: a flush happens only when carry_cnt (<= 3) >= last_need, so last_need <= 3
  wire [31:0] flush_word = {
    8'd0,
    bmask[2] ? carry_buf[23:16] : 8'd0,
    bmask[1] ? carry_buf[15:8]  : 8'd0,
    carry_buf[7:0]
  };
  wire [31:0] cons_word = {
    bmask[3] ? comb[31:24] : 8'd0,
    bmask[2] ? comb[23:16] : 8'd0,
    bmask[1] ? comb[15:8]  : 8'd0,
    comb[7:0]
  };

  // LUT for ceil(K^2 / 4) - 1, K in 2..16 (avoids 5x5 multiplier and runtime subtractor)
  function [5:0] k_words_m1_lut;
    input [4:0] k;  // Kernel size K (2..16)
    begin
      case (k)
        5'd2:  k_words_m1_lut = 6'd0;
        5'd3:  k_words_m1_lut = 6'd2;
        5'd4:  k_words_m1_lut = 6'd3;
        5'd5:  k_words_m1_lut = 6'd6;
        5'd6:  k_words_m1_lut = 6'd8;
        5'd7:  k_words_m1_lut = 6'd12;
        5'd8:  k_words_m1_lut = 6'd15;
        5'd9:  k_words_m1_lut = 6'd20;
        5'd10: k_words_m1_lut = 6'd24;
        5'd11: k_words_m1_lut = 6'd30;
        5'd12: k_words_m1_lut = 6'd35;
        5'd13: k_words_m1_lut = 6'd42;
        5'd14: k_words_m1_lut = 6'd48;
        5'd15: k_words_m1_lut = 6'd56;
        5'd16: k_words_m1_lut = 6'd63;
        default: k_words_m1_lut = 6'd0;
      endcase
    end
  endfunction

  // Start-of-job precomputations (used only on start_load edge)
  wire [5:0] cfg_n_m1   = cfg_image_size - 7'd1;
  wire [2:0] cfg_lneed  = {1'b0, cfg_n_m1[1:0]} + 3'd1;
  reg  [3:0] cfg_lbmask;
  always @(*) begin
    case (cfg_n_m1[1:0])
      2'd0: cfg_lbmask = 4'b0001;
      2'd1: cfg_lbmask = 4'b0011;
      2'd2: cfg_lbmask = 4'b0111;
      2'd3: cfg_lbmask = 4'b1111;
    endcase
  end

`ifdef OVERLAPPED
  wire       stall_second = (state == ST_IMAGE) && cur_row[5] && !allow_second_unit;
`else
  // Base build, 32-row ring buffer in one 2 KB macro: every image write needs the controller's
  // grant (reader idle, row slot free). allow_second_unit is a register in the controller.
  wire       stall_second = (state == ST_IMAGE) && !allow_second_unit;
`endif
  assign rows_written = cur_row;

  assign busy     = (state != ST_IDLE);
  assign in_ready = (state == ST_KERNEL) || ((state == ST_IMAGE) && !is_flush && !stall_second);

  wire [3:0] next_word = cur_word + 4'd1;
  wire [5:0] next_row  = cur_row + 6'd1;

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state           <= ST_IDLE;
      img_N_m1        <= 6'd0;
      row_words_m1    <= 4'd0;
      last_need       <= 3'd4;
      last_bmask      <= 4'b1111;
      k_words_m1      <= 6'd0;
      k_wcnt          <= 6'd0;
      base_unit_q     <= 1'b0;
      k_bank_q        <= 1'b0;
      cur_row         <= 6'd0;
      cur_word        <= 4'd0;
      row_last_q      <= 1'b0;
      last_row_q      <= 1'b0;
      carry_buf       <= 24'd0;
      carry_cnt       <= 2'd0;
      k_wr_en         <= 1'b0;
      k_wr_addr       <= 8'd0;
      k_wr_data       <= 32'd0;
      img_wr_en       <= 1'b0;
      img_wr_unit     <= 1'b0;
      img_wr_addr     <= 9'd0;
      img_wr_data     <= 32'd0;
      kernel_done     <= 1'b0;
      first_unit_done <= 1'b0;
      load_done       <= 1'b0;
    end else begin
      // Default single-cycle write strobes & pulses
      k_wr_en         <= 1'b0;
      img_wr_en       <= 1'b0;
      first_unit_done <= 1'b0;
      load_done       <= 1'b0;

      case (state)
        ST_IDLE: begin
          if (start_load) begin
            img_N_m1      <= cfg_n_m1;
            row_words_m1  <= cfg_n_m1[5:2];
            last_need     <= cfg_lneed;
            last_bmask    <= cfg_lbmask;
            k_words_m1    <= k_words_m1_lut(cfg_kernel_size);
            k_wcnt        <= 6'd0;
            base_unit_q   <= base_unit;
            k_bank_q      <= k_bank;
            cur_row       <= 6'd0;
            cur_word      <= 4'd0;
            row_last_q    <= 1'b0;
            last_row_q    <= 1'b0;
            carry_buf     <= 24'd0;
            carry_cnt     <= 2'd0;
            kernel_done   <= 1'b0;
            state         <= ST_KERNEL;
          end
        end

        ST_KERNEL: begin
          if (in_valid) begin
            k_wr_en   <= 1'b1;
            k_wr_addr <= {1'b0, k_bank_q, k_wcnt};
            k_wr_data <= in_data;
            if (k_wcnt == k_words_m1) begin
              kernel_done <= 1'b1;
              state       <= ST_IMAGE;
            end else begin
              k_wcnt <= k_wcnt + 6'd1;
            end
          end
        end

        ST_IMAGE: begin
          if (!stall_second) begin
            if (is_flush) begin
              // Flush leftover bytes from carry_buf without consuming in_data
              img_wr_en   <= 1'b1;
              img_wr_unit <= base_unit_q ^ cur_row[5];
              img_wr_addr <= {cur_row[4:0], cur_word};
              img_wr_data <= flush_word;

              if (img_last) begin
                carry_buf       <= 24'd0;
                carry_cnt       <= 2'd0;
                first_unit_done <= !cur_row[5];
                load_done       <= 1'b1;
                state           <= ST_IDLE;
              end else begin
                if (row_last_q && (cur_row == 6'd31)) first_unit_done <= 1'b1;
                case (last_need)
                  3'd1:    carry_buf <= {8'd0,  carry_buf[23:8]};
                  3'd2:    carry_buf <= {16'd0, carry_buf[23:16]};
                  default: carry_buf <= 24'd0;
                endcase
                carry_cnt  <= nxt_ccnt;
                cur_row    <= next_row;
                last_row_q <= (next_row == img_N_m1);
                cur_word   <= 4'd0;
                row_last_q <= 1'b0;
              end
            end else if (in_valid) begin
              // Consume 1 input word and emit 1 row-aligned SRAM word
              img_wr_en   <= 1'b1;
              img_wr_unit <= base_unit_q ^ cur_row[5];
              img_wr_addr <= {cur_row[4:0], cur_word};
              img_wr_data <= cons_word;

              if (img_last) begin
                carry_buf       <= 24'd0;
                carry_cnt       <= 2'd0;
                first_unit_done <= !cur_row[5];
                load_done       <= 1'b1;
                state           <= ST_IDLE;
              end else begin
                if (row_last_q && (cur_row == 6'd31)) first_unit_done <= 1'b1;
                if (row_last_q) begin
                  case (last_need)
                    3'd1:    carry_buf <= comb[31:8];
                    3'd2:    carry_buf <= comb[39:16];
                    3'd3:    carry_buf <= comb[47:24];
                    default: carry_buf <= comb[55:32];
                  endcase
                  carry_cnt  <= nxt_ccnt;
                  cur_row    <= next_row;
                  last_row_q <= (next_row == img_N_m1);
                  cur_word   <= 4'd0;
                  row_last_q <= 1'b0;
                end else begin
                  carry_buf  <= comb[55:32];
                  cur_word   <= next_word;
                  row_last_q <= (next_word == row_words_m1);
                end
              end
            end
          end
        end

        default: state <= ST_IDLE;
      endcase
    end
  end

endmodule
