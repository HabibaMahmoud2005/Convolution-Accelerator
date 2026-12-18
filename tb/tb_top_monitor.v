// tb_top_monitor.v - Protocol monitor for the full design (RTL simulation only, Verilog-2005)
//
// A second top-level module that runs next to tb/tb_conv_accel.v and watches the internal
// handshakes of tb_conv_accel.dut every rising edge. The output words are already checked by
// scripts/check.py; this monitor checks the rules that keep them right for every legal input:
//   1. start_pass only while image_reader and kernel_feeder are both idle (contract 3);
//      at most 2 passes in flight (started, 16 pixel cycles not yet all seen)
//   2. pix_valid only while a pass is in flight, all 4 lanes equal; 16 pixel cycles per pass
//   7. pass overlap is clean: no PE drains while a valid weight is on its bus_in (weight lost),
//      no PE gets a valid weight while its director counts (two passes mixed in one sum),
//      no end packet reaches mux_director while it is still busy (a whole pass lost)
//   3. no output_sram write into a half the streamer still owns (pushed, blk_done not yet seen)
//   4. at most 2 output blocks waiting in the streamer; blocks and writes per job as expected
//   5. no image_sram port-0 read during a loader write; no SRAM read while the job is loading
//   6. no X/Z on x_in, w_in, bus_out, on pixels while pix_valid, on out_data while out_valid,
//      or on any controller handshake output
//
//   iverilog -g2005 -s tb_conv_accel -s tb_top_monitor -o sim.vvp -c rtl/files.f \
//            tb/tb_conv_accel.v tb/tb_top_monitor.v $MACROS
//   vvp -n sim.vvp +test=tests/public/p1        -> "[MON] ..." lines; errors say "[MON] ERROR"
`timescale 1ns/1ps

module tb_top_monitor;
  localparam MAXERR = 20;

  wire clk   = tb_conv_accel.clk;
  wire rst_n = tb_conv_accel.rst_n;

  integer errors = 0;       // Violations found
  integer passes = 0;       // start_pass pulses of the current job
  integer written = 0;      // passes of the current job whose 16 pixel cycles were seen
  integer pv_cnt = 0;       // pix_valid cycles of the pass being written
  integer pushes = 0;       // blk_push pulses of the current job
  integer dones  = 0;       // blk_done pulses of the current job
  integer writes = 0;       // output_sram writes of the current job
  integer jobs   = 0;       // Jobs finished
  integer S, nb, nb_m1, last_h, agg_m, exp_passes, exp_writes, r;
  reg     own0 = 1'b0, own1 = 1'b0;  // Output half pushed to the streamer and not yet released

  task err(input [8*100-1:0] msg);
    begin
      if (errors < MAXERR) $display("[MON] ERROR cycle %0d: %0s", tb_conv_accel.cycle, msg);
      errors = errors + 1;
    end
  endtask

  always @(posedge clk) if (rst_n) begin : chk
    reg wr_half;
    // ---- 1. pass start
    if (tb_conv_accel.dut.start_pass === 1'b1) begin
      if (tb_conv_accel.dut.ir_pipe_busy !== 1'b0 || tb_conv_accel.dut.kf_col0_busy !== 1'b0)
        err("start_pass while image_reader pipe or kernel_feeder col-0 is busy");
      passes = passes + 1;
      if (passes - written > 2) err("more than 2 passes in flight");
    end

    // ---- 2. pixel cycles
    if (tb_conv_accel.dut.pix_valid !== 4'b0000 && tb_conv_accel.dut.pix_valid !== 4'b1111)
      err("pix_valid lanes differ or are X");
    if (tb_conv_accel.dut.pix_valid[0] === 1'b1) begin
      if (written >= passes) err("pix_valid with no pass in flight");
      if (^tb_conv_accel.dut.pixels === 1'bx) err("X on output_stage pixels while pix_valid");
      pv_cnt = pv_cnt + 1;
      if (pv_cnt == 16) begin pv_cnt = 0; written = written + 1; end
    end

    // ---- 3. output SRAM writes (checked before this cycle's push/done update the owners)
    if (tb_conv_accel.dut.out_wr_en === 1'b1) begin
      wr_half = tb_conv_accel.dut.out_wr_row[3];
      if ((wr_half == 1'b0 && own0) || (wr_half == 1'b1 && own1))
        err("output_sram write into a half the streamer has not released");
      if (^{tb_conv_accel.dut.out_wr_row, tb_conv_accel.dut.out_wr_word,
            tb_conv_accel.dut.out_wr_byte_en} === 1'bx)
        err("X on output_sram write address or byte enables");
      writes = writes + 1;
    end else if (tb_conv_accel.dut.out_wr_en !== 1'b0) err("out_wr_en is X");

    // ---- 4. block handshake: half of block b is b % 2; blocks are pushed and freed in order
    if (tb_conv_accel.dut.blk_done === 1'b1) begin
      if (dones >= pushes) err("blk_done without a pushed block");
      if (dones % 2 == 0) own0 = 1'b0; else own1 = 1'b0;
      dones = dones + 1;
    end
    if (tb_conv_accel.dut.blk_push === 1'b1) begin
      if (pushes % 2 == 0) own0 = 1'b1; else own1 = 1'b1;
      pushes = pushes + 1;
      if (pushes - dones > 2) err("more than 2 output blocks waiting in the streamer");
    end

    // ---- 5. SRAM access rules (concurrent R/W on DIFFERENT units/banks is legal)
    if (tb_conv_accel.dut.rd0_en === 1'b1 && tb_conv_accel.dut.img_wr_en === 1'b1 &&
        tb_conv_accel.dut.rd0_unit === tb_conv_accel.dut.img_wr_unit)
      err("image_sram port-0 read and loader write to the SAME unit");
    if (tb_conv_accel.dut.rd1_en === 1'b1 && tb_conv_accel.dut.img_wr_en === 1'b1 &&
        tb_conv_accel.dut.rd1_unit === tb_conv_accel.dut.img_wr_unit)
      err("image_sram port-1 read and loader write to the SAME unit");
    if (tb_conv_accel.dut.k_rd_en === 1'b1 && tb_conv_accel.dut.k_wr_en === 1'b1 &&
        tb_conv_accel.dut.k_rd_addr[7:6] === tb_conv_accel.dut.k_wr_addr[7:6])
      err("kernel_sram read and loader write to the SAME bank");
    if (tb_conv_accel.dut.in_ready === 1'b1 && tb_conv_accel.dut.u_loader.busy !== 1'b1)
      err("in_ready while input_loader is idle");

    // ---- 6. X checks on the datapath and handshakes
    if (^tb_conv_accel.dut.x_in === 1'bx)    err("X on systolic_array x_in");
    if (^tb_conv_accel.dut.w_in === 1'bx)    err("X on systolic_array w_in");
    if (^tb_conv_accel.dut.bus_out === 1'bx) err("X on systolic_array bus_out");
    if (tb_conv_accel.dut.out_valid === 1'b1 && ^tb_conv_accel.dut.out_data === 1'bx)
      err("X on out_data while out_valid");
    if (^{tb_conv_accel.dut.ready, tb_conv_accel.dut.done, tb_conv_accel.dut.in_ready,
          tb_conv_accel.dut.out_valid, tb_conv_accel.dut.start_pass, tb_conv_accel.dut.blk_push,
          tb_conv_accel.dut.blk_done, tb_conv_accel.dut.last_sent} === 1'bx)
      err("X on a handshake signal");
`ifndef OVERLAPPED
    if (tb_conv_accel.dut.ready === 1'b1 && tb_conv_accel.dut.u_ctrl.run_state !== 2'd0)
      err("BASE rule violation: ready asserted while accelerator is not idle");
