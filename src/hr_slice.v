// hr_slice.v: the Hey Robutler engine slice core, `hr.slice/1` v1.0. Section numbers below are those of
// the hr.slice/1 interface specification; docs/info.md states the same rules for users.
//
// WHAT IT IS. A byte-streamed engine: LANES = 8 accumulators of ACC = 24 wrapping bits, an int8
// buffer X of XCAP = 64 with its length XLEN, and eight commands (section 4) framed as opcode (SOF)
// + header + payload, answered by result bytes and exactly one status byte. Equality with the Rust
// model is at the transaction level (same bytes in, same bytes out); cycle counts are this file's own
// business and no test may depend on them.
//
// SHAPE. One sequential machine, one byte per clock at most, the smallest datapath that is exact:
//   - one 17x17 signed multiplier built from the four int8 multipliers `ID` reports (hr_mul17), with
//     one operand register pair (ma, mb) in front of it and its product P consumed the next cycle;
//   - one 24-bit adder for the accumulators (TMV adds +x/-x/0 per trit, DOT8 adds P);
//   - one 42-bit accumulator `pacc` for the wide products of 4.3 and 4.6, shifted right sequentially
//     (by 8 while the amount allows, then by 1) instead of a 42-bit barrel shifter;
//   - one restoring divider (31-bit dividend, 22-bit divisor) shared by the three exact divisions of
//     4.5 and 4.6 (floor(2^30/S), floor((ss<<8)/N), floor(2^24/r)) and one digit-by-digit isqrt;
//   - the X buffer behind hr_xmem with a one-cycle read latency (memories only via wrappers, for portability).
//   SOFTMAX recomputes e[i] in its third pass rather than storing 64 u16; RMSNORM computes ss, ms,
//   r and inv from X before its payload, stores the gains in a second 64-byte wrapper instance (G)
//   while they arrive, and produces y[i] afterwards. The gain store is forced by the framing rule
//   below (results only after the payload): y[i] depends on g[i], which arrives while the host keeps
//   OUT_READY low, so computing per gain byte would deadlock on the one-byte output register
//   (test_framing_softmax_rmsnorm covers this).
//
// FRAMING (3.1, 3.2 and the abandon rule), the rules that shape the control:
//   - A byte with SOF = 1 is always taken (IN_READY is raised for it in every busy state) and starts a
//     new command; a command not yet committed is abandoned with the abandon rule's fixed effect, applied in
//     ONE place below (search "ABANDON POINT"). A command commits when the host takes its status byte
//     ("COMMIT POINT"). An SOF at the very edge that takes the status byte counts as after it: the
//     command commits and the new one starts.
//   - A command ended by BAD_OP or BAD_LEN (`ended`) has, in the spec's terms, already sent its
//     status: an SOF applies no abandon effect to it, but it does discard that status
//     byte if the host has not taken it yet, like every queued output byte (the discard rule). After the
//     status is taken the slice drops bytes silently until the next SOF (S_DROP).
//   - Result bytes are produced only after the whole payload is consumed, never interleaved with it:
//     the host keeps OUT_READY low while it presents payload bytes, and a result parked in the output
//     register would otherwise hold IN_READY low against the next payload byte (deadlock).
//   - IN_READY for a SOF = 0 byte is low from the first result byte until the status byte is taken.
//   - A SOF = 0 byte while idle is dropped and sets ERR. ERR is sticky, set when a non-OK status is
//     PRODUCED, i.e. once the payload is complete ("ERR RULE" below), even if an SOF then
//     abandons the command before its status byte leaves; cleared by reset or by an ID that commits.
//   - BUSY is high from the opcode byte until the status byte is taken (also for BAD_OP/BAD_LEN; the
//     model's `busy()` is false in its Drop phase, a pin-level nuance that no byte can observe).
//   - NO_X, BAD_PARAM and the BAD_LEN checks are decided when the header is complete (the model's
//     `after_header`), so a zero-result command consumes its payload with no state change at all.
//
// STATE WRITES happen in place during a command (acc[r] per trit/product, X[i] per LOADX byte or per
// write-back element, XLEN at the last LOADX byte); the abandon rule is what makes that safe: an abandoned
// TMV/DOT8 zeroes every accumulator, an abandoned LOADX or WB command zeroes XLEN, and nothing else
// can observe a partially written command.
//
// CYCLE COST (approximate, for the report): TMV 6 cycles per weight byte (1 accept + 5 trits), DOT8 2
// per row byte, requant about 8 + S/8 + S%8 per lane, RAW 3 per lane, READX 1 per byte, SOFTMAX about
// 6N + 40, RMSNORM about 2N + 80 before the payload, 1 per gain byte, then about 7 + SH/8 + SH%8 per
// output byte.
`default_nettype none

module hr_slice (
    input  wire       clk,
    input  wire       rst,        // synchronous, active high (conditioned by the wrapper)
    input  wire [7:0] din,
    input  wire       in_valid,
    output wire       in_ready,
    input  wire       sof,
    output wire [7:0] dout,
    output wire       out_valid,
    input  wire       out_ready,
    output wire       busy,
    output wire       err
);
  // ---------------------------------------------------------------- constants (section 1, 3.2, 4)
  localparam [7:0] ID_VERSION = 8'h10;
  localparam [7:0] ID_LANES   = 8'd8;
  localparam [7:0] ID_XCAP    = 8'd64;
  localparam [7:0] ID_MULS    = 8'd4;
  localparam [7:0] ID_ACC     = 8'd24;

  localparam [2:0] OP_NOP = 3'd0, OP_ID = 3'd1, OP_LOADX = 3'd2, OP_READX = 3'd3,
                   OP_TMV = 3'd4, OP_DOT8 = 3'd5, OP_SOFTMAX = 3'd6, OP_RMSNORM = 3'd7;

  localparam [2:0] ST_OK = 3'd0, ST_BAD_OP = 3'd1, ST_BAD_LEN = 3'd2, ST_BAD_TRIT = 3'd3,
                   ST_BAD_PARAM = 3'd4, ST_NO_X = 3'd5;

  // flag bits of F (section 4)
  localparam F_RELU = 0, F_BIAS = 1, F_RAW = 2, F_KEEP = 3, F_CONT = 4, F_WB = 5, F_NOOUT = 6, F_RES = 7;

  // ---------------------------------------------------------------- states
  localparam [5:0]
    S_IDLE   = 6'd0,   // no command; a SOF = 0 byte is dropped and sets ERR
    S_DROP   = 6'd1,   // after BAD_OP / BAD_LEN status taken: drop bytes until the next SOF
    S_HDR    = 6'd2,   // collecting the fixed header
    S_HDRD   = 6'd3,   // header complete: checks, payload setup
    S_PUSHST = 6'd4,   // queue the status byte
    S_STAT   = 6'd5,   // status byte pending: wait for the host (commit point)
    S_ID     = 6'd6,   // ID result bytes
    S_LXP    = 6'd7,   // LOADX payload
    S_RXL    = 6'd8,   // READX: the XLEN byte
    S_RXO    = 6'd9,   // READX: X bytes
    S_TBIAS  = 6'd10,  // TMV bias payload
    S_TW     = 6'd11,  // TMV: wait for a weight byte
    S_TT     = 6'd12,  // TMV: one trit per cycle
    S_DW     = 6'd13,  // DOT8: wait for a row byte
    S_DM     = 6'd14,  // DOT8: accumulate the product
    S_OUTS   = 6'd15,  // TMV/DOT8 output stage dispatch (4.4)
    S_ZERO   = 6'd16,  // zero result bytes (NO_X, BAD_PARAM)
    S_RAW    = 6'd17,  // RAW: int24 per lane
    S_RQ0    = 6'd18,  // requant 4.3: A_lo16 * M
    S_RQ1    = 6'd19,  //              take P, A_hi8 << 8 * M
    S_RQ2    = 6'd20,  //              add P << 8
    S_RQ3    = 6'd21,  //              add the rounding term, start the shift
    S_RQ4    = 6'd22,  //              relu, clamp, output
    S_SHIFT  = 6'd23,  // shared: pacc >>> shamt, sequential
    S_DIV    = 6'd24,  // shared: restoring division
    S_SMX    = 6'd25,  // SOFTMAX pass 1: m = max X[i]
    S_SSA    = 6'd26,  // SOFTMAX pass 2: d * K
    S_SSB    = 6'd27,  //                 e[i], S += e[i]
    S_SDV    = 6'd28,  // SOFTMAX: Rc from the divider
    S_SOP    = 6'd29,  // SOFTMAX pass 3 prime (address 0)
    S_SOA    = 6'd30,  // SOFTMAX pass 3: d * K
    S_SOB    = 6'd31,  //                 e[i] * Rc
    S_SOC    = 6'd32,  //                 p[i], write-back, output
    S_RSA    = 6'd33,  // RMSNORM: X[i]^2
    S_RSB    = 6'd34,  //          ss += P
    S_RMS    = 6'd35,  //          ms = quotient + EPS, isqrt setup
    S_SQRT   = 6'd36,  //          isqrt iterations
    S_RSQD   = 6'd37,  //          2^24 / r setup
    S_RINV   = 6'd38,  //          inv from the divider
    S_RG     = 6'd39,  // RMSNORM: payload, one gain byte into G[i]
    S_RM1    = 6'd40,  //          xg = X * g; xg * inv_lo
    S_RM2    = 6'd41,  //          take P, xg * inv_hi
    S_RM3    = 6'd42,  //          add P << 16
    S_RRND   = 6'd43,  //          rounding term, start the shift
    S_RO     = 6'd44,  //          clamp, write-back, output
    S_RGP    = 6'd45,  // RMSNORM: payload done, prime address 0 of X and G
    S_RL0    = 6'd46;  //          X[i] * G[i]

  // ---------------------------------------------------------------- registers
  reg [5:0]  state;
  reg [2:0]  op;                 // the opcode of the command in progress
  reg [7:0]  h0, h1, h2, h3, h4; // header bytes
  reg [2:0]  hcnt, hneed;
  reg        ended;              // BAD_OP / BAD_LEN: status already "sent" (the abandon rule)
  reg [2:0]  st;                 // the status to report
  reg        zero_res;           // NO_X or BAD_PARAM: results are zeros, no state change
  reg        bad_trit;
  reg [6:0]  xlen;
  reg [23:0] acc [0:7];
  reg        err_r;
  reg        pdone;              // the ERR rule: the command's payload is complete, so its status is "produced"
  reg        o_valid;
  reg [7:0]  o_data;
  reg [6:0]  i;                  // element / byte index
  reg [2:0]  lane;
  reg [3:0]  g;                  // TMV group
  reg [2:0]  k;                  // TMV trit index
  reg [1:0]  b3;                 // byte index inside an int24
  reg [7:0]  w;                  // TMV weight byte, divided by 3 each trit
  reg [16:0] ma, mb;             // multiplier operands
  reg [41:0] pacc;               // wide product accumulator
  reg [5:0]  shamt;              // remaining right shift
  reg [5:0]  ret;                // state after S_SHIFT
  reg [7:0]  m;                  // SOFTMAX max
  reg [21:0] ssum;               // SOFTMAX S
  reg [15:0] rc;                 // SOFTMAX Rc
  reg [20:0] ss;                 // RMSNORM sum of squares
  reg [24:0] inv;                // RMSNORM inv
  reg [30:0] dq;                 // divider: dividend, then quotient
  reg [21:0] drem;               // divider remainder (< divisor)
  reg [21:0] dds;                // divisor
  reg [4:0]  dcnt;
  reg [5:0]  dret;               // state after S_DIV
  reg [22:0] sq_num, sq_one;     // isqrt
  reg [22:0] sq_res;             // the partial root reaches 2^22 before its last halving
  reg [3:0]  sq_cnt;
  reg [6:0]  zcnt;               // zero bytes left to emit
  reg        rd_ok;              // the byte in rdata is inside X[0..XLEN)

  // ---------------------------------------------------------------- derived fields
  wire [7:0]  fl    = (op == OP_SOFTMAX || op == OP_RMSNORM) ? h2 : h4;   // flags F
  wire [3:0]  rr    = h0[3:0];              // R (1..8) once checked
  wire [2:0]  rm1   = h0[2:0] - 3'd1;       // R - 1 in 3 bits (R = 8 -> 7)
  wire [15:0] mm    = {h2, h1};             // M
  wire [15:0] kk    = {h1, h0};             // K
  wire        last_i = (i == xlen - 7'd1);
  wire        busy_w = (state != S_IDLE) && (state != S_DROP);

  // G = ceil(XLEN / 5) (4.1), 0..13
  function [3:0] groups;
    input [6:0] n;
    integer t;
    begin
      groups = 4'd0;
      for (t = 0; t < 13; t = t + 1)
        if ({25'd0, n} > 5 * t) groups = t[3:0] + 4'd1;
    end
  endfunction
  wire [3:0] gcnt = groups(xlen);
  wire       last_g = (g == gcnt - 4'd1);

  // ---------------------------------------------------------------- output register
  wire out_fire = o_valid & out_ready;
  wire o_free   = ~o_valid | out_ready;
  assign dout      = o_data;
  assign out_valid = o_valid;
  assign busy      = busy_w;
  assign err       = err_r;

  // ---------------------------------------------------------------- input handshake
  // Payload / header states take any byte; every busy state takes a SOF byte (3.1: "an SOF byte is
  // always taken and abandons the pending output").
  wire want_in = (state == S_IDLE) || (state == S_DROP) || (state == S_HDR) || (state == S_LXP) ||
                 (state == S_TBIAS) || (state == S_TW) || (state == S_DW) || (state == S_RG);
  // Result bytes are produced only after the whole payload (see the file comment); every state that
  // pushes a byte is reached only once the command's payload is complete.
  // S_HDRD is the one cycle in which the header's checks decide the status of a zero-payload command
  // (BAD_LEN, NO_X, SOFTMAX); an SOF waits that cycle out so the ERR rule below sees the decision
  // (the ERR rule allows it: IN_READY may be low at any time; it only must not take a data byte while output is pending).
  assign in_ready = want_in | (busy_w & sof & (state != S_HDRD));
  wire in_fire = in_valid & in_ready;
  wire sof_fire = in_fire & sof;

  // ---------------------------------------------------------------- X buffer
  // Address presented in a state, data consumed in the next: each loop state prefetches the index
  // the following state needs (see the comments on S_TT, S_DM, S_RXO, S_SOC, S_RO).
  reg  [6:0] raddr;
  wire [7:0] rdata;
  reg        we;
  reg  [5:0] waddr;
  reg  [7:0] wdata;
  wire [7:0] xr = rd_ok ? rdata : 8'd0;     // X[i] for i >= XLEN reads as 0 (section 4)

  hr_xmem #(.AW(6), .DW(8)) u_x (
      .clk(clk), .rst(rst), .we(we), .waddr(waddr), .wdata(wdata), .raddr(raddr[5:0]), .rdata(rdata)
  );

  // The RMSNORM gain store G (4.6): written as the payload arrives (combinational write enable, so
  // the byte lands at the taking edge), read in step with X in the output loop.
  wire [7:0] gr;
  wire       we_g = (state == S_RG) & in_fire & ~zero_res;
  hr_xmem #(.AW(6), .DW(8)) u_g (
      .clk(clk), .rst(rst), .we(we_g), .waddr(i[5:0]), .wdata(din), .raddr(raddr[5:0]), .rdata(gr)
  );

  wire [6:0] g5  = {g, 2'b00} + {3'b000, g};          // 5 * g
  wire [6:0] g5n = {g + 4'd1, 2'b00} + {3'b000, g + 4'd1};
  wire [6:0] i_next_dot = last_i ? 7'd0 : i + 7'd1;   // DOT8: next row byte index (wraps per lane)

  always @(*) begin
    case (state)
      S_TW:   raddr = g5;                              // first trit of the next weight byte
      S_TT:   raddr = (k == 3'd4) ? ((lane == rm1) ? g5n : g5) : (g5 + {4'd0, k} + 7'd1);
      S_DM:   raddr = i_next_dot;
      S_SMX, S_SSB, S_RSB: raddr = last_i ? 7'd0 : i + 7'd1;   // the next element, or 0 for the next pass
      S_SOC, S_RO: raddr = i + 7'd1;                   // xr was consumed already; prefetch the next
      S_RXO:  raddr = o_free ? i + 7'd1 : i;           // hold i until the byte is pushed
      S_RGP, S_SOP, S_TBIAS: raddr = 7'd0;
      default: raddr = i;
    endcase
  end

  // ---------------------------------------------------------------- multiplier (the four int8 ones)
  wire [33:0] P;
  hr_mul17 u_mul (.a(ma), .b(mb), .p(P));

  // ---------------------------------------------------------------- EXP2 and e[i] (4.5)
  // t = d * K is in P[23:0]; q = t >> 12; j = (t >> 6) & 63; e = (q >= 16) ? 0 : EXP2[j] >> q.
  wire [11:0] sm_q = P[23:12];
  wire [5:0]  sm_j = P[11:6];
  wire [15:0] exp2_v;
  hr_exp2 u_exp2 (.j(sm_j), .v(exp2_v));
  wire [15:0] sm_e = (sm_q >= 12'd16) ? 16'd0 : (exp2_v >> sm_q[3:0]);
  // p = min(127, (e * Rc + 2^22) >> 23), e * Rc <= 2^30
  wire [31:0] sm_t = P[31:0] + 32'h0040_0000;
  wire [8:0]  sm_v = sm_t[31:23];
  wire [7:0]  sm_p = (sm_v > 9'd127) ? 8'd127 : {1'b0, sm_v[6:0]};
  // d = m - X[i], 0..255
  wire [8:0]  sm_dd = {m[7], m} - {xr[7], xr};
  wire [7:0]  sm_d  = sm_dd[7:0];

  // ---------------------------------------------------------------- TMV trit (4.1)
  // digit_0 = w mod 3, w / 3 = (w * 171) >> 9 (exact for w < 256), written as shift-adds.
  wire [15:0] w171 = {8'd0, w} + {7'd0, w, 1'b0} + {5'd0, w, 3'd0} + {3'd0, w, 5'd0} + {1'd0, w, 7'd0};
  wire [7:0]  w_q  = w171[15:8] >> 1;
  wire [8:0]  w_r9 = {1'b0, w} - ({w_q, 1'b0} + {1'b0, w_q});   // w - 3 * q, in 0..2
  wire [7:0]  w_r  = w_r9[7:0];
  wire [23:0] x24  = {{16{xr[7]}}, xr};
  wire [23:0] trit_add = (w_r == 8'd1) ? x24 : (w_r == 8'd2) ? (~x24 + 24'd1) : 24'd0;

  // ---------------------------------------------------------------- 42-bit helpers (4.3, 4.6)
  wire [41:0] P42   = {{8{P[33]}}, P};
  wire [41:0] rndS  = (h3[5:0] == 6'd0) ? 42'd0 : (42'd1 << (h3[5:0] - 6'd1));   // requant S (<= 31)
  wire [41:0] rndSH = (h1[5:0] == 6'd0) ? 42'd0 : (42'd1 << (h1[5:0] - 6'd1));   // RMSNORM SH (<= 40)
  // clamp(pacc, -128, 127), with RELU first for requant
  wire        pneg  = pacc[41];
  wire        p_fits = pneg ? (&pacc[40:7]) : ~(|pacc[40:7]);
  wire [7:0]  clamp_v = p_fits ? pacc[7:0] : (pneg ? 8'h80 : 8'h7f);
  wire [7:0]  rq_y  = (fl[F_RELU] & pneg) ? 8'd0 : clamp_v;

  // ---------------------------------------------------------------- divider step
  wire [22:0] d_sh  = {drem, dq[30]};
  wire        d_ge  = (d_sh >= {1'b0, dds});

  // ---------------------------------------------------------------- isqrt step
  wire [23:0] sq_try = {1'b0, sq_res} + {1'b0, sq_one};
  wire        sq_ge  = ({1'b0, sq_num} >= sq_try);

  // ---------------------------------------------------------------- ID bytes
  reg [7:0] id_byte;
  always @(*) begin
    case (i[2:0])
      3'd0: id_byte = "H";
      3'd1: id_byte = "R";
      3'd2: id_byte = "S";
      3'd3: id_byte = ID_VERSION;
      3'd4: id_byte = ID_LANES;
      3'd5: id_byte = ID_XCAP;
      3'd6: id_byte = ID_MULS;
      default: id_byte = ID_ACC;
    endcase
  end

  // acc of the current lane (one read mux shared by every use)
  wire [23:0] acc_l = acc[lane];
  reg  [7:0]  acc_byte;
  always @(*) begin
    case (b3)
      2'd0: acc_byte = acc_l[7:0];
      2'd1: acc_byte = acc_l[15:8];
      default: acc_byte = acc_l[23:16];
    endcase
  end

  integer l;

  // ---------------------------------------------------------------- the machine
  always @(posedge clk) begin
    // memory write port defaults
    we <= 1'b0;
    waddr <= 6'd0;
    wdata <= 8'd0;
    if (rst) begin
      state <= S_IDLE; op <= OP_NOP; hcnt <= 3'd0; hneed <= 3'd0; ended <= 1'b0; st <= ST_OK;
      zero_res <= 1'b0; bad_trit <= 1'b0; xlen <= 7'd0; err_r <= 1'b0; o_valid <= 1'b0; o_data <= 8'd0;
      i <= 7'd0; lane <= 3'd0; g <= 4'd0; k <= 3'd0; b3 <= 2'd0; w <= 8'd0; ma <= 17'd0; mb <= 17'd0;
      pacc <= 42'd0; shamt <= 6'd0; ret <= S_IDLE; m <= 8'd0; ssum <= 22'd0; rc <= 16'd0; ss <= 21'd0;
      inv <= 25'd0; dq <= 31'd0; drem <= 22'd0; dds <= 22'd0; dcnt <= 5'd0; dret <= S_IDLE;
      sq_num <= 23'd0; sq_one <= 23'd0; sq_res <= 23'd0; sq_cnt <= 4'd0; zcnt <= 7'd0; rd_ok <= 1'b0;
      h0 <= 8'd0; h1 <= 8'd0; h2 <= 8'd0; h3 <= 8'd0; h4 <= 8'd0; pdone <= 1'b0;
      for (l = 0; l < 8; l = l + 1) acc[l] <= 24'd0;
    end else begin
      rd_ok <= (raddr < xlen);
      // ERR RULE: ERR is set when a non-OK status is PRODUCED, which in the model is the moment
      // the payload is complete (results and status are queued together), whether or not the host takes it.
      // In this RTL the zero results go out before the status byte, so ERR cannot wait for S_PUSHST: it is
      // set from `pdone` (payload complete) with the status already decided (`st`, or the BAD_TRIT flag).
      // Evaluated outside the SOF branch, so an SOF at the next edge still leaves ERR set.
      if (pdone && (st != ST_OK || bad_trit)) err_r <= 1'b1;
      if (out_fire) o_valid <= 1'b0;

      if (sof_fire) begin
        // ======================================================= a new command starts
        if (busy_w && !ended && state == S_STAT && out_fire) begin
          // COMMIT POINT (also below in S_STAT): the status byte left at this same edge, so the
          // command committed and the SOF is simply the next command.
          if (op == OP_ID) err_r <= 1'b0;
        end else if (busy_w && !ended) begin
          // ABANDON POINT (the abandon rule, and the discard rule for the header phase): the one place the abandon
          // effect is applied.
          //   TMV / DOT8 (any flags, from the opcode byte on)    -> every accumulator 0
          //   LOADX (from the opcode byte on)                    -> XLEN 0
          //   SOFTMAX / RMSNORM with the F byte received and WB  -> XLEN 0
          //   anything else (F byte not yet received counts as   -> no state change
          //   "without WB")
          // ERR is not touched.
          if (op == OP_TMV || op == OP_DOT8) begin
            for (l = 0; l < 8; l = l + 1) acc[l] <= 24'd0;
          end
          if (op == OP_LOADX) xlen <= 7'd0;
          if ((op == OP_SOFTMAX || op == OP_RMSNORM) && (state != S_HDR) && h2[F_WB]) xlen <= 7'd0;
        end
        // An SOF discards every queued output byte, a BAD_OP / BAD_LEN status the host has not taken
        // included (the discard rule); a byte taken at this same edge was taken.
        o_valid <= 1'b0;
        op <= din[2:0]; hcnt <= 3'd0; ended <= 1'b0; bad_trit <= 1'b0; zero_res <= 1'b0; pdone <= 1'b0;
        i <= 7'd0; lane <= 3'd0; g <= 4'd0; k <= 3'd0; b3 <= 2'd0; st <= ST_OK;
        if (din[7:3] != 5'd0) begin
          st <= ST_BAD_OP; ended <= 1'b1; pdone <= 1'b1; state <= S_PUSHST;       // unknown opcode (3.2)
        end else begin
          case (din[2:0])
            OP_NOP:   state <= S_PUSHST;
            OP_ID:    state <= S_ID;
            OP_LOADX: begin hneed <= 3'd1; state <= S_HDR; end
            OP_READX: state <= S_RXL;
            OP_TMV, OP_DOT8: begin hneed <= 3'd5; state <= S_HDR; end
            default:  begin hneed <= 3'd3; state <= S_HDR; end     // SOFTMAX, RMSNORM
          endcase
        end
      end else begin
        case (state)
          // =================================================== idle / drop
          S_IDLE: begin
            if (in_fire) err_r <= 1'b1;          // SOF = 0 while idle: dropped, ERR (3.1)
          end
          S_DROP: begin
            // bytes after BAD_OP / BAD_LEN: dropped silently until the next SOF
          end

          // =================================================== header
          S_HDR: begin
            if (in_fire) begin
              case (hcnt)
                3'd0: h0 <= din;
                3'd1: h1 <= din;
                3'd2: h2 <= din;
                3'd3: h3 <= din;
                default: h4 <= din;
              endcase
              hcnt <= hcnt + 3'd1;
              if (hcnt + 3'd1 == hneed) state <= S_HDRD;
            end
          end
          S_HDRD: begin
            case (op)
              OP_LOADX: begin
                if (h0 == 8'd0 || h0 > 8'd64) begin st <= ST_BAD_LEN; ended <= 1'b1; pdone <= 1'b1; state <= S_PUSHST; end
                else state <= S_LXP;
              end
              OP_TMV, OP_DOT8: begin
                if (h0 == 8'd0 || h0 > 8'd8) begin
                  st <= ST_BAD_LEN; ended <= 1'b1; pdone <= 1'b1; state <= S_PUSHST;
                end else begin
                  // status precedence (3.2): NO_X, then BAD_PARAM; BAD_TRIT is found in the payload
                  if (xlen == 7'd0) begin
                    zero_res <= 1'b1; st <= ST_NO_X;
                  end else if (h3 > 8'd31 || h4[F_RES] || (h4[F_CONT] && h4[F_BIAS]) || (op == OP_DOT8 && h4[F_BIAS])) begin
                    zero_res <= 1'b1; st <= ST_BAD_PARAM;
                  end else if (!h4[F_CONT]) begin
                    for (l = 0; l < 8; l = l + 1) if (l < rr) acc[l] <= 24'd0;   // lanes r >= R untouched
                  end
                  if (xlen == 7'd0 && !(op == OP_TMV && h4[F_BIAS])) pdone <= 1'b1;   // no payload at all
                  if (op == OP_TMV) state <= h4[F_BIAS] ? S_TBIAS : ((xlen == 7'd0) ? S_OUTS : S_TW);
                  else              state <= (xlen == 7'd0) ? S_OUTS : S_DW;
                end
              end
              OP_SOFTMAX: begin
                pdone <= 1'b1;   // SOFTMAX has no payload
                if (xlen == 7'd0) begin st <= ST_NO_X; state <= S_PUSHST; end
                else if (h2[F_RES]) begin st <= ST_BAD_PARAM; zcnt <= h2[F_NOOUT] ? 7'd0 : xlen; state <= S_ZERO; end
                else begin m <= 8'h80; ssum <= 22'd0; state <= S_SMX; end   // m starts at -128
              end
              default: begin // OP_RMSNORM
                if (xlen == 7'd0) begin st <= ST_NO_X; pdone <= 1'b1; state <= S_PUSHST; end
                else if (h0 == 8'd0 || h1 > 8'd40 || h2[F_RES]) begin zero_res <= 1'b1; st <= ST_BAD_PARAM; state <= S_RG; end
                else begin ss <= 21'd0; state <= S_RSA; end
              end
            endcase
          end

          // =================================================== status
          S_PUSHST: begin
            if (o_free) begin
              o_data <= {5'd0, st}; o_valid <= 1'b1;
              if (st != ST_OK) err_r <= 1'b1;
              state <= S_STAT;
            end
          end
          S_STAT: begin
            if (out_fire) begin
              // COMMIT POINT: the host took the status byte.
              if (op == OP_ID && !ended) err_r <= 1'b0;
              state <= ended ? S_DROP : S_IDLE;
            end
          end

          // =================================================== ID, LOADX, READX
          S_ID: begin
            if (o_free) begin
              o_data <= id_byte; o_valid <= 1'b1;
              if (i[2:0] == 3'd7) state <= S_PUSHST; else i <= i + 7'd1;
            end
          end
          S_LXP: begin
            if (in_fire) begin
              we <= 1'b1; waddr <= i[5:0]; wdata <= din;
              if (i == h0[6:0] - 7'd1) begin xlen <= h0[6:0]; state <= S_PUSHST; end
              else i <= i + 7'd1;
            end
          end
          S_RXL: begin
            if (o_free) begin
              o_data <= {1'b0, xlen}; o_valid <= 1'b1;
              state <= (xlen == 7'd0) ? S_PUSHST : S_RXO;
            end
          end
          S_RXO: begin
            if (o_free) begin
              o_data <= xr; o_valid <= 1'b1;
              if (last_i) state <= S_PUSHST; else i <= i + 7'd1;
            end
          end

          // =================================================== TMV (4.1)
          S_TBIAS: begin
            if (in_fire) begin
              if (!zero_res) begin
                case (b3)   // int24 little endian, full-word writes
                  2'd0: acc[lane] <= {acc_l[23:8], din};
                  2'd1: acc[lane] <= {acc_l[23:16], din, acc_l[7:0]};
                  default: acc[lane] <= {din, acc_l[15:0]};
                endcase
              end
              if (b3 == 2'd2) begin
                b3 <= 2'd0;
                if (lane == rm1) begin lane <= 3'd0; if (xlen == 7'd0) pdone <= 1'b1; state <= (xlen == 7'd0) ? S_OUTS : S_TW; end
                else lane <= lane + 3'd1;
              end else b3 <= b3 + 2'd1;
            end
          end
          S_TW: begin
            if (in_fire) begin
              if (lane == rm1 && last_g) pdone <= 1'b1;   // the last weight byte
              if (din >= 8'd243 || zero_res) begin
                // BAD_TRIT: five zero weights (3.2); zero-result commands only count
                if (din >= 8'd243) bad_trit <= 1'b1;
                if (lane == rm1) begin
                  lane <= 3'd0;
                  if (last_g) state <= S_OUTS; else g <= g + 4'd1;
                end else lane <= lane + 3'd1;
              end else begin
                w <= din; k <= 3'd0; state <= S_TT;
              end
            end
          end
          S_TT: begin
            // xr = X[5g + k] (prefetched by S_TW for k = 0, by this state for k + 1)
            acc[lane] <= acc_l + trit_add;
            w <= w_q;
            if (k == 3'd4) begin
              if (lane == rm1) begin
                lane <= 3'd0;
                if (last_g) state <= S_OUTS; else begin g <= g + 4'd1; state <= S_TW; end
              end else begin lane <= lane + 3'd1; state <= S_TW; end
            end else k <= k + 3'd1;
          end

          // =================================================== DOT8 (4.2)
          S_DW: begin
            if (in_fire) begin
              if (lane == rm1 && last_i) pdone <= 1'b1;   // the last row byte
              if (zero_res) begin
                if (last_i) begin i <= 7'd0; if (lane == rm1) state <= S_OUTS; else lane <= lane + 3'd1; end
                else i <= i + 7'd1;
              end else begin
                ma <= {{9{xr[7]}}, xr}; mb <= {{9{din[7]}}, din}; state <= S_DM;
              end
            end
          end
          S_DM: begin
            acc[lane] <= acc_l + P[23:0];     // wrap24 by construction
            if (last_i) begin
              i <= 7'd0;
              if (lane == rm1) state <= S_OUTS; else begin lane <= lane + 3'd1; state <= S_DW; end
            end else begin i <= i + 7'd1; state <= S_DW; end
          end

          // =================================================== output stage (4.4)
          S_OUTS: begin
            if (!zero_res) st <= bad_trit ? ST_BAD_TRIT : ST_OK;
            lane <= 3'd0; b3 <= 2'd0;
            if (fl[F_KEEP]) state <= S_PUSHST;
            else if (zero_res) begin
              zcnt <= fl[F_RAW] ? ({3'd0, rr} + {3'd0, rr} + {3'd0, rr}) : {3'd0, rr};
              state <= S_ZERO;
            end
            else if (fl[F_RAW]) state <= S_RAW;
            else state <= S_RQ0;
          end
          S_ZERO: begin
            if (zcnt == 7'd0) state <= S_PUSHST;
            else if (o_free) begin o_data <= 8'd0; o_valid <= 1'b1; zcnt <= zcnt - 7'd1; end
          end
          S_RAW: begin
            if (o_free) begin
              o_data <= acc_byte; o_valid <= 1'b1;
              if (b3 == 2'd2) begin
                b3 <= 2'd0;
                if (lane == rm1) state <= S_PUSHST; else lane <= lane + 3'd1;
              end else b3 <= b3 + 2'd1;
            end
          end
          // requantisation (4.3): p = A * M as A_lo16 * M + ((A_hi8 * 2^8) * M) * 2^8
          S_RQ0: begin
            ma <= {1'b0, acc_l[15:0]}; mb <= {mm[15], mm}; state <= S_RQ1;
          end
          S_RQ1: begin
            pacc <= P42; ma <= {acc_l[23], acc_l[23:16], 8'd0}; state <= S_RQ2;
          end
          S_RQ2: begin
            pacc <= pacc + (P42 << 8); state <= S_RQ3;
          end
          S_RQ3: begin
            pacc <= pacc + rndS; shamt <= h3[5:0]; ret <= S_RQ4; state <= S_SHIFT;
          end
          S_RQ4: begin
            if (o_free) begin
              o_data <= rq_y; o_valid <= 1'b1;
              if (lane == rm1) state <= S_PUSHST; else begin lane <= lane + 3'd1; state <= S_RQ0; end
            end
          end

          // =================================================== shared shift and division
          S_SHIFT: begin
            if (shamt >= 6'd8) begin pacc <= $signed(pacc) >>> 8; shamt <= shamt - 6'd8; end
            else if (shamt != 6'd0) begin pacc <= $signed(pacc) >>> 1; shamt <= shamt - 6'd1; end
            else state <= ret;
          end
          S_DIV: begin
            // restoring division, one quotient bit per cycle, MSB first; 31 iterations
            drem <= d_ge ? (d_sh[21:0] - dds) : d_sh[21:0];
            dq <= {dq[29:0], d_ge};
            dcnt <= dcnt + 5'd1;
            if (dcnt == 5'd30) state <= dret;
          end

          // =================================================== SOFTMAX (4.5)
          S_SMX: begin
            if ($signed(xr) > $signed(m)) m <= xr;
            if (last_i) begin i <= 7'd0; state <= S_SSA; end else i <= i + 7'd1;
          end
          S_SSA: begin
            ma <= {9'd0, sm_d}; mb <= {1'b0, kk}; state <= S_SSB;
          end
          S_SSB: begin
            ssum <= ssum + {6'd0, sm_e};
            if (last_i) begin
              dq <= 31'h4000_0000; dds <= ssum + {6'd0, sm_e}; drem <= 22'd0; dcnt <= 5'd0;
              dret <= S_SDV; state <= S_DIV;
            end else begin i <= i + 7'd1; state <= S_SSA; end
          end
          S_SDV: begin
            rc <= dq[15:0]; i <= 7'd0; state <= S_SOP;
          end
          S_SOP: state <= S_SOA;
          S_SOA: begin
            ma <= {9'd0, sm_d}; mb <= {1'b0, kk}; state <= S_SOB;
          end
          S_SOB: begin
            ma <= {1'b0, sm_e}; mb <= {1'b0, rc}; state <= S_SOC;
          end
          S_SOC: begin
            if (fl[F_NOOUT] || o_free) begin
              if (fl[F_WB]) begin we <= 1'b1; waddr <= i[5:0]; wdata <= sm_p; end
              if (!fl[F_NOOUT]) begin o_data <= sm_p; o_valid <= 1'b1; end
              if (last_i) state <= S_PUSHST; else begin i <= i + 7'd1; state <= S_SOA; end
            end
          end

          // =================================================== RMSNORM (4.6)
          S_RSA: begin
            ma <= {{9{xr[7]}}, xr}; mb <= {{9{xr[7]}}, xr}; state <= S_RSB;
          end
          S_RSB: begin
            ss <= ss + {6'd0, P[14:0]};
            if (last_i) begin
              dq <= {2'b00, ss + {6'd0, P[14:0]}, 8'd0};   // ss << 8
              dds <= {15'd0, xlen}; drem <= 22'd0; dcnt <= 5'd0; dret <= S_RMS; state <= S_DIV;
            end else begin i <= i + 7'd1; state <= S_RSA; end
          end
          S_RMS: begin
            sq_num <= dq[22:0] + {15'd0, h0};   // ms = floor((ss << 8) / N) + EPS, < 2^23
            sq_res <= 23'd0; sq_one <= 23'h40_0000; sq_cnt <= 4'd0; state <= S_SQRT;
          end
          S_SQRT: begin
            // res = (res + 2*one) >> 1 == (res >> 1) + one when the subtraction fires, else res >> 1
            if (sq_ge) begin sq_num <= sq_num - sq_try[22:0]; sq_res <= {1'b0, sq_res[22:1]} + sq_one; end
            else sq_res <= {1'b0, sq_res[22:1]};
            sq_one <= sq_one >> 2;
            sq_cnt <= sq_cnt + 4'd1;
            if (sq_cnt == 4'd11) state <= S_RSQD;
          end
          S_RSQD: begin
            dq <= 31'h0100_0000; dds <= {10'd0, sq_res[11:0]}; drem <= 22'd0; dcnt <= 5'd0;
            dret <= S_RINV; state <= S_DIV;
          end
          S_RINV: begin
            inv <= dq[24:0]; i <= 7'd0; state <= S_RG;
          end
          S_RG: begin
            // the payload: G[i] <= din through we_g; a zero-result command only counts
            if (in_fire) begin
              if (last_i) begin
                i <= 7'd0; pdone <= 1'b1;   // the last gain byte
                if (zero_res) begin zcnt <= fl[F_NOOUT] ? 7'd0 : xlen; state <= S_ZERO; end
                else state <= S_RGP;
              end else i <= i + 7'd1;
            end
          end
          S_RGP: state <= S_RL0;           // raddr = 0 for X and G
          S_RL0: begin
            ma <= {{9{xr[7]}}, xr}; mb <= {{9{gr[7]}}, gr}; state <= S_RM1;
          end
          S_RM1: begin
            ma <= P[16:0]; mb <= {1'b0, inv[15:0]}; state <= S_RM2;   // xg = X * g (15-bit signed)
          end
          S_RM2: begin
            pacc <= P42; mb <= {8'd0, inv[24:16]}; state <= S_RM3;
          end
          S_RM3: begin
            pacc <= pacc + (P42 << 16); state <= S_RRND;
          end
          S_RRND: begin
            pacc <= pacc + rndSH; shamt <= h1[5:0]; ret <= S_RO; state <= S_SHIFT;
          end
          S_RO: begin
            if (fl[F_NOOUT] || o_free) begin
              if (fl[F_WB]) begin we <= 1'b1; waddr <= i[5:0]; wdata <= clamp_v; end
              if (!fl[F_NOOUT]) begin o_data <= clamp_v; o_valid <= 1'b1; end
              if (last_i) state <= S_PUSHST; else begin i <= i + 7'd1; state <= S_RL0; end
            end
          end

          default: state <= S_IDLE;
        endcase
      end
    end
  end

  wire _unused = &{w171[7:0], w_r9[8], sm_t[22:0], sm_dd[8], 1'b0};
endmodule
