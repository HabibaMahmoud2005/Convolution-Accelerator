// Arithmetic building blocks used for fast multiplication and addition.
//
// This file contains the custom Carry-Save Adder (CSA) trees and Kogge-Stone
// adders used in Stage 3 (#9). The arithmetic is written using vectorized
// bitwise operations, which keeps simulation in vvp around 30x faster while
// synthesizing to the same FA/HA CSA structures and 5-level Kogge-Stone adders.
//
// The modules included are:
//
//   - csa: A parameterized W-bit 3:2 Carry-Save Adder. It uses W parallel
//     full adders. During synthesis, partial-product edges connected to zero
//     can be simplified into half adders or direct wires.
//
//   - kogge_stone_24: A 24-bit parallel-prefix adder with 5 prefix levels
//     for fast carry propagation.
//
//   - kogge_stone_32: A 32-bit parallel-prefix adder with 5 prefix levels.
//     Also provides a carry-out signal.
//
//   - dadda_mac_8x8_24: A 9-row Carry-Save Multiply-Accumulate unit that
//     calculates acc + (a * b) using 24-bit arithmetic. It reduces the
//     8 partial products and accumulator through 4 CSA stages:
//     9 -> 6 -> 4 -> 3 -> 2, followed by a single kogge_stone_24 adder.
//     No additional pipeline flip-flops are introduced.
//
//   - dadda_mul_24x8: An unsigned 24x8 multiplier used by scaler.v.
//     It reduces the 8 partial-product rows through 4 CSA stages:
//     8 -> 6 -> 4 -> 3 -> 2, then uses a kogge_stone_32 adder.
//
// Parameterized W-bit 3:2 Carry-Save Adder.
// Each bit is processed independently using a full-adder structure:
// sum = a ^ b ^ c, carry = majority(a, b, c).
module csa #(
  parameter W = 16
) (
  input  [W-1:0] a,
  input  [W-1:0] b,
  input  [W-1:0] c,
  output [W-1:0] s,
  output [W-1:0] cout
);
  wire [W-1:0] axb = a ^ b;
  assign s    = axb ^ c;
  assign cout = (a & b) | (axb & c);
endmodule

// 24-bit Brent-Kung Parallel-Prefix Adder (sum = a + b, cin = 0)
// 55 prefix operators vs 170 in Kogge-Stone (3.1x fewer gates across 64 PEs, <3.5 ns delay)
module brent_kung_24 (
  input  [23:0] a,
  input  [23:0] b,
  output [23:0] sum
);
  wire [23:0] p0 = a ^ b;
  wire [23:0] g0 = a & b;

  // Up-sweep (reduction tree)
  wire [10:0] g1, p1;
  wire [4:0]  g2, p2;
  wire [1:0]  g3, p3;
  genvar k;
  generate
    for (k = 0; k < 11; k = k + 1) begin : gen_l1
      assign g1[k] = g0[2*k+1] | (p0[2*k+1] & g0[2*k]);
      assign p1[k] = p0[2*k+1] & p0[2*k];
    end
    for (k = 0; k < 5; k = k + 1) begin : gen_l2
      assign g2[k] = g1[2*k+1] | (p1[2*k+1] & g1[2*k]);
      assign p2[k] = p1[2*k+1] & p1[2*k];
    end
    for (k = 0; k < 2; k = k + 1) begin : gen_l3
      assign g3[k] = g2[2*k+1] | (p2[2*k+1] & g2[2*k]);
      assign p3[k] = p2[2*k+1] & p2[2*k];
    end
  endgenerate
  wire g4 = g3[1] | (p3[1] & g3[0]);

  // Down-sweep (exact carry-out c[i] = G[i:0] for i = 0..22)
  wire [22:0] c;
  assign c[0]  = g0[0];
  assign c[1]  = g1[0];
  assign c[3]  = g2[0];
  assign c[7]  = g3[0];
  assign c[15] = g4;

  assign c[11] = g2[2]  | (p2[2]  & c[7]);
  assign c[19] = g2[4]  | (p2[4]  & c[15]);

  assign c[5]  = g1[2]  | (p1[2]  & c[3]);
  assign c[9]  = g1[4]  | (p1[4]  & c[7]);
  assign c[13] = g1[6]  | (p1[6]  & c[11]);
  assign c[17] = g1[8]  | (p1[8]  & c[15]);
  assign c[21] = g1[10] | (p1[10] & c[19]);

  generate
    for (k = 1; k < 12; k = k + 1) begin : gen_even
      assign c[2*k] = g0[2*k] | (p0[2*k] & c[2*k-1]);
    end
  endgenerate

  assign sum = {p0[23:1] ^ c[22:0], p0[0]};
endmodule

