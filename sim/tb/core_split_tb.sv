// SPDX-License-Identifier: CERN-OHL-S-2.0
// Copyright 2026 Romain Dolbeau
// Source location: https://github.com/MelkhiorVintageComputing/RD68021

// RD68021 -- a user operand straddling two protected pages, each half faulting in
// turn, and the status register its bus error frames stack.
//
// A copy-on-write kernel sees a long write across a page boundary as two bus
// errors. The handler makes the faulting page writable and returns with RTE,
// frame unchanged; the write goes on to its second half, which faults too.
// Every one of those frames must carry the user's status register: a kernel
// decides from it whether a fault came from user mode. SunOS 4.1.1 panicked on
// a supervisor SR here, on a Sun-3/60 replica (Sun-3_FPGA, RD68021-fault-during-
// RTE-rerun-stacks-supervisor-SR.md).
//
// The write is posted -- doc/checkpoint.md rule 9 -- so the MOVE.L ends when the
// bus unit takes it, and the TRAP #0 after it begins while its halves are still
// on the bus. A fault that arrived after the TRAP's exception processing had
// set S stacked the TRAP's supervisor SR. Hence also the last case, the other
// way round: a supervisor write still posted when a MOVE to SR drops to user
// mode must fault as a supervisor one.
//
// The program, assembled by m68k-linux-gnu-as and loaded at $400:
//
//   start: lea $3800,a5 ; lea $1800,a1 ; move.l a1,usp
//          move.w #$0700,sr           -- user mode
//          move.l #$11223344,d1 ; move.l #$40FE,a0
//          move.l d1,(a0)             -- or move.l (a0),d1, the read case
//          trap #0
//   berr:  move.w (sp),(a5)+ ; move.w 10(sp),(a5)+ ; move.l 16(sp),(a5)+
//          move.l 16(sp),$27F0        -- the pager: unprotect that page
//          rte
//   trap0: moveq #$55,d7 ; bra.s *

