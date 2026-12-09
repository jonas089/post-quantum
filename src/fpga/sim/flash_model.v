// Behavioral SPI NOR flash (mode 0), just enough for the key record: 03 read, 06 write
// enable, 05 status, 02 page program, D8 64 KB sector erase. Only sector 0x3F is stored;
// everything else reads as erased (FF). Erase / program set WIP for a while, like a real chip.
`timescale 1ns/1ps
module flash_model (
    input  wire cs_n,
    input  wire sck,
    input  wire mosi,
    output reg  miso = 1'b0
);
    localparam [7:0] SECTOR = 8'h3F;
    localparam ERASE_NS = 300_000, PROG_NS = 20_000;

    reg [7:0]  mem [0:65535];
    reg [7:0]  cmd = 0, inb = 0, outb = 8'hFF;
    reg [2:0]  bitn = 0;
    integer    nbyte = 0;
    reg [23:0] addr = 0;
    reg        wel = 0;
    realtime   busy_until = 0;
    integer    k, erases = 0, programs = 0;

    initial for (k = 0; k < 65536; k = k + 1) mem[k] = 8'hFF;

    function wip(input dummy); wip = ($realtime < busy_until); endfunction

    function [7:0] rd(input [23:0] a);
        rd = (a[23:16] == SECTOR) ? mem[a[15:0]] : 8'hFF;
    endfunction

    always @(negedge cs_n) begin bitn = 0; nbyte = 0; outb = 8'hFF; end

    always @(posedge cs_n) begin
        if (nbyte >= 1 && !wip(0)) begin
            if (cmd == 8'h06) wel = 1;
            if (cmd == 8'hD8 && wel && nbyte == 4) begin
                if (addr[23:16] == SECTOR) for (k = 0; k < 65536; k = k + 1) mem[k] = 8'hFF;
                busy_until = $realtime + ERASE_NS; wel = 0; erases = erases + 1;
            end
            if (cmd == 8'h02 && wel && nbyte > 4) begin
                busy_until = $realtime + PROG_NS; wel = 0; programs = programs + 1;
            end
        end
    end

    always @(posedge sck) if (!cs_n) begin
        inb = {inb[6:0], mosi};
        bitn = bitn + 1'b1;
        if (bitn == 0) begin                       // a full byte arrived
            if (nbyte == 0) cmd = inb;
            else if (nbyte <= 3) addr = {addr[15:0], inb};
            else if (cmd == 8'h02 && wel && !wip(0)) begin   // program: bits can only go 1 -> 0
                if (addr[23:16] == SECTOR) mem[addr[15:0]] = mem[addr[15:0]] & inb;
                addr[7:0] = addr[7:0] + 1'b1;               // wraps inside the page
            end
            nbyte = nbyte + 1;
            // next byte to shift out
            if (cmd == 8'h05)                         outb = {6'd0, wel, wip(0)};
            else if (cmd == 8'h03 && nbyte >= 4)      begin outb = rd(addr); addr = addr + 1'b1; end
            else                                      outb = 8'hFF;
        end
    end

    always @(negedge sck) if (!cs_n) miso <= outb[7 - bitn];
endmodule
