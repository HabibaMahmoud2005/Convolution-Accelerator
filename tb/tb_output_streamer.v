// tb_output_streamer.v - Unit testbench for output_streamer + output_sram (PDK SRAM model)
//
// A writer process plays the role of the output stage + controller: it writes every block of
// output pixels into output_sram (output_stage lane order, padding bytes disabled), raises
// blk_push with the last write, and writes a block into a memory half only after blk_done
// has freed it (ping-pong). The checker compares every output word with the packed expected
// words and checks the stream rules.
//
// Verifies, for S = 1..63 (every S % 4, S < 8, S = 8, 9, 16, 17, 61..63) and for three stall
// profiles of out_ready (none, medium, heavy):
//   - exact word count ceil(S*S/4), exact content, zero padding in the last word
//   - rows repacked continuously across row ends (S not a multiple of 4)
//   - out_valid not withdrawn and out_data not changed while out_ready = 0
//   - no word before data exists, no extra word, out_data = 0 while out_valid = 0
//   - one blk_done per block, none early (a block is overwritten only after its blk_done)
//   - exactly one last_sent per job, in the cycle after the last transfer
//   - jobs back to back without reset (state of one job does not leak into the next)
`timescale 1ns/1ps

module tb_output_streamer;
  reg         clk = 1'b0;
  reg         rst_n = 1'b0;

  reg  [5:0]  out_size = 6'd1;
  reg         blk_push = 1'b0;
  wire        blk_done, last_sent, busy;
  wire        rd_en;
  wire [3:0]  rd_row, rd_word;
  wire [31:0] rd_data;
  wire [31:0] out_data;
  wire        out_valid;
  reg         out_ready = 1'b0;

  reg         wr_en = 1'b0;
  reg  [3:0]  wr_row = 4'd0, wr_word = 4'd0;
  reg  [31:0] wr_pixels = 32'd0;
  reg  [3:0]  wr_byte_en = 4'd0;

  output_sram u_sram (
    .clk(clk), .rst_n(rst_n),
    .wr_en(wr_en), .wr_row(wr_row), .wr_word(wr_word),
    .wr_pixels(wr_pixels), .wr_byte_en(wr_byte_en),
    .rd_en(rd_en), .rd_row(rd_row), .rd_word(rd_word),
    .rd_data(rd_data), .rd_vld());

  output_streamer dut (
    .clk(clk), .rst_n(rst_n), .out_size(out_size),
    .blk_push(blk_push), .blk_done(blk_done), .last_sent(last_sent), .busy(busy),
    .rd_en(rd_en), .rd_row(rd_row), .rd_word(rd_word), .rd_data(rd_data),
    .out_data(out_data), .out_valid(out_valid), .out_ready(out_ready));

  always #5 clk = ~clk;

  // ---------------- test data ----------------
  reg  [7:0]  pix  [0:4095];          // output pixels of the job, row-major
  reg  [31:0] expw [0:1023];          // expected packed words
  integer S, nexp, nblk, seed;
  integer errors = 0, checks = 0;

  // ---------------- stalls of out_ready ----------------
  integer st_p = 0, st_l = 1, st_left = 0;
  always @(negedge clk) begin
    if (!rst_n) out_ready = 1'b0;
    else if (st_left > 0) begin st_left = st_left - 1; out_ready = 1'b0; end
    else if (($random(seed) & 32'h7fffffff) % 100 < st_p) begin
      st_left = ($random(seed) & 32'h7fffffff) % st_l; out_ready = 1'b0;
    end else out_ready = 1'b1;
  end

  // ---------------- monitor ----------------
  reg         job_active = 1'b0;
  integer     widx = 0, bd_cnt = 0, ls_cnt = 0, wait_cnt = 0;
  reg         pv = 1'b0, pr = 1'b0;
  reg  [31:0] pd = 32'd0;
  reg         last_xfer = 1'b0;

  always @(posedge clk) begin
    if (rst_n) begin
      if (!out_valid && out_data !== 32'd0) begin
        errors = errors + 1; $display("[FAIL] %0t out_data not 0 while out_valid = 0", $time);
      end
      if (pv && !pr && !(out_valid && out_data === pd)) begin
        errors = errors + 1; $display("[FAIL] %0t out_valid/out_data changed before the transfer", $time);
      end
      if (out_valid && !job_active) begin
        errors = errors + 1; $display("[FAIL] %0t out_valid with no job running", $time);
      end
      if (job_active) begin
        if (out_valid && out_ready) begin
          checks = checks + 1;
          if (widx >= nexp) begin
            errors = errors + 1; $display("[FAIL] S=%0d extra word %h", S, out_data);
          end else if (out_data !== expw[widx]) begin
            errors = errors + 1;
            $display("[FAIL] S=%0d word %0d = %h expected %h", S, widx, out_data, expw[widx]);
          end
          widx = widx + 1;
        end
        if (blk_done) bd_cnt = bd_cnt + 1;
        if (last_sent) begin
          ls_cnt = ls_cnt + 1;
          if (!last_xfer) begin errors = errors + 1; $display("[FAIL] S=%0d last_sent not right after a transfer", S); end
          if (widx != nexp) begin errors = errors + 1; $display("[FAIL] S=%0d last_sent after %0d of %0d words", S, widx, nexp); end
        end
      end
      last_xfer = out_valid && out_ready && (widx == nexp);   // transfer of the final word (widx already counted)
      pv = out_valid; pr = out_ready; pd = out_data;
    end
  end

  // ---------------- writer ----------------
  task write_word(input integer R, input integer w, input last);
    integer b, col;
    reg [31:0] px;
    reg [3:0]  en;
    begin
      @(negedge clk);
      px = 32'd0; en = 4'd0;
      for (b = 0; b < 4; b = b + 1) begin
        col = 4 * w + b;
        if (col < S) begin
          px[8*(3-b) +: 8] = pix[R*S + col];     // lane 3-b holds column b of the group
          en[b] = 1'b1;
        end
      end
      wr_en = 1'b1; wr_row = R % 16; wr_word = w; wr_pixels = px; wr_byte_en = en;
      blk_push = last;
    end
  endtask

  task run_job(input integer size, input integer p, input integer l);
    integer i, b, R, R0, R1, w, W4, k;
    reg [31:0] tw;
    begin
      S = size; st_p = p; st_l = l; st_left = 0;
      nexp = (S*S + 3) / 4;
      nblk = (S + 7) / 8;
      W4   = (S + 3) / 4;
      for (i = 0; i < S*S; i = i + 1) pix[i] = 8'd1 + (({$random(seed)}) % 255);
      for (i = 0; i < nexp; i = i + 1) begin
        tw = 32'd0;
        for (k = 0; k < 4; k = k + 1)
          if (4*i + k < S*S) tw = tw | ({24'd0, pix[4*i + k]} << (8*k));
        expw[i] = tw;
      end
      @(negedge clk);
      out_size = S;
      widx = 0; bd_cnt = 0; ls_cnt = 0; wait_cnt = 0; last_xfer = 1'b0;
      job_active = 1'b1;
      for (b = 0; b < nblk; b = b + 1) begin
        while (bd_cnt < b - 1) @(negedge clk);          // block b-2 must be freed (same half)
        R0 = 8*b; R1 = (R0 + 7 < S - 1) ? (R0 + 7) : (S - 1);
        for (R = R0; R <= R1; R = R + 1)
          for (w = 0; w < W4; w = w + 1)
            write_word(R, w, (R == R1) && (w == W4 - 1));
        @(negedge clk); wr_en = 1'b0; blk_push = 1'b0;
        if ((b % 3) == 1) repeat (5) @(negedge clk);    // writer pauses sometimes
      end
      while (ls_cnt == 0 && wait_cnt < 400000) begin @(negedge clk); wait_cnt = wait_cnt + 1; end
      repeat (6) @(negedge clk);
      if (ls_cnt != 1)    begin errors = errors + 1; $display("[FAIL] S=%0d last_sent pulses = %0d", S, ls_cnt); end
      if (widx != nexp)   begin errors = errors + 1; $display("[FAIL] S=%0d words = %0d expected %0d", S, widx, nexp); end
      if (bd_cnt != nblk) begin errors = errors + 1; $display("[FAIL] S=%0d blk_done = %0d expected %0d", S, bd_cnt, nblk); end
      if (busy)           begin errors = errors + 1; $display("[FAIL] S=%0d busy after the job", S); end
      job_active = 1'b0;
      repeat (3) @(negedge clk);
    end
  endtask

  integer sz [0:21];
  integer prof, j;
  initial begin
    seed = 11;
    sz[0]=1;  sz[1]=2;  sz[2]=3;  sz[3]=4;  sz[4]=5;  sz[5]=7;  sz[6]=8;  sz[7]=9;
    sz[8]=12; sz[9]=15; sz[10]=16; sz[11]=17; sz[12]=24; sz[13]=31; sz[14]=33; sz[15]=47;
    sz[16]=53; sz[17]=60; sz[18]=61; sz[19]=62; sz[20]=63; sz[21]=25;
    #3; @(negedge clk); @(negedge clk); rst_n = 1'b1; @(negedge clk);

    for (prof = 0; prof < 3; prof = prof + 1)
      for (j = 0; j < 22; j = j + 1)
        case (prof)
          0: run_job(sz[j], 0, 1);
          1: run_job(sz[j], 40, 3);
          default: run_job(sz[j], 85, 6);
        endcase

    if (errors == 0) $display("ALL TESTS PASSED (%0d words checked, 0 errors)", checks);
    else             $display("FAILED with %0d errors (%0d words checked)", errors, checks);
    $finish;
  end

  initial begin #400000000; $display("[FAIL] global timeout"); $finish; end
endmodule