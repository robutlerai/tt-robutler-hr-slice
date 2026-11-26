// hr_reset_sync.v: reset conditioning for the core (clocks and resets only through wrappers, for portability).
//
// The Tiny Tapeout harness gives an active-low `rst_n` that is not aligned to `clk`. The core wants a
// clean synchronous active-high `rst`. This wrapper asserts asynchronously (so the core is held in
// reset from the first edge after rst_n falls, whatever the clock does) and releases synchronously
// two edges after rst_n rises, which removes the metastability window from the release. On an FPGA
// the same two flops are what the vendor guide recommends; nothing here is technology specific.
`default_nettype none

module hr_reset_sync (
    input  wire clk,
    input  wire rst_n,
    output wire rst
);
  reg [1:0] sync;
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) sync <= 2'b11;
    else        sync <= {sync[0], 1'b0};
  end
  assign rst = sync[1];
endmodule
