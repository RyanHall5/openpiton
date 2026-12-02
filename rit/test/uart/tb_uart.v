// Test bench for piton/verif/env/manycore/fake_uart.v (Icarus).
// Drives the UART with the NoC packets a core sends for uncached byte loads and
// stores (NC_LOAD_REQ / NC_STORE_REQ, 1 byte), and checks the replies.
// Every reply flit is also logged to replies.log ("cycle flit"), so the two modes
// can be compared flit by flit (run_uart_test.sh).
//
//   vvp sim.vvp            original mode: checks reads return 0xEF, offset-0 writes print
//   vvp sim.vvp +uart16550 16550 mode: OpenSBI's init sequence, printing, input file
//   vvp sim.vvp +stim16550 original-mode model, 16550 stimulus (only replies.log matters)
`timescale 1ns/1ps
`include "define.tmp.h"

module tb_uart;
    localparam [39:0] BASE = 40'hfff0c2c000;
    reg clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    reg                        in_val = 0;
    reg  [`NOC_DATA_WIDTH-1:0] in_data = 0;
    wire                       in_rdy;
    wire                       out_val;
    wire [`NOC_DATA_WIDTH-1:0] out_data;

    fake_uart dut (
        .clk(clk), .rst_n(rst_n),
        .src_uart_noc2_val(in_val), .src_uart_noc2_data(in_data), .src_uart_noc2_rdy(in_rdy),
        .uart_dst_noc3_val(out_val), .uart_dst_noc3_data(out_data), .uart_dst_noc3_rdy(1'b1)
    );

    integer cycle = 0;
    always @(posedge clk) cycle <= cycle + 1;

    // ---- reply collector
    integer rlog;
    integer remaining = -1;          // data flits still to come in the current reply
    reg [7:0] last_rdata;
    integer replies = 0;
    always @(posedge clk) if (out_val) begin
        $fdisplay(rlog, "%0d %016h", cycle, out_data);
        if (remaining <= 0) begin
            remaining = out_data[`MSG_LENGTH];
            if (remaining == 0) replies = replies + 1;
        end else begin
            last_rdata = out_data[7:0];
            remaining = remaining - 1;
            if (remaining == 0) replies = replies + 1;
        end
    end

    // ---- packet senders
    task send_flit(input [`NOC_DATA_WIDTH-1:0] f);
        begin
            @(negedge clk); in_val = 1; in_data = f;
            @(posedge clk); while (!in_rdy) @(posedge clk);
            @(negedge clk); in_val = 0;
        end
    endtask

    function [`NOC_DATA_WIDTH-1:0] hdr0(input [7:0] typ, input [7:0] len);
        begin
            hdr0 = 0;
            hdr0[`MSG_TYPE]   = typ;
            hdr0[`MSG_LENGTH] = len;
        end
    endfunction

    function [`NOC_DATA_WIDTH-1:0] hdr1(input [2:0] off);
        begin
            hdr1 = 0;
            hdr1[`MSG_ADDR_] = BASE + off;
            hdr1[`MSG_DATA_SIZE_] = `MSG_DATA_SIZE_1B;
        end
    endfunction

    task wait_replies(input integer n);
        integer t;
        begin
            t = 0;
            while (replies < n && t < 200) begin @(posedge clk); t = t + 1; end
            if (replies < n) begin $display("FAIL no reply (timeout)"); $finish; end
        end
    endtask

    task store(input [2:0] off, input [7:0] b);
        integer n;
        begin
            n = replies;
            send_flit(hdr0(`MSG_TYPE_NC_STORE_REQ, 3));
            send_flit(hdr1(off));
            send_flit(0);
            send_flit({8{b}});                 // byte stores arrive replicated
            wait_replies(n + 1);
        end
    endtask

    task load(input [2:0] off, output [7:0] b);
        integer n;
        begin
            n = replies;
            send_flit(hdr0(`MSG_TYPE_NC_LOAD_REQ, 2));
            send_flit(hdr1(off));
            send_flit(0);
            wait_replies(n + 1);
            b = last_rdata;
        end
    endtask

    // ---- checks
    integer pass = 0, fail = 0;
    task expect(input [8*48-1:0] what, input [7:0] got, input [7:0] want);
        begin
            if (got === want) pass = pass + 1;
            else begin
                fail = fail + 1;
                $display("FAIL %0s: got %02h, want %02h", what, got, want);
            end
        end
    endtask

    integer fd;
    reg [7:0] v;
    reg mode;
    initial begin
        rlog = $fopen("replies.log", "w");
        // +stim16550: send the 16550 stimulus to a model in the original mode (timing comparison)
        mode = $test$plusargs("uart16550") || $test$plusargs("stim16550");
        repeat (5) @(posedge clk);
        rst_n = 1;
        repeat (5) @(posedge clk);

        if (!mode) begin
            // ---- original behaviour
            store(0, "o"); store(0, "k");
            store(7, "X");                              // not printed in this mode
            load(5, v); expect("LSR reads EF", v, 8'hef);
            load(0, v); expect("RBR reads EF", v, 8'hef);
        end else begin
            // ---- OpenSBI uart8250_init(), in its order (bdiv for 60 MHz / 115200 = 33)
            store(1, 8'h00);                            // IER = 0
            store(3, 8'h80);                            // LCR: DLAB on
            store(0, 8'h21);                            // DLL (must not print)
            store(1, 8'h00);                            // DLM
            store(3, 8'h03);                            // LCR: 8N1, DLAB off
            store(2, 8'h01);                            // FCR: FIFO on
            store(4, 8'h00);                            // MCR
            load(5, v);                                 // read LSR
            expect("LSR after init, no input file", v, 8'h60);
            load(0, v);                                 // read RBR
            expect("RBR with nothing waiting", v, 8'h00);
            store(7, 8'h00);                            // SCR

            // ---- printing (OpenSBI putc: poll THRE, write THR)
            load(5, v); expect("LSR THRE before 'H'", v & 8'h20, 8'h20);
            store(0, "H");
            load(5, v); store(0, "i");
            load(5, v); store(0, 8'h0a);

            // ---- register read-back
            store(7, 8'h5a); load(7, v); expect("SCR read-back", v, 8'h5a);
            load(3, v); expect("LCR read-back", v, 8'h03);
            load(2, v); expect("IIR: FIFOs on, nothing pending", v, 8'hc1);
            store(1, 8'h02); load(2, v); expect("IIR: THR-empty pending", v, 8'hc2);
            load(1, v); expect("IER read-back", v, 8'h02);
            store(1, 8'h00);
            load(6, v); expect("MSR", v, 8'hb0);
            store(3, 8'h83); load(0, v); expect("DLAB: offset 0 reads DLL", v, 8'h21);
            store(3, 8'h03);

            // ---- input from a file that appears and grows during the run
            load(5, v); expect("LSR: no input file yet", v, 8'h60);
            fd = $fopen("uart_in.txt", "w"); $fwrite(fd, "a"); $fclose(fd);
            load(0, v); expect("RBR before polling LSR", v, 8'h00);
            load(5, v); expect("LSR: input waiting", v, 8'h61);
            load(5, v); expect("LSR again: still one byte", v, 8'h61);
            load(0, v); expect("RBR = 'a'", v, "a");
            load(5, v); expect("LSR: file used up", v, 8'h60);
            load(0, v); expect("RBR when empty", v, 8'h00);
            fd = $fopen("uart_in.txt", "a"); $fwrite(fd, "bc\n"); $fclose(fd);
            load(5, v); expect("LSR after append", v, 8'h61);
            load(0, v); expect("RBR = 'b'", v, "b");
            load(5, v); load(0, v); expect("RBR = 'c'", v, "c");
            load(5, v); load(0, v); expect("RBR = newline", v, 8'h0a);
            load(5, v); expect("LSR: used up again", v, 8'h60);
            store(3, 8'h80); load(5, v); store(3, 8'h03);   // DLAB set while polling: no effect on input
            fd = $fopen("uart_in.txt", "a"); $fwrite(fd, "d"); $fclose(fd);
            load(5, v); load(0, v); expect("RBR = 'd'", v, "d");
        end
        repeat (5) @(posedge clk);
        $display("%0d passed, %0d failed", pass, fail);
        $fclose(rlog);
        $finish;
    end
endmodule