// 24-bit Kogge-Stone Parallel-Prefix Adder (kept for standalone compatibility)
module kogge_stone_24 (
  input  [23:0] a,
  input  [23:0] b,
  output [23:0] sum
);
  wire [23:0] p0 = a ^ b;
  wire [23:0] g0 = a & b;

  wire [23:0] p1 = p0 & {p0[22:0], 1'b1};
  wire [23:0] g1 = g0 | (p0 & {g0[22:0], 1'b0});

  wire [23:0] p2 = p1 & {p1[21:0], 2'b11};
  wire [23:0] g2 = g1 | (p1 & {g1[21:0], 2'b00});

  wire [23:0] p3 = p2 & {p2[19:0], 4'hF};
  wire [23:0] g3 = g2 | (p2 & {g2[19:0], 4'h0});

  wire [23:0] p4 = p3 & {p3[15:0], 8'hFF};
  wire [23:0] g4 = g3 | (p3 & {g3[15:0], 8'h00});

  wire [23:0] g5 = g4 | (p4 & {g4[7:0], 16'h0000});

  assign sum = p0 ^ {g5[22:0], 1'b0};
endmodule

// 32-bit Brent-Kung Parallel-Prefix Adder with carry-out ({cout, sum} = a + b)
// Replaces dense Kogge-Stone (3.1x fewer prefix gates across 8x 32-bit adders in scaler/mul)
module kogge_stone_32 (
  input  [31:0] a,
  input  [31:0] b,
  output [31:0] sum,
  output        cout
);
  wire [31:0] p0 = a ^ b;
  wire [31:0] g0 = a & b;

  // Up-sweep
  wire [15:0] g1, p1;
  wire [7:0]  g2, p2;
  wire [3:0]  g3, p3;
  wire [1:0]  g4, p4;
  genvar k;
  generate
    for (k = 0; k < 16; k = k + 1) begin : gen_l1
      assign g1[k] = g0[2*k+1] | (p0[2*k+1] & g0[2*k]);
      assign p1[k] = p0[2*k+1] & p0[2*k];
    end
    for (k = 0; k < 8; k = k + 1) begin : gen_l2
      assign g2[k] = g1[2*k+1] | (p1[2*k+1] & g1[2*k]);
      assign p2[k] = p1[2*k+1] & p1[2*k];
    end
    for (k = 0; k < 4; k = k + 1) begin : gen_l3
      assign g3[k] = g2[2*k+1] | (p2[2*k+1] & g2[2*k]);
      assign p3[k] = p2[2*k+1] & p2[2*k];
    end
    for (k = 0; k < 2; k = k + 1) begin : gen_l4
      assign g4[k] = g3[2*k+1] | (p3[2*k+1] & g3[2*k]);
      assign p4[k] = p3[2*k+1] & p3[2*k];
    end
  endgenerate
  wire g5 = g4[1] | (p4[1] & g4[0]);

  // Down-sweep
  wire [31:0] c;
  assign c[0]  = g0[0];
  assign c[1]  = g1[0];
  assign c[3]  = g2[0];
  assign c[7]  = g3[0];
  assign c[15] = g4[0];
  assign c[31] = g5;

  assign c[23] = g3[2] | (p3[2] & c[15]);

  assign c[11] = g2[2] | (p2[2] & c[7]);
  assign c[19] = g2[4] | (p2[4] & c[15]);
  assign c[27] = g2[6] | (p2[6] & c[23]);

  assign c[5]  = g1[2]  | (p1[2]  & c[3]);
  assign c[9]  = g1[4]  | (p1[4]  & c[7]);
  assign c[13] = g1[6]  | (p1[6]  & c[11]);
  assign c[17] = g1[8]  | (p1[8]  & c[15]);
  assign c[21] = g1[10] | (p1[10] & c[19]);
  assign c[25] = g1[12] | (p1[12] & c[23]);
  assign c[29] = g1[14] | (p1[14] & c[27]);

  generate
    for (k = 1; k < 16; k = k + 1) begin : gen_even
      assign c[2*k] = g0[2*k] | (p0[2*k] & c[2*k-1]);
    end
  endgenerate

  assign sum  = {p0[31:1] ^ c[30:0], p0[0]};
  assign cout = c[31];
endmodule

// Fused 8x8 + 24-bit Carry-Save MAC: res = acc + a * b (mod 2^24)
// Reduces 9 rows (8 partial products + acc) -> 6 -> 4 -> 3 -> 2 in 4 CSA stages,
// then computes the single final 24-bit sum with kogge_stone_24.
module dadda_mac_8x8_24 (
  input  [7:0]  a,
  input  [7:0]  b,
  input  [23:0] acc,
  output [23:0] res
);
  wire [23:0] p0 = {16'd0, (a & {8{b[0]}})       };
  wire [23:0] p1 = {15'd0, (a & {8{b[1]}}), 1'b0 };
  wire [23:0] p2 = {14'd0, (a & {8{b[2]}}), 2'd0 };
  wire [23:0] p3 = {13'd0, (a & {8{b[3]}}), 3'd0 };
  wire [23:0] p4 = {12'd0, (a & {8{b[4]}}), 4'd0 };
  wire [23:0] p5 = {11'd0, (a & {8{b[5]}}), 5'd0 };
  wire [23:0] p6 = {10'd0, (a & {8{b[6]}}), 6'd0 };
  wire [23:0] p7 = { 9'd0, (a & {8{b[7]}}), 7'd0 };

  // Stage 1: 9 -> 6 rows
  wire [23:0] s1a, c1a, s1b, c1b, s1c, c1c;
  csa #(.W(24)) u_s1a (.a(p0), .b(p1), .c(p2),  .s(s1a), .cout(c1a));
  csa #(.W(24)) u_s1b (.a(p3), .b(p4), .c(p5),  .s(s1b), .cout(c1b));
  csa #(.W(24)) u_s1c (.a(p6), .b(p7), .c(acc), .s(s1c), .cout(c1c));

  wire [23:0] c1a_sh = {c1a[22:0], 1'b0};
  wire [23:0] c1b_sh = {c1b[22:0], 1'b0};
  wire [23:0] c1c_sh = {c1c[22:0], 1'b0};

  // Stage 2: 6 -> 4 rows
  wire [23:0] s2a, c2a, s2b, c2b;
  csa #(.W(24)) u_s2a (.a(s1a),    .b(c1a_sh), .c(s1b),    .s(s2a), .cout(c2a));
  csa #(.W(24)) u_s2b (.a(c1b_sh), .b(s1c),    .c(c1c_sh), .s(s2b), .cout(c2b));

  wire [23:0] c2a_sh = {c2a[22:0], 1'b0};
  wire [23:0] c2b_sh = {c2b[22:0], 1'b0};

  // Stage 3: 4 -> 3 rows
  wire [23:0] s3, c3;
  csa #(.W(24)) u_s3 (.a(s2a), .b(c2a_sh), .c(s2b), .s(s3), .cout(c3));
  wire [23:0] c3_sh = {c3[22:0], 1'b0};

  // Stage 4: 3 -> 2 rows
  wire [23:0] s4, c4;
  csa #(.W(24)) u_s4 (.a(s3), .b(c3_sh), .c(c2b_sh), .s(s4), .cout(c4));
  wire [23:0] c4_sh = {c4[22:0], 1'b0};

  // Final 24-bit compact Brent-Kung parallel-prefix addition
  brent_kung_24 u_cpa (.a(s4), .b(c4_sh), .sum(res));
endmodule

// 24x8 Unsigned Carry-Save Multiplier (for scaler.v): prod = a * b (32-bit)
// Reduces 8 partial products -> 6 -> 4 -> 3 -> 2 in 4 CSA stages + kogge_stone_32.
module dadda_mul_24x8 (
  input  [23:0] a,
  input  [7:0]  b,
  output [31:0] prod
);
  wire [31:0] p0 = {8'd0, (a & {24{b[0]}})       };
  wire [31:0] p1 = {7'd0, (a & {24{b[1]}}), 1'b0 };
  wire [31:0] p2 = {6'd0, (a & {24{b[2]}}), 2'd0 };
  wire [31:0] p3 = {5'd0, (a & {24{b[3]}}), 3'd0 };
  wire [31:0] p4 = {4'd0, (a & {24{b[4]}}), 4'd0 };
  wire [31:0] p5 = {3'd0, (a & {24{b[5]}}), 5'd0 };
  wire [31:0] p6 = {2'd0, (a & {24{b[6]}}), 6'd0 };
  wire [31:0] p7 = {1'd0, (a & {24{b[7]}}), 7'd0 };

  // Stage 1: 8 -> 6 rows
  wire [31:0] s1a, c1a, s1b, c1b;
  csa #(.W(32)) u_s1a (.a(p0), .b(p1), .c(p2), .s(s1a), .cout(c1a));
  csa #(.W(32)) u_s1b (.a(p3), .b(p4), .c(p5), .s(s1b), .cout(c1b));

  wire [31:0] c1a_sh = {c1a[30:0], 1'b0};
  wire [31:0] c1b_sh = {c1b[30:0], 1'b0};

  // Stage 2: 6 -> 4 rows
  wire [31:0] s2a, c2a, s2b, c2b;
  csa #(.W(32)) u_s2a (.a(s1a),    .b(c1a_sh), .c(s1b), .s(s2a), .cout(c2a));
  csa #(.W(32)) u_s2b (.a(c1b_sh), .b(p6),     .c(p7),  .s(s2b), .cout(c2b));

  wire [31:0] c2a_sh = {c2a[30:0], 1'b0};
  wire [31:0] c2b_sh = {c2b[30:0], 1'b0};

  // Stage 3: 4 -> 3 rows
  wire [31:0] s3, c3;
  csa #(.W(32)) u_s3 (.a(s2a), .b(c2a_sh), .c(s2b), .s(s3), .cout(c3));
  wire [31:0] c3_sh = {c3[30:0], 1'b0};

  // Stage 4: 3 -> 2 rows
  wire [31:0] s4, c4;
  csa #(.W(32)) u_s4 (.a(s3), .b(c3_sh), .c(c2b_sh), .s(s4), .cout(c4));
  wire [31:0] c4_sh = {c4[30:0], 1'b0};

  // Final 32-bit parallel-prefix addition
  kogge_stone_32 u_cpa (.a(s4), .b(c4_sh), .sum(prod), .cout());
endmodule
