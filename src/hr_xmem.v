// hr_xmem.v: the activation buffer X (section 4 of the hr.slice/1 interface specification, XCAP = 64 int8) behind a wrapper.
//
// Memories only through wrappers, so that an
// FPGA build can swap this module for a block RAM while the core stays untouched. The port shape is
// what every small RAM offers: one synchronous write port, one synchronous read port with the data
// registered one cycle after the address (an ice40 EBR has exactly this timing; on sky130 yosys maps
// the array to flip-flops). The core is written for that one-cycle read latency: every state that
// consumes X[i] was preceded by a state that presented address i.
//
// No reset on the array, on purpose. The spec says `rst_n` clears the buffer, and at the transaction
// level it does: XLEN is 0 after reset, every read of X[i] with i >= XLEN is forced to 0 by the core
// (`rd_ok`), and X[0..XLEN) only ever holds bytes a completed LOADX or a write-back wrote. No stale
// byte is observable, and a reset-free array is what a block RAM can hold. CLEAR_ON_RESET = 1 adds
// the literal clear (512 reset flops) for a build that wants it; the behaviour at the pins is identical.
`default_nettype none

module hr_xmem #(
    parameter AW = 6,
    parameter DW = 8,
    parameter CLEAR_ON_RESET = 0
) (
    input  wire          clk,
    input  wire          rst,
    input  wire          we,
    input  wire [AW-1:0] waddr,
    input  wire [DW-1:0] wdata,
    input  wire [AW-1:0] raddr,
    output reg  [DW-1:0] rdata
);
  reg [DW-1:0] mem [0:(1 << AW) - 1];

  generate
    if (CLEAR_ON_RESET) begin : g_clear
      integer n;
      always @(posedge clk) begin
        if (rst) begin
          for (n = 0; n < (1 << AW); n = n + 1) mem[n] <= {DW{1'b0}};
          rdata <= {DW{1'b0}};
        end else begin
          if (we) mem[waddr] <= wdata;
          rdata <= mem[raddr];
        end
      end
    end else begin : g_plain
      always @(posedge clk) begin
        if (we) mem[waddr] <= wdata;
        rdata <= mem[raddr];
      end
      wire _unused = &{rst, 1'b0};
    end
  endgenerate
endmodule
