## How it works

An 8-lane engine slice for small neural-network inference: ternary and int8 multiply-accumulate lanes, an integer
softmax (base-2 exponent table) and an RMSNorm step. The host streams bytes in and out over an 8-bit handshake
interface; the slice has no instruction memory of its own, so every frame carries its operands and the operation.

Interface (all synchronous to `clk`):
- `ui[7:0]` DIN: bytes from the host, accepted when IN_VALID (`uio[0]`) and IN_READY (`uio[1]`) are both high.
- `uo[7:0]` DOUT: bytes to the host, taken when OUT_VALID (`uio[2]`) and OUT_READY (`uio[3]`) are both high.
- `uio[4]` SOF marks the first byte of a frame; `uio[5]` BUSY is high while a frame is processed; `uio[6]` ERR
  flags a malformed frame; `uio[7]` drives 0.
- `rst_n` is synchronised inside the design.

The data pins never change direction: data uses the dedicated pins and the handshakes use the bidirectional ones.

## How to test

Drive the handshake from a microcontroller or FPGA: hold `rst_n` low for a few clocks, then send a frame with SOF on
its first byte while IN_READY is high, and read the result bytes as OUT_VALID rises. The design clock is 24.576 MHz.

## External hardware

A microcontroller or FPGA for the byte handshake (16 signals plus clock and reset).
