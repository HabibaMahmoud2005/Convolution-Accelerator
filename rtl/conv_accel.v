// conv_accel.v - top module of the convolution accelerator (Course Project)
//
// The port list below is fixed and is checked automatically: names, directions and widths
// must not change.
//
// Data path: input_loader -> kernel_sram / image_sram -> kernel_feeder / image_reader +
// row_feeder -> systolic_array (8x8, output-stationary) -> output_stage (M, s, round, clamp)
// -> output_sram (2 halves of 8 rows) -> output_streamer -> out_data. controller sequences
// the job: load, one pass per 8x8 output tile, output writes, done.
//
// Port meanings: see the Specification in the project handout.

module conv_accel (
  input         clk,              // clock, rising edge
  input         rst_n,            // asynchronous, active-low reset

  input  [6:0]  cfg_image_size,   // N
  input  [4:0]  cfg_kernel_size,  // K
  input  [7:0]  cfg_scale,        // M
  input  [4:0]  cfg_shift,        // s

  input         start,            // requests a job; held until accepted
  output        ready,            // a new job can be accepted
  output        done,             // one-cycle pulse after the last output word of a job

  input  [31:0] in_data,          // input word: 4 pixels, first pixel in bits 7:0
  input         in_valid,
  output        in_ready,

  output [31:0] out_data,         // output word: 4 pixels, first pixel in bits 7:0
  output        out_valid,
  input         out_ready
);

  // ---------------------------------------------------------------- input hold delays
  // Data/control inputs pass through 2 delay cells each (see hold_delay.v): fixes slow-corner
  // hold on the input-port -> first-register paths. A wire in RTL simulation.
  wire [6:0]  cfg_image_size_d;   // cfg_image_size after the hold delay
  wire [4:0]  cfg_kernel_size_d;  // cfg_kernel_size after the hold delay
  wire [7:0]  cfg_scale_d;        // cfg_scale after the hold delay
  wire [4:0]  cfg_shift_d;        // cfg_shift after the hold delay
  wire        start_d;            // start after the hold delay
  wire [31:0] in_data_d;          // in_data after the hold delay
  wire        in_valid_d;         // in_valid after the hold delay
  wire        out_ready_d;        // out_ready after the hold delay
  wire        rst_n_dly;          // rst_n after 2-cell removal-fix delay (dont_touch, fanout=1)
  wire        rst_n_d;            // rst_n root buffer output (free for OpenROAD fanout buffering)

  hold_delay #(.W(60), .STAGES(3)) u_hold_dly (
    .a({cfg_image_size,   cfg_kernel_size,   cfg_scale,   cfg_shift,   start,   in_data,   in_valid,   out_ready}),
    .y({cfg_image_size_d, cfg_kernel_size_d, cfg_scale_d, cfg_shift_d, start_d, in_data_d, in_valid_d, out_ready_d})
  );

  hold_delay #(.W(1), .STAGES(2)) u_rst_dly (
    .a(rst_n),
    .y(rst_n_dly)
  );

`ifdef SYNTHESIS
  // Separate normal (touchable) root buffer so OpenROAD builds the reset tree normally
  sky130_fd_sc_hd__buf_4 u_rst_root (.A(rst_n_dly), .X(rst_n_d));
`else
  assign rst_n_d = rst_n_dly;