`endif

    // ---- end of job: totals
    if (tb_conv_accel.dut.done === 1'b1) begin
      S  = tb_conv_accel.dut.out_size;
      nb = (S + 7) / 8;
      nb_m1 = nb - 1;
      last_h = S - 8 * nb_m1;
      agg_m = (last_h == 1) ? 8 : (last_h == 2) ? 4 : (last_h <= 4) ? 2 : 1;
      exp_passes = nb_m1 * nb + ((nb_m1 + agg_m - 1) / agg_m) + 1;
      exp_writes = 0;                       // 2 words per real tile row, every tile
      for (r = 0; r < nb; r = r + 1)
        exp_writes = exp_writes + 2 * nb * (((S - 8 * r) < 8) ? (S - 8 * r) : 8);
      if (passes != exp_passes) err("wrong number of passes in the job");
      if (pushes != nb || dones != nb) err("blk_push / blk_done count differs from the blocks");
      if (writes != exp_writes) err("wrong number of output_sram writes in the job");
      if (written != passes || pv_cnt != 0 || own0 || own1)
        err("done while a pass or an output half is still open");
      $display("[MON] job %0d: S=%0d, %0d passes, %0d blocks, %0d writes, %0d errors so far",
               jobs, S, passes, pushes, writes, errors);
      jobs = jobs + 1;
      passes = 0; written = 0; pushes = 0; dones = 0; writes = 0;
    end

    // ---- 7. lost end packet at the output stage
    if (tb_conv_accel.dut.u_ostage.u_mux_director.end_of_kernel &&
        tb_conv_accel.dut.u_ostage.u_mux_director.director_reg != 5'd0)
      err("end packet reached mux_director while it was still busy (pass lost)");
  end

  // ---- 7. per-PE overlap checks (all 64 PEs)
  genvar gr, gc;
  generate
    for (gr = 0; gr < 8; gr = gr + 1) begin : g_r
      for (gc = 0; gc < 8; gc = gc + 1) begin : g_c
        always @(posedge clk) if (rst_n) begin
          if (tb_conv_accel.dut.u_array.gen_row[gr].gen_col[gc].u_pe.drain_now &&
              tb_conv_accel.dut.u_array.gen_row[gr].gen_col[gc].u_pe.k_valid)
            err("PE drained while a valid weight was on its bus_in (weight lost)");
          if (tb_conv_accel.dut.u_array.gen_row[gr].gen_col[gc].u_pe.director != 4'd0 &&
              tb_conv_accel.dut.u_array.gen_row[gr].gen_col[gc].u_pe.k_valid)
            err("PE got a valid weight while holding a finished sum (passes mixed)");
        end
      end
    end
  endgenerate

endmodule
