// tt_um_robutler_hr_slice.v: the Tiny Tapeout harness for the Hey Robutler engine slice.
//
// This module is ONLY a pin mapping (section 2 of the hr.slice/1 interface specification) onto the target-neutral
// core hr_slice, plus the reset conditioning wrapper. Nothing functional lives here, so the same
// core builds for sky130 (this top) and for an FPGA (its own top) from one source.
//
//   ui_in[7:0]  DIN        host -> slice
//   uo_out[7:0] DOUT       slice -> host
//   uio[0] in   IN_VALID   uio[1] out IN_READY
//   uio[2] out  OUT_VALID  uio[3] in  OUT_READY
//   uio[4] in   SOF        uio[5] out BUSY
//   uio[6] out  ERR        uio[7] out reserved, drives 0
//   uio_oe = 8'b1110_0110: data on the dedicated pins, handshakes on the bidirectional ones, so no
//   pin ever turns around.
`default_nettype none

module tt_um_robutler_hr_slice (
    input  wire [7:0] ui_in,    // Dedicated inputs
    output wire [7:0] uo_out,   // Dedicated outputs
    input  wire [7:0] uio_in,   // IOs: Input path
    output wire [7:0] uio_out,  // IOs: Output path
    output wire [7:0] uio_oe,   // IOs: Enable path (active high: 0=input, 1=output)
    input  wire       ena,      // always 1 when the design is powered, so you can ignore it
    input  wire       clk,      // clock
    input  wire       rst_n     // reset_n - low to reset
);
  wire rst;
  hr_reset_sync u_rst (.clk(clk), .rst_n(rst_n), .rst(rst));

  wire in_ready, out_valid, busy, err;
  wire [7:0] dout;

  hr_slice u_core (
      .clk      (clk),
      .rst      (rst),
      .din      (ui_in),
      .in_valid (uio_in[0]),
      .in_ready (in_ready),
      .sof      (uio_in[4]),
      .dout     (dout),
      .out_valid(out_valid),
      .out_ready(uio_in[3]),
      .busy     (busy),
      .err      (err)
  );

  assign uo_out  = dout;
  assign uio_out = {1'b0, err, busy, 1'b0, 1'b0, out_valid, in_ready, 1'b0};
  assign uio_oe  = 8'b1110_0110;

  // List all unused inputs to prevent warnings
  wire _unused = &{ena, uio_in[7:5], uio_in[2:1], 1'b0};
endmodule
