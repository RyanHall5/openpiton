// Copyright (c) 2018 Princeton University
// All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are met:
//     * Redistributions of source code must retain the above copyright
//       notice, this list of conditions and the following disclaimer.
//     * Redistributions in binary form must reproduce the above copyright
//       notice, this list of conditions and the following disclaimer in the
//       documentation and/or other materials provided with the distribution.
//     * Neither the name of Princeton University nor the
//       names of its contributors may be used to endorse or promote products
//       derived from this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY PRINCETON UNIVERSITY "AS IS" AND
// ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
// WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
// DISCLAIMED. IN NO EVENT SHALL PRINCETON UNIVERSITY BE LIABLE FOR ANY
// DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
// (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES;
// LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND
// ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
// SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

// Simulation-only UART at 0xfff0c2c000 (see devices_ariane.xml), behind the same
// NoC <-> AXI-lite bridge the board uses in front of its Xilinx UART16550.
//
// Two modes, picked at run time:
//
//   default       the original Princeton model, unchanged: every write to offset 0
//                 goes to fake_uart.log, every read returns 0xEF. Enough for
//                 bare-metal printf (which only polls bit 5 of the status register),
//                 and keeps earlier bare-metal runs bit-for-bit reproducible.
//
//   +uart16550    (RIT) behaves like a 16550 as OpenSBI's and Linux's 8250 drivers
//                 see it, with input from a file:
//                 - registers at byte offsets 0..7 (reg-shift 0, as the device tree says);
//                   DLAB (LCR bit 7) selects the divisor latch at offsets 0/1, so
//                   setting the baud rate doesn't print a junk character
//                 - LSR: transmitter always empty (THRE|TEMT), DR = "input waiting";
//                   output is instant (no baud-rate delay)
//                 - input: bytes of uart_in.txt in the run directory (or
//                   +uart_in=<file>), read one at a time as software asks, and the
//                   file can be appended to while the simulation runs. Software
//                   sees DR only after it polls LSR, as a real driver does.
//                 - IER/FCR/LCR/MCR/SCR read back; IIR reports FIFOs on and no
//                   interrupt pending; MSR reports CTS/DSR/DCD. The interrupt line
//                   stays unconnected (chipset ties it to 0 in simulation); with
//                   console=hvc0 Linux reaches the console through OpenSBI, which polls.
//                 Output still goes to fake_uart.log.
//
// Bus timing is the same in both modes (ready/valid tied high as before), so the
// mode changes only the data in UART read replies, never the number or timing of flits.
//
// After a checkpoint restore (nocrun restore), reading continues at the same byte
// position of uart_in.txt in the restored run's folder; nocrun copies the parent
// run's uart_in.txt there, so append new commands to that copy.

`include "define.tmp.h"

module fake_uart (
    input                           clk,
    input                           rst_n,

    input                           src_uart_noc2_val,
    input  [`NOC_DATA_WIDTH-1:0]    src_uart_noc2_data,
    output                          src_uart_noc2_rdy,

    output                          uart_dst_noc3_val,
    output [`NOC_DATA_WIDTH-1:0]    uart_dst_noc3_data,
    input                           uart_dst_noc3_rdy
);

wire [`NOC_DATA_WIDTH-1:0]  m_axi_awaddr;
wire                        m_axi_awvalid;

wire [`NOC_DATA_WIDTH-1:0]  m_axi_wdata;
wire                        m_axi_wvalid;

wire [`NOC_DATA_WIDTH-1:0]  m_axi_araddr;
wire                        m_axi_arvalid;
wire                        m_axi_rready;

integer file;

// ---- mode and input file ----------------------------------------------------
reg          mode16550;
integer      in_fd;
integer      in_pos;          // bytes of the input file consumed so far
reg [8*512-1:0] in_name;
integer      c;

initial begin
    file = $fopen("fake_uart.log", "w");
    mode16550 = $test$plusargs("uart16550") ? 1'b1 : 1'b0;
    in_fd  = 0;
    in_pos = 0;
    if (!$value$plusargs("uart_in=%s", in_name))
        in_name = "uart_in.txt";
    if (mode16550)
        $display("fake_uart: 16550 mode, input from %0s", in_name);
end

// ---- 16550 registers (only used with +uart16550) ----------------------------
reg [7:0] ier, lcr, mcr, scr, dll, dlm, fcr;
reg       rx_have;            // a byte from the input file is waiting
reg [7:0] rx_byte;

