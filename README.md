![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg)

# Ternary engine slice (tt_um_robutler_hr_slice)

A 4x2 Tiny Tapeout tile for SKY 26e: an 8-lane engine slice for small neural-network inference, with ternary and int8
multiply-accumulate lanes, an integer softmax and an RMSNorm step, driven over an 8-bit byte handshake.

Designed with REDA on Robutler (https://robutler.ai).

- Datasheet and results: [docs/info.md](docs/info.md)
- Layout: `gds/` (custom GDS), abstract: `lef/`, gate-level netlist and RTL: `src/`

## What is Tiny Tapeout?

Tiny Tapeout is an educational project that aims to make it easier and cheaper than ever to get your digital designs
manufactured on a real chip. To learn more, visit https://tinytapeout.com.