`endif

  // ---------------------------------------------------------------- controller
  wire        start_load, load_base_unit, load_k_bank, allow_second_unit;
  wire        first_unit_done, load_done;
  wire [5:0]  rows_written;  // input_loader: image rows fully written (ring-buffer readiness)
  wire        ir_rd_busy;    // image_reader: an image SRAM read is pending
  wire        start_pass, pass_base_unit, pass_k_bank, array_clk_en, ir_busy, ir_pipe_busy, kf_busy, kf_col0_busy;
  wire [5:0]  pass_R0, pass_C0;
  wire [3:0]  pass_rows, pass_cols;
  wire [2:0]  pass_agg_h;
  wire [4:0]  job_K, job_s;
  wire [30:0] job_bias;
  wire [7:0]  job_M;
  wire [5:0]  out_size;
  wire        k_end0;
  wire        out_wr_en, blk_push, blk_done, last_sent;
  wire [3:0]  out_wr_row, out_wr_word, out_wr_byte_en;
  wire [3:0]  pix_valid;
  wire [31:0] pixels;

  controller u_ctrl (
    .clk(clk), .rst_n(rst_n_d),
    .cfg_image_size(cfg_image_size_d), .cfg_kernel_size(cfg_kernel_size_d),
    .cfg_scale(cfg_scale_d), .cfg_shift(cfg_shift_d),
    .start(start_d), .ready(ready), .done(done),
    .start_load(start_load), .load_base_unit(load_base_unit), .load_k_bank(load_k_bank),
    .allow_second_unit(allow_second_unit),
    .first_unit_done(first_unit_done), .load_done(load_done), .rows_written(rows_written),
    .start_pass(start_pass), .pass_R0(pass_R0), .pass_C0(pass_C0),
    .pass_rows(pass_rows), .pass_cols(pass_cols), .pass_agg_h(pass_agg_h), .job_K(job_K),
    .pass_base_unit(pass_base_unit), .pass_k_bank(pass_k_bank), .array_clk_en(array_clk_en),
    .ir_busy(ir_busy), .ir_pipe_busy(ir_pipe_busy), .ir_rd_busy(ir_rd_busy), .kf_col0_busy(kf_col0_busy), .k_end0(k_end0),
    .job_M(job_M), .job_s(job_s), .job_bias(job_bias), .pix_valid(pix_valid[0]),
    .out_wr_en(out_wr_en), .out_wr_row(out_wr_row), .out_wr_word(out_wr_word),
    .out_wr_byte_en(out_wr_byte_en),
    .out_size(out_size), .blk_push(blk_push), .blk_done(blk_done), .last_sent(last_sent)
  );

  // ---------------------------------------------------------------- input side
  wire        k_wr_en, img_wr_en, img_wr_unit;
  wire [7:0]  k_wr_addr;
  wire [8:0]  img_wr_addr;
  wire [31:0] k_wr_data, img_wr_data;

  // start_load = accept, so the loader samples the job's cfg_* on the accept edge itself
  input_loader u_loader (
    .clk(clk), .rst_n(rst_n_d),
    .start_load(start_load), .cfg_image_size(cfg_image_size_d), .cfg_kernel_size(cfg_kernel_size_d),
    .base_unit(load_base_unit), .k_bank(load_k_bank), .allow_second_unit(allow_second_unit),
    .in_data(in_data_d), .in_valid(in_valid_d), .in_ready(in_ready),
    .k_wr_en(k_wr_en), .k_wr_addr(k_wr_addr), .k_wr_data(k_wr_data),
    .img_wr_en(img_wr_en), .img_wr_unit(img_wr_unit), .img_wr_addr(img_wr_addr),
    .img_wr_data(img_wr_data),
    .kernel_done(), .first_unit_done(first_unit_done), .load_done(load_done),
    .rows_written(rows_written), .busy()
  );

  wire        k_rd_en;
  wire [7:0]  k_rd_addr;
  wire [31:0] k_rd_data;

  kernel_sram u_ksram (
    .clk(clk),
    .wr_en(k_wr_en), .wr_addr(k_wr_addr), .wr_data(k_wr_data), .wr_mask(4'hF),
    .rd_en(k_rd_en), .rd_addr(k_rd_addr), .rd_data(k_rd_data)
  );

  wire        rd0_en, rd0_unit, rd1_en, rd1_unit;
  wire [8:0]  rd0_addr, rd1_addr;
  wire [31:0] rd0_data, rd1_data;

  image_sram u_isram (
    .clk(clk), .rst_n(rst_n_d),
    .wr_en(img_wr_en), .wr_unit(img_wr_unit), .wr_addr(img_wr_addr), .wr_data(img_wr_data),
    .wr_mask(4'hF),
    .rd0_en(rd0_en), .rd0_unit(rd0_unit), .rd0_addr(rd0_addr), .rd0_data(rd0_data),
    .rd1_en(rd1_en), .rd1_unit(rd1_unit), .rd1_addr(rd1_addr), .rd1_data(rd1_data)
  );

  wire [4:0]  pass_gap;
  wire        ld0_en, ld1_en;
  wire [2:0]  ld0_row, ld1_row;
  wire [7:0]  shift_en;

  image_reader u_ireader (
    .clk(clk), .rst_n(rst_n_d), .start_pass(start_pass),
    .cfg_R0(pass_R0), .cfg_C0(pass_C0), .cfg_rows(pass_rows), .cfg_cols(pass_cols),
    .cfg_K(job_K), .cfg_base_unit(pass_base_unit), .cfg_agg_h(pass_agg_h), .pass_gap(pass_gap),
    .rd0_en(rd0_en), .rd0_unit(rd0_unit), .rd0_addr(rd0_addr),
    .rd1_en(rd1_en), .rd1_unit(rd1_unit), .rd1_addr(rd1_addr),
    .ld0_en(ld0_en), .ld0_row(ld0_row), .ld1_en(ld1_en), .ld1_row(ld1_row),
    .shift_en(shift_en), .busy(ir_busy), .pipe_busy(ir_pipe_busy), .rd_busy(ir_rd_busy)
  );

  wire [63:0]  x_in;

  row_feeder u_rfeeder (
    .clk(clk), .rst_n(rst_n_d),
    .ld0_en(ld0_en), .ld0_row(ld0_row), .ld0_data(rd0_data), .ld0_skip(2'd0),
    .ld1_en(ld1_en), .ld1_row(ld1_row), .ld1_data(rd1_data), .ld1_skip(2'd0),
    .shift_en(shift_en), .x_out(x_in)
  );

  wire [191:0] w_in;
  // Column-0 end packet {FF, valid=1, end=1, ...}: the last weight of a pass enters the array
  assign k_end0 = (w_in[23:16] == 8'hFF) && w_in[15] && w_in[14];

  kernel_feeder u_kfeeder (
    .clk(clk), .rst_n(rst_n_d), .start_pass(start_pass),
    .cfg_K(job_K), .cfg_gap(pass_gap), .cfg_active_cols(pass_cols), .cfg_k_bank(pass_k_bank),
    .k_rd_en(k_rd_en), .k_rd_addr(k_rd_addr), .k_rd_data(k_rd_data),
    .w_in(w_in), .busy(kf_busy), .col0_busy(kf_col0_busy)
  );

  // ---------------------------------------------------------------- systolic array
  // Self-clearing array drain countdown (no self-holding inflight feedback loop):
  // stays high while start_pass || kf_busy and for 31 cycles after kf_busy falls (covers the
  // full 24-cycle max drain latency of PE(0,7) after col-7 end packet with 7 cycles margin),
  // then unconditionally decrements to 0 so all array ICGs gate cleanly when idle.
  reg [4:0] array_drain_cnt;
  always @(posedge clk or negedge rst_n_d) begin
    if (!rst_n_d)
      array_drain_cnt <= 5'd0;
    else if (start_pass || kf_busy)
      array_drain_cnt <= 5'd31;
    else if (array_drain_cnt != 5'd0)
      array_drain_cnt <= array_drain_cnt - 5'd1;
  end
  wire array_clk_en_s = start_pass || kf_busy || (array_drain_cnt != 5'd0);

  wire [191:0] bus_out;

  systolic_array u_array (
    .clk(clk), .rst_n(rst_n_d), .pipe_en(array_clk_en_s),
    .x_in(x_in), .bus_in(w_in), .bus_out(bus_out)
  );

  // bus_out has array column 0 in [23:0]; output_stage expects column 0 (its col 1) in [191:168]
  wire [191:0] down_pass;
  genvar c;
  generate
    for (c = 0; c < 8; c = c + 1) begin : gen_rev
      assign down_pass[24*(7-c) +: 24] = bus_out[24*c +: 24];
    end
  endgenerate

  // ---------------------------------------------------------------- output side
  output_stage u_ostage (
    .clk(clk), .rst_n(rst_n_d),
    .cfg_scale(job_M), .cfg_shift(job_s), .cfg_bias(job_bias),
    .down_pass(down_pass), .pix_valid(pix_valid), .pixels(pixels)
  );

  wire        o_rd_en;
  wire [3:0]  o_rd_row, o_rd_word;
  wire [31:0] o_rd_data;

  output_sram u_osram (
    .clk(clk), .rst_n(rst_n_d),
    .wr_en(out_wr_en), .wr_row(out_wr_row), .wr_word(out_wr_word),
    .wr_pixels(pixels), .wr_byte_en(out_wr_byte_en),
    .rd_en(o_rd_en), .rd_row(o_rd_row), .rd_word(o_rd_word), .rd_data(o_rd_data), .rd_vld()
  );

  output_streamer u_ostream (
    .clk(clk), .rst_n(rst_n_d),
    .out_size(out_size), .blk_push(blk_push), .blk_done(blk_done), .last_sent(last_sent),
    .busy(),
    .rd_en(o_rd_en), .rd_row(o_rd_row), .rd_word(o_rd_word), .rd_data(o_rd_data),
    .out_data(out_data), .out_valid(out_valid), .out_ready(out_ready_d)
  );

endmodule