wire       dlab  = lcr[7];
// Registers live in the first 8 bytes of the 4 KB page at the UART's base address;
// other offsets read 0 and ignore writes.
wire       w_hit = (m_axi_awaddr[11:3] == 9'd0);
wire       r_hit = (m_axi_araddr[11:3] == 9'd0);
wire [2:0] woff  = m_axi_awaddr[2:0];
wire [2:0] roff  = m_axi_araddr[2:0];
wire [7:0] wbyte = m_axi_wdata[7:0];    // byte stores arrive replicated in all lanes
wire       wr    = m_axi_awvalid & m_axi_wvalid;
wire       rd_req  = m_axi_arvalid;     // address phase (arready is tied high)
wire       rd_resp = m_axi_rready;      // data phase (rvalid is tied high)

wire [3:0] iir_id = (ier[0] & rx_have) ? 4'b0100 :   // received data available
                    (ier[1])           ? 4'b0010 :   // transmitter empty (always)
                                         4'b0001 ;   // nothing pending
reg  [7:0] reg_rdata;
always @(*) begin
    if (!r_hit) reg_rdata = 8'h00;
    else case (roff)
        3'd0: reg_rdata = dlab ? dll : (rx_have ? rx_byte : 8'h00);
        3'd1: reg_rdata = dlab ? dlm : ier;
        3'd2: reg_rdata = {fcr[0] ? 2'b11 : 2'b00, 2'b00, iir_id};
        3'd3: reg_rdata = lcr;
        3'd4: reg_rdata = mcr;
        3'd5: reg_rdata = {1'b0, 1'b1, 1'b1, 4'b0000, rx_have};   // TEMT, THRE, DR
        3'd6: reg_rdata = 8'hb0;                                  // DCD, DSR, CTS
        default: reg_rdata = scr;
    endcase
end

wire [`NOC_DATA_WIDTH-1:0] axi_rdata = mode16550 ? {{(`NOC_DATA_WIDTH-8){1'b0}}, reg_rdata}
                                                 : `NOC_DATA_WIDTH'hef;

always @(posedge clk) begin
    if (!rst_n) begin
        ier <= 8'h00; lcr <= 8'h00; mcr <= 8'h00; scr <= 8'h00;
        dll <= 8'h00; dlm <= 8'h00; fcr <= 8'h00;
        rx_have <= 1'b0; rx_byte <= 8'h00;
    end else begin
        // ---- output and register writes
        if (!mode16550) begin
            if (wr & (m_axi_awaddr[2:0] == 3'b0)) begin           // original behaviour
                $fwrite(file, "%c", m_axi_wdata[7:0]);
                $fflush(file);
            end
        end else if (wr & w_hit) begin
            case (woff)
                3'd0: if (dlab) dll <= wbyte;
                      else begin
                          $fwrite(file, "%c", wbyte);
                          $fflush(file);
                      end
                3'd1: if (dlab) dlm <= wbyte; else ier <= wbyte & 8'h0f;
                3'd2: fcr <= wbyte;          // FIFO reset bits ignored: the file is the FIFO
                3'd3: lcr <= wbyte;
                3'd4: mcr <= wbyte & 8'h1f;
                3'd7: scr <= wbyte;
                default: ;                   // LSR, MSR: read-only
            endcase
        end

        // ---- input: look for the next byte when software polls LSR
        // The file is opened fresh each time: it may not exist yet, may have grown, and
        // after a checkpoint restore it's the copy in the restored run's folder.
        if (mode16550 & rd_req & r_hit & (roff == 3'd5) & !rx_have) begin
            in_fd = $fopen(in_name, "r");
            if (in_fd != 0) begin
                c = $fseek(in_fd, in_pos, 0);
                c = $fgetc(in_fd);
                $fclose(in_fd);
                if (c >= 0) begin
                    rx_have <= 1'b1;
                    rx_byte <= c[7:0];
                end
            end
        end
        // ---- reading RBR takes the byte
        if (mode16550 & rd_resp & r_hit & (roff == 3'd0) & !dlab & rx_have) begin
            rx_have <= 1'b0;
            in_pos  <= in_pos + 1;
        end
    end
end

noc_axilite_bridge #(
 .SLAVE_RESP_BYTEWIDTH (1)
) noc_axilite_bridge (
    .clk                    (clk),
    .rst                    (~rst_n),

    .splitter_bridge_val    (src_uart_noc2_val),
    .splitter_bridge_data   (src_uart_noc2_data),
    .bridge_splitter_rdy    (src_uart_noc2_rdy),

    .bridge_splitter_val    (uart_dst_noc3_val),
    .bridge_splitter_data   (uart_dst_noc3_data),
    .splitter_bridge_rdy    (uart_dst_noc3_rdy),

    //axi lite signals
    //write address channel
    .m_axi_awaddr           (m_axi_awaddr),
    .m_axi_awvalid          (m_axi_awvalid),
    .m_axi_awready          (1'b1),

    //write data channel
    .m_axi_wdata            (m_axi_wdata),
    .m_axi_wstrb            (),
    .m_axi_wvalid           (m_axi_wvalid),
    .m_axi_wready           (1'b1),

    //read address channel
    .m_axi_araddr           (m_axi_araddr),
    .m_axi_arvalid          (m_axi_arvalid),
    .m_axi_arready          (1'b1),

    //read data channel
    .m_axi_rdata            (axi_rdata),
    .m_axi_rresp            (2'b0),
    .m_axi_rvalid           (1'b1),
    .m_axi_rready           (m_axi_rready),

    //write response channel
    .m_axi_bresp            (2'b0),
    .m_axi_bvalid           (1'b1),
    .m_axi_bready           (),
    // non-axi-lite signals
    .w_reqbuf_size          (),
    .r_reqbuf_size          ()
);



endmodule
