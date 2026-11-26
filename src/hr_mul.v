// hr_mul.v: the slice's four int8 multipliers (the hr.slice/1 interface specification section 1, MULS = 4).
//
// Why four 9x9 and not one 17x17: `ID` reports MULS = 4 and the design rule is "no dead hardware
// to justify the ID byte", so the four multipliers must be the real thing. hr_mul9 is a signed 9x9
// multiplier: int8 x int8 fits in it directly and the ninth bit lets an unsigned byte (0..255) pass
// as a non-negative 9-bit value, which is what lets four of them form one 17x17 signed product in
// hr_mul17 by the schoolbook split A = ah*2^8 + al (ah signed 9-bit, al unsigned 8-bit):
//
//   A*B = ah*bh*2^16 + (ah*bl + al*bh)*2^8 + al*bl
//
// Every multiplication in the slice goes through this one hr_mul17 (the core keeps one operand
// register pair in front of it and consumes the product the next cycle):
//   DOT8     X[i] * row[r][i]                               (4.2)
//   requant  A[r] * M as A_lo16 * M + ((A_hi8 << 8) * M) << 8  (4.3, two passes)
//   SOFTMAX  d * K, then e[i] * Rc                           (4.5)
//   RMSNORM  X[i]^2, X[i] * g[i], then (X*g) * inv as two passes over inv's 16 + 9 bits (4.6)
// The ternary weights of TMV need no multiplier (a trit is +x, -x or 0).
//
// Plain `*` on signed operands: yosys infers the multiplier for sky130 and for ice40 alike (no
// technology cells in the RTL, for portability).
`default_nettype none

/* verilator lint_off DECLFILENAME */
module hr_mul9 (
    input  wire signed [8:0]  a,
    input  wire signed [8:0]  b,
    output wire signed [17:0] p
);
  assign p = a * b;
endmodule

// 17 x 17 signed -> 34-bit signed product from four hr_mul9.
module hr_mul17 (
    input  wire [16:0] a,
    input  wire [16:0] b,
    output wire [33:0] p
);
  wire signed [8:0] ah = a[16:8];
  wire signed [8:0] al = {1'b0, a[7:0]};
  wire signed [8:0] bh = b[16:8];
  wire signed [8:0] bl = {1'b0, b[7:0]};

  wire signed [17:0] p_hh, p_hl, p_lh, p_ll;
  hr_mul9 m_hh (.a(ah), .b(bh), .p(p_hh));
  hr_mul9 m_hl (.a(ah), .b(bl), .p(p_hl));
  hr_mul9 m_lh (.a(al), .b(bh), .p(p_lh));
  hr_mul9 m_ll (.a(al), .b(bl), .p(p_ll));

  wire signed [33:0] s_hh = {{16{p_hh[17]}}, p_hh};
  wire signed [33:0] s_hl = {{16{p_hl[17]}}, p_hl};
  wire signed [33:0] s_lh = {{16{p_lh[17]}}, p_lh};
  wire signed [33:0] s_ll = {{16{p_ll[17]}}, p_ll};

  assign p = (s_hh <<< 16) + ((s_hl + s_lh) <<< 8) + s_ll;
endmodule