`timescale 1ns / 1ps

module core_split_tb;

`include "rd68021_core_harness.svh"

  localparam logic [31:0] ISP0  = 32'h0000_3000;
  localparam logic [31:0] CODE  = 32'h0000_0400;
  localparam logic [31:0] LOG   = 32'h0000_3800;
  localparam logic [31:0] PAGER = 32'h0000_27F0;

  localparam int NW = 16'h0184 / 2;
  logic [15:0] image [0:NW-1];

  logic [1:0]  prot;             // the pages $4000-$40FF and $4100-$41FF
  logic        kprot;            // ... and $4200-$42FF, to supervisor writes
  int unsigned berrs;
  bit          reached;

  // The MMU: a user-data access to a protected page is refused.
  always @(*) berr_force = rst_n && as_oe && !as_n_o
                           && (((fc_o == 3'd1) && (a_o >= 32'h4000) && (a_o < 32'h4200)
                                && prot[a_o[8]])
                               || ((fc_o == 3'd5) && !rw_o && kprot
                                   && (a_o[31:8] == 24'h000042)));
  always @(posedge berr_force) berrs = berrs + 1;
  always @(negedge ds_n_o)
    if (rst_n && !rw_o && (a_o == PAGER)) begin
      if (d_o >= 32'h4000 && d_o < 32'h4200) prot[d_o[8]] = 1'b0;
      if (d_o[31:8] == 24'h000042)           kprot = 1'b0;
    end

  task automatic load(input bit rd, input bit kern);
    int unsigned v;
    for (v = 0; v < 256; v = v + 1) poke_l(v * 4, 32'h0000_0900);
    poke_w(32'h0000_0900, 16'h60FE);
    poke_l(32'h0000_0000, ISP0);
    poke_l(32'h0000_0004, CODE);
    poke_l(32'h0000_0008, CODE + 32'h100);    // bus error
    poke_l(32'h0000_0080, CODE + 32'h180);    // TRAP #0
    for (v = 0; v < NW; v = v + 1) poke_w(CODE + 2 * v, image[v]);
    if (rd) poke_w(CODE + 32'h1A, 16'h2210);  // move.l (a0),d1
    if (kern) begin                           // move.l d1,$4200, in place of
      poke_w(CODE + 32'h4, 16'h21C1);         //   lea $1800,a1 -- just before
      poke_w(CODE + 32'h6, 16'h4200);         //   move.w #$0700,sr
    end
    for (v = 0; v < 32; v = v + 4) poke_l(LOG + v, 32'h0);
    poke_l(32'h40FC, 32'hAAAA_5566);
    poke_l(32'h4100, 32'h7788_BBBB);
    poke_l(32'h4200, 32'hDEAD_BEEF);
    berrs = 0;
  endtask

  // Each fault the handler logged: the stacked SR, the fault address, and the
  // SSW's DF and RW bits.
  task automatic expect_fault(input string what, input int k, input logic [15:0] want_sr,
                              input logic [31:0] want_fa, input bit want_rd);
    logic [15:0] sr, ssw;
    logic [31:0] fa;
    sr  = peek_w(LOG + 8 * k);
    ssw = peek_w(LOG + 8 * k + 2);
    fa  = peek_l(LOG + 8 * k + 4);
    check(sr === want_sr,
          $sformatf("%s: fault %0d stacks SR $%04h, got $%04h -- doc/checkpoint.md rule 9",
                    what, k + 1, want_sr, sr));
    check(fa === want_fa,
          $sformatf("%s: fault %0d at $%08h, got $%08h", what, k + 1, want_fa, fa));
    check(ssw[8] === 1'b1 && ssw[6] === want_rd,
          $sformatf("%s: fault %0d SSW $%04h: DF, and the direction", what, k + 1, ssw));
  endtask

  task automatic scenario(input string what, input logic [1:0] p, input bit rd,
                          input bit kern);
    int unsigned nf;
    load(rd, kern);
    prot  = p;
    kprot = kern;
    reset_dut();
    run_until(CODE + 32'h182, 20000, reached);
    nf = (p == 2'b11 ? 2 : 1) + (kern ? 1 : 0);
    check(reached && dut.u_seq.dreg[7][7:0] === 8'h55,
          {what, ": the program reaches its TRAP #0 and the trap handler"});
    check(berrs == nf, $sformatf("%s: %0d bus errors, want %0d", what, berrs, nf));
    // The user's faults, in user mode, whatever the processor is doing when
    // they arrive -- the next instruction's TRAP, or the RTE's rerun.
    if (p[0]) expect_fault(what, kern, 16'h0700, 32'h40FE, rd);
    if (p[1]) expect_fault(what, kern + (p[0] ? 1 : 0), 16'h0700, 32'h4100, rd);
    // The start-up code's own write, still posted when the MOVE to SR after it
    // drops to user mode: a supervisor fault, and the first one -- with Z, from
    // the MOVE.L of a zero D1 that made the write.
    if (kern) expect_fault(what, 0, 16'h2704, 32'h4200, 1'b0);
    if (rd)
      check(dut.u_seq.dreg[1] === 32'h5566_7788, {what, ": the long read whole"});
    else
      check(peek_l(32'h40FC) === 32'hAAAA_1122 && peek_l(32'h4100) === 32'h3344_BBBB,
            {what, ": the long written whole, once"});
    if (kern)
      check(peek_l(32'h4200) === 32'h0, {what, ": the supervisor write landed, once rerun"});
  endtask

  initial begin
    $display("core_split_tb: a user operand straddling two protected pages");
    $readmemh("sim/tb/core_split_tb.hex", image);
    scenario("write, both pages protected", 2'b11, 1'b0, 1'b0);
    scenario("write, the second page protected", 2'b10, 1'b0, 1'b0);
    scenario("read, both pages protected", 2'b11, 1'b1, 1'b0);
    scenario("read, the second page protected", 2'b10, 1'b1, 1'b0);
    scenario("a supervisor write faults across a MOVE to SR", 2'b01, 1'b0, 1'b1);
    if (pipe_fails != 0)
      $display("  FAIL: the pipe invariant broke %0d times", pipe_fails);
    $display("core_split_tb: %0d checks, %0d failed", checks, fails);
    if (fails == 0 && pipe_fails == 0) $display("PASS: core_split_tb");
    else                               $display("FAIL: core_split_tb");
    $finish;
  end

  initial begin
    #20_000_000;
    $display("FAIL: core_split_tb timed out");
    $finish;
  end

endmodule
