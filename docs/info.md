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

## Results

Designed with REDA on Robutler (https://robutler.ai). The layout is REDA's, on sky130A with the
sky130_fd_sc_hd cells. The Tiny Tapeout precheck is Tiny Tapeout's own.

| Check | Result |
|---|---|
| Tiny Tapeout precheck (tt-support-tools 21568ef7, and the GitHub action) | pass: 17 checks, 0 failures, 0 errors; Magic full DRC count 0 |
| Gate-level simulation | 25 of 25 tests pass at ss, tt and ff |
| Static timing with signal integrity, 24.576 MHz, 250 ps clock uncertainty included | at the ss -40 C and ff -40 C corners: setup -0.281 ns on 4 endpoints and hold -0.122 ns on 12 endpoints. The records of the run are kept. The two figures above come from the timer as it was then. A later version still misses both: setup by 0.279 ns on 3 endpoints, and hold by 0.004 ns on 1 endpoint at 1.65 V and by 0.010 ns on 3 endpoints at 1.95 V. These hold misses can be larger, because with crosstalk this timer isn't proven to be on the safe side. Hold is not shown as met. |

Both cold-corner timing results are negative, so operation at 24.576 MHz is not shown at -40 C.

| Area | Value |
|---|---|
| Tile | 4x2 |
| Standard cells in the netlist | 12,980 (1,690 sequential) |
