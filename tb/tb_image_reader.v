// tb_image_reader.v - Unit testbench for image_reader (Verilog-2005)
//
// Compares EVERY output of image_reader in EVERY cycle of a pass with a reference model of
// the tile schedule (the behavioural schedule that tb_input_to_array.v proved end to end).
// With s = cycle in which start_pass is 1 and u = cycle - s:
//   - lane r (r < sr) needs a word for stream index n when 0 <= n < K*L, q = n % L < Lr, q % 4 == 0
//   - its read is in cycle u = n + r + 2 (port A for r = 0..3, port B for r = 4..7),
//     row = R0 + r + n/L, word = (C0 + q)/4, unit = row[5], addr = {row[4:0], word}
//   - its ld_en (same lane) is in cycle u = n + r + 3
//   - shift_en[r] is 1 in cycle u = n + r + 4 for every n with q < Lr
// Verifies:
//   - Sweep K = 2..16 x sr = 1..8 x sc = 1..8 (960 passes) at 4 tile positions, incl. rows that
//     cross the Unit 0 / Unit 1 boundary (row 32) and the last legal row/column (63)
//   - pass_gap = L - K; at most one read per port per cycle is structural (one lane per port)
//   - Reads never address beyond row R0+sr+K-2 / column C0+Lr-1 (no unwritten SRAM words)
//   - Outputs 0 during reset; cfg_* scrambled after start_pass; busy high in every active cycle
//     and low after the pass; each pass starts 1 cycle after the previous one went idle
`timescale 1ns/1ps

module tb_image_reader;
  reg         clk = 1'b0;
  reg         rst_n = 1'b0;
  reg         start_pass = 1'b0;
  reg  [5:0]  cfg_R0 = 6'd0;
  reg  [5:0]  cfg_C0 = 6'd0;
  reg  [3:0]  cfg_rows = 4'd8;
  reg  [3:0]  cfg_cols = 4'd8;
  reg  [4:0]  cfg_K = 5'd3;

  wire [4:0]  pass_gap;
  wire        rd0_en, rd0_unit, rd1_en, rd1_unit;
  wire [8:0]  rd0_addr, rd1_addr;
  wire        ld0_en, ld1_en;
  wire [2:0]  ld0_row, ld1_row;
  wire [7:0]  shift_en;
  wire        busy;

  image_reader dut (
    .clk(clk), .rst_n(rst_n), .start_pass(start_pass),
    .cfg_R0(cfg_R0), .cfg_C0(cfg_C0), .cfg_rows(cfg_rows), .cfg_cols(cfg_cols), .cfg_K(cfg_K),
    .cfg_base_unit(1'b0), .cfg_agg_h(3'd0),
    .pass_gap(pass_gap),
    .rd0_en(rd0_en), .rd0_unit(rd0_unit), .rd0_addr(rd0_addr),
    .rd1_en(rd1_en), .rd1_unit(rd1_unit), .rd1_addr(rd1_addr),
    .ld0_en(ld0_en), .ld0_row(ld0_row), .ld1_en(ld1_en), .ld1_row(ld1_row),
    .shift_en(shift_en), .busy(busy), .pipe_busy()
  );

  always #5 clk = ~clk;

  integer errors = 0;
  integer passes = 0;
  integer seed = 32'h0BADF00D;

  // Expected read of one port in cycle u (lanes lo..lo+3); returns en, lane, unit, addr
  reg        e_en;
  reg [2:0]  e_lane;
  reg        e_unit;
  reg [8:0]  e_addr;
  integer    e_cnt;

  task exp_read;
    input integer u, lo, K, L, Lr, R0, C0, sr;
    integer r, n, q, row, word;
    begin
      e_en = 1'b0; e_lane = 3'd0; e_unit = 1'b0; e_addr = 9'd0; e_cnt = 0;
      for (r = lo; r < lo + 4; r = r + 1) begin
        n = u - 2 - r;
        if (r < sr && n >= 0 && n < K * L) begin
          q = n % L;
          if (q < Lr && (q % 4) == 0) begin
            row  = R0 + r + n / L;
            word = (C0 + q) / 4;
            e_en = 1'b1; e_lane = r; e_unit = (row >> 5) & 1;
            e_addr = {row[4:0], word[3:0]};
            e_cnt = e_cnt + 1;
          end
        end
      end
    end
  endtask

  // Run one pass and check every cycle. gap_after = idle cycles before returning (0 = return
  // in the first cycle busy is 0, so the next pass starts right away).
  task run_pass;
    input integer K, sr, sc, R0, C0;
    integer Lr, L, u, last_u, r, n, q, err0, nreads, exp_reads;
    reg        p0_en, p1_en;
    reg [2:0]  p0_lane, p1_lane;
    reg [7:0]  e_shift;
    begin
      Lr = sc + K - 1;
      L  = ((Lr + 3) / 4) * 4;
      err0 = errors;
      nreads = 0;
      exp_reads = sr * K * ((Lr + 3) / 4);

      // Start: cfg valid with start_pass; pass_gap is combinational from cfg
      @(negedge clk);
      if (busy) begin
        $display("FAIL busy still high before start (K=%0d sr=%0d sc=%0d)", K, sr, sc);
        errors = errors + 1;
      end
      cfg_K = K; cfg_rows = sr; cfg_cols = sc; cfg_R0 = R0; cfg_C0 = C0;
      start_pass = 1'b1;
      #1;
      if (pass_gap !== L - K) begin
        $display("FAIL pass_gap K=%0d sc=%0d: got %0d, exp %0d", K, sc, pass_gap, L - K);
        errors = errors + 1;
      end
      @(posedge clk);
      // cycle u = 1 starts here; scramble cfg (must have been latched)
      @(negedge clk);
      start_pass = 1'b0;
      cfg_K = $random(seed); cfg_rows = $random(seed); cfg_cols = $random(seed);
      cfg_R0 = $random(seed); cfg_C0 = $random(seed);

      p0_en = 1'b0; p1_en = 1'b0; p0_lane = 3'd0; p1_lane = 3'd4;
      last_u = K * L + 7 + 4;          // last shift of lane 7 is at u = K*L-1 + 7 + 4
      for (u = 1; u <= last_u + 2; u = u + 1) begin
        // we are in the middle of cycle u
        exp_read(u, 0, K, L, Lr, R0, C0, sr);
        if (e_cnt > 1) begin
          $display("FAIL model: %0d port-A reads in one cycle", e_cnt); errors = errors + 1;
        end
        if (rd0_en !== e_en || (e_en && (rd0_unit !== e_unit || rd0_addr !== e_addr))) begin
          $display("FAIL rd0 K=%0d sr=%0d sc=%0d R0=%0d C0=%0d u=%0d: got en=%b unit=%b addr=%03x, exp en=%b unit=%b addr=%03x",
                   K, sr, sc, R0, C0, u, rd0_en, rd0_unit, rd0_addr, e_en, e_unit, e_addr);
          errors = errors + 1;
        end
        if (ld0_en !== p0_en || (p0_en && ld0_row !== p0_lane)) begin
          $display("FAIL ld0 K=%0d sr=%0d sc=%0d u=%0d: got en=%b row=%0d, exp en=%b row=%0d",
                   K, sr, sc, u, ld0_en, ld0_row, p0_en, p0_lane);
          errors = errors + 1;
        end
        if (e_en) nreads = nreads + 1;
        p0_en = e_en; p0_lane = e_lane;

        exp_read(u, 4, K, L, Lr, R0, C0, sr);
        if (e_cnt > 1) begin
          $display("FAIL model: %0d port-B reads in one cycle", e_cnt); errors = errors + 1;
        end
        if (rd1_en !== e_en || (e_en && (rd1_unit !== e_unit || rd1_addr !== e_addr))) begin
          $display("FAIL rd1 K=%0d sr=%0d sc=%0d R0=%0d C0=%0d u=%0d: got en=%b unit=%b addr=%03x, exp en=%b unit=%b addr=%03x",
                   K, sr, sc, R0, C0, u, rd1_en, rd1_unit, rd1_addr, e_en, e_unit, e_addr);
          errors = errors + 1;
        end
        if (ld1_en !== p1_en || (p1_en && ld1_row !== p1_lane)) begin
          $display("FAIL ld1 K=%0d sr=%0d sc=%0d u=%0d: got en=%b row=%0d, exp en=%b row=%0d",
                   K, sr, sc, u, ld1_en, ld1_row, p1_en, p1_lane);
          errors = errors + 1;
        end
        if (e_en) nreads = nreads + 1;
        p1_en = e_en; p1_lane = e_lane;

        e_shift = 8'd0;
        for (r = 0; r < sr; r = r + 1) begin
          n = u - 4 - r;
          if (n >= 0 && n < K * L && (n % L) < Lr) e_shift[r] = 1'b1;
        end
        if (shift_en !== e_shift) begin
          $display("FAIL shift_en K=%0d sr=%0d sc=%0d u=%0d: got %b, exp %b",
                   K, sr, sc, u, shift_en, e_shift);
          errors = errors + 1;
        end

        // busy must cover the start cycle and every cycle with output activity
        if ((u == 1 || p0_en || p1_en || ld0_en || ld1_en || e_shift != 8'd0) && !busy) begin
          $display("FAIL busy low during activity K=%0d sr=%0d sc=%0d u=%0d", K, sr, sc, u);
          errors = errors + 1;
        end
        @(negedge clk);
      end
      if (busy) begin
        $display("FAIL busy still high after pass K=%0d sr=%0d sc=%0d", K, sr, sc);
        errors = errors + 1;
      end
      if (nreads !== exp_reads) begin
        $display("FAIL K=%0d sr=%0d sc=%0d: %0d reads, expected %0d", K, sr, sc, nreads, exp_reads);
        errors = errors + 1;
      end
      passes = passes + 1;
      if (errors != err0)
        $display("FAIL pass K=%0d sr=%0d sc=%0d R0=%0d C0=%0d", K, sr, sc, R0, C0);
    end
  endtask

  integer K, sr, sc, pos, R0, C0, S;

  initial begin
    #3;
    if (rd0_en !== 1'b0 || rd1_en !== 1'b0 || ld0_en !== 1'b0 || ld1_en !== 1'b0 ||
        shift_en !== 8'd0 || busy !== 1'b0) begin
      $display("FAIL reset: outputs not idle while rst_n == 0");
      errors = errors + 1;
    end
    @(negedge clk);
    rst_n = 1'b1;

    // Sweep. Tile positions keep every read inside a legal N = 64 image:
    //   pos 0: R0=0,  C0=0      pos 1: R0=24, C0=32 (rows cross 32)
    //   pos 2: R0=48 - ..., C0 = last legal column origin for this (K, sc) on N = 64
    //   pos 3: R0 = 64 - (sr + K - 1) rounded down to a multiple of 8 (last rows)
    for (K = 2; K <= 16; K = K + 1)
      for (sr = 1; sr <= 8; sr = sr + 1)
        for (sc = 1; sc <= 8; sc = sc + 1)
          for (pos = 0; pos < 4; pos = pos + 1) begin
            S = 64 - K + 1;                       // outputs per row/col for N = 64
            case (pos)
              0: begin R0 = 0;  C0 = 0;  end
              1: begin R0 = 24; C0 = 32; end
              2: begin R0 = 8;  C0 = ((S - sc) / 8) * 8; end
              default: begin R0 = ((S - sr) / 8) * 8; C0 = 16; end
            endcase
            if (R0 + sr + K - 1 <= 64 && C0 + sc + K - 1 <= 64)
              run_pass(K, sr, sc, R0, C0);
          end

    $display("tb_image_reader: %0d passes checked cycle by cycle", passes);
    if (errors == 0) $display("tb_image_reader: ALL TESTS PASSED");
    else             $display("tb_image_reader: FAILED with %0d errors", errors);
    $finish;
  end

endmodule
