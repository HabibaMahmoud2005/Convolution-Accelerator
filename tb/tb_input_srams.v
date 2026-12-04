// tb_input_srams.v - Unit testbench for kernel_sram & image_sram using PDK SRAM models
//
// Verifies:
//   - kernel_sram (1 KB): full 64-word write/readback + partial byte write masks (wr_mask)
//   - image_sram  (4 KB): Unit 0 (rows 0..31) & Unit 1 (rows 32..63) write/readback,
//     simultaneous dual-port reads (same unit & cross-unit), unit switching on consecutive cycles.
`timescale 1ns/1ps

module tb_input_srams;
  reg         clk = 1'b0;
  reg         rst_n = 1'b0;

  // kernel_sram signals
  reg         k_wr_en = 1'b0;
  reg  [7:0]  k_wr_addr = 8'd0;
  reg  [31:0] k_wr_data = 32'd0;
  reg  [3:0]  k_wr_mask = 4'hF;
  reg         k_rd_en = 1'b0;
  reg  [7:0]  k_rd_addr = 8'd0;
  wire [31:0] k_rd_data;

  kernel_sram u_ksram (
    .clk     (clk),
    .wr_en   (k_wr_en),
    .wr_addr (k_wr_addr),
    .wr_data (k_wr_data),
    .wr_mask (k_wr_mask),
    .rd_en   (k_rd_en),
    .rd_addr (k_rd_addr),
    .rd_data (k_rd_data)
  );

  // image_sram signals
  reg         i_wr_en = 1'b0;
  reg         i_wr_unit = 1'b0;
  reg  [8:0]  i_wr_addr = 9'd0;
  reg  [31:0] i_wr_data = 32'd0;
  reg  [3:0]  i_wr_mask = 4'hF;
  reg         i_rd0_en = 1'b0;
  reg         i_rd0_unit = 1'b0;
  reg  [8:0]  i_rd0_addr = 9'd0;
  wire [31:0] i_rd0_data;
  reg         i_rd1_en = 1'b0;
  reg         i_rd1_unit = 1'b0;
  reg  [8:0]  i_rd1_addr = 9'd0;
  wire [31:0] i_rd1_data;

  image_sram u_isram (
    .clk      (clk),
    .rst_n    (rst_n),
    .wr_en    (i_wr_en),
    .wr_unit  (i_wr_unit),
    .wr_addr  (i_wr_addr),
    .wr_data  (i_wr_data),
    .wr_mask  (i_wr_mask),
    .rd0_en   (i_rd0_en),
    .rd0_unit (i_rd0_unit),
    .rd0_addr (i_rd0_addr),
    .rd0_data (i_rd0_data),
    .rd1_en   (i_rd1_en),
    .rd1_unit (i_rd1_unit),
    .rd1_addr (i_rd1_addr),
    .rd1_data (i_rd1_data)
  );

  always #5 clk = ~clk;

  integer errors = 0;
  integer a, r;
  reg [31:0] exp0, exp1;

  initial begin
    #3;
    @(negedge clk);
    rst_n = 1'b1;

    // 1. Write 64 words to kernel_sram, then read back
    for (a = 0; a < 64; a = a + 1) begin
      @(negedge clk);
      k_wr_en   = 1'b1;
      k_wr_addr = a[7:0];
      k_wr_data = 32'hA000_0000 ^ (a * 32'h0103_0507);
      k_wr_mask = 4'hF;
      @(posedge clk); #1;
    end
    @(negedge clk); k_wr_en = 1'b0;

    // Partial write mask test on addr 5
    @(negedge clk);
    k_wr_en   = 1'b1;
    k_wr_addr = 8'd5;
    k_wr_data = 32'h1122_3344;
    k_wr_mask = 4'b0101; // overwrite bytes 0 and 2 only
    @(posedge clk); #1;
    @(negedge clk); k_wr_en = 1'b0;

    for (a = 0; a < 64; a = a + 1) begin
      @(negedge clk);
      k_rd_en   = 1'b1;
      k_rd_addr = a[7:0];
      @(posedge clk); // OpenRAM latches addr on posedge; wait past negedge+DELAY=3ns
      @(negedge clk); #4;
      exp0 = 32'hA000_0000 ^ (a * 32'h0103_0507);
      if (a == 5) exp0 = {exp0[31:24], 8'h22, exp0[15:8], 8'h44};
      if (k_rd_data !== exp0) begin
        $display("FAIL kernel_sram addr=%0d: got %08x, exp %08x", a, k_rd_data, exp0);
        errors = errors + 1;
      end
    end
    @(negedge clk); k_rd_en = 1'b0;

    // 2. Write image_sram across Unit 0 (rows 0..31) and Unit 1 (rows 32..63)
    for (r = 0; r < 64; r = r + 1) begin
      for (a = 0; a < 4; a = a + 1) begin
        @(negedge clk);
        i_wr_en   = 1'b1;
        i_wr_unit = r[5];
        i_wr_addr = {r[4:0], a[3:0]};
        i_wr_data = {r[7:0], a[7:0], (r[7:0] ^ 8'h55), (a[7:0] + 8'h11)};
        i_wr_mask = 4'hF;
        @(posedge clk); #1;
      end
    end
    @(negedge clk); i_wr_en = 1'b0;

    // 3. Dual-port simultaneous reads:
    //    (a) Cross-unit: Port A reads Unit 0 row 31, Port B reads Unit 1 row 32
    //    (b) Same-unit:  Port A reads Unit 1 row 63, Port B reads Unit 1 row 40
    //    (c) Back-to-back unit switch on Port A & Port B
    @(negedge clk);
    i_rd0_en = 1'b1; i_rd0_unit = 1'b0; i_rd0_addr = {5'd31, 4'd2};
    i_rd1_en = 1'b1; i_rd1_unit = 1'b1; i_rd1_addr = {5'd0,  4'd3}; // row 32
    @(posedge clk); @(negedge clk); #4;
    exp0 = {8'd31, 8'd2, (8'd31 ^ 8'h55), 8'd2 + 8'h11};
    exp1 = {8'd32, 8'd3, (8'd32 ^ 8'h55), 8'd3 + 8'h11};
    if (i_rd0_data !== exp0 || i_rd1_data !== exp1) begin
      $display("FAIL cross-unit read: got (%08x, %08x), exp (%08x, %08x)",
               i_rd0_data, i_rd1_data, exp0, exp1);
      errors = errors + 1;
    end

    @(negedge clk);
    i_rd0_en = 1'b1; i_rd0_unit = 1'b1; i_rd0_addr = {5'd31, 4'd1}; // row 63
    i_rd1_en = 1'b1; i_rd1_unit = 1'b1; i_rd1_addr = {5'd8,  4'd0}; // row 40
    @(posedge clk); @(negedge clk); #4;
    exp0 = {8'd63, 8'd1, (8'd63 ^ 8'h55), 8'd1 + 8'h11};
    exp1 = {8'd40, 8'd0, (8'd40 ^ 8'h55), 8'd0 + 8'h11};
    if (i_rd0_data !== exp0 || i_rd1_data !== exp1) begin
      $display("FAIL same-unit dual read: got (%08x, %08x), exp (%08x, %08x)",
               i_rd0_data, i_rd1_data, exp0, exp1);
      errors = errors + 1;
    end

    @(negedge clk);
    i_rd0_en = 1'b1; i_rd0_unit = 1'b0; i_rd0_addr = {5'd0,  4'd0}; // row 0
    i_rd1_en = 1'b1; i_rd1_unit = 1'b0; i_rd1_addr = {5'd15, 4'd2}; // row 15
    @(posedge clk); @(negedge clk); #4;
    exp0 = {8'd0,  8'd0, (8'd0  ^ 8'h55), 8'd0 + 8'h11};
    exp1 = {8'd15, 8'd2, (8'd15 ^ 8'h55), 8'd2 + 8'h11};
    if (i_rd0_data !== exp0 || i_rd1_data !== exp1) begin
      $display("FAIL unit-switch read: got (%08x, %08x), exp (%08x, %08x)",
               i_rd0_data, i_rd1_data, exp0, exp1);
      errors = errors + 1;
    end

    // 4. Max address 9'h1FF (row 31 word 15 in Unit 0, row 63 word 15 in Unit 1) + consecutive write-then-read
    @(negedge clk);
    i_rd0_en = 1'b0; i_rd1_en = 1'b0;
    i_wr_en = 1'b1; i_wr_unit = 1'b0; i_wr_addr = 9'h1FF; i_wr_data = 32'hFACE_1010; i_wr_mask = 4'hF;
    @(posedge clk); #1;
    @(negedge clk);
    i_wr_en = 1'b1; i_wr_unit = 1'b1; i_wr_addr = 9'h1FF; i_wr_data = 32'hBEEF_2020; i_wr_mask = 4'hF;
    @(posedge clk); #1;
    // Immediately read both on the very next cycle
    @(negedge clk);
    i_wr_en = 1'b0;
    i_rd0_en = 1'b1; i_rd0_unit = 1'b0; i_rd0_addr = 9'h1FF;
    i_rd1_en = 1'b1; i_rd1_unit = 1'b1; i_rd1_addr = 9'h1FF;
    @(posedge clk); @(negedge clk); #4;
    if (i_rd0_data !== 32'hFACE_1010 || i_rd1_data !== 32'hBEEF_2020) begin
      $display("FAIL max addr 9'h1FF write-then-read: got (%08x, %08x), exp (face1010, beef2020)",
               i_rd0_data, i_rd1_data);
      errors = errors + 1;
    end

    if (errors == 0) begin
      $display("tb_input_srams: ALL TESTS PASSED");
    end else begin
      $display("tb_input_srams: FAILED with %0d errors", errors);
    end
    $finish;
  end

endmodule
