// Byte-level SPI master (mode 0) for the Basys 3 configuration flash.
// The engine sequences the flash commands; this module only moves bytes and drives CS.
//   cs_set pulse : cs_n <= !cs_sel, then busy for 32 clocks (CS setup / deselect time)
//   go pulse     : shift din out MSB first while shifting dout in
// SCK = clk / (2 * HALF). After power-up it sends 8 dummy clocks with CS high (the first
// USRCCLKO edges after configuration are swallowed by STARTUPE2).
module spi_flash #(
    parameter HALF = 4                          // 12.5 MHz SCK at 100 MHz
) (
    input  wire       clk,
    input  wire       cs_set,
    input  wire       cs_sel,
    input  wire       go,
    input  wire [7:0] din,
    output reg  [7:0] dout = 0,
    output reg        busy = 1,
    output reg        cs_n = 1,
    output reg        sck  = 0,
    output reg        mosi = 0,
    input  wire       miso
);
    localparam IDLE = 2'd0, XFER = 2'd1, GAP = 2'd2;
    reg [1:0] mode = XFER;                       // power-up: one dummy byte, CS high
    reg [3:0] div  = 0;
    reg [2:0] nbit = 0;
    reg [7:0] sh   = 0;
    reg [4:0] gap  = 0;
    reg       miso_r = 0;

    always @(posedge clk) begin
        miso_r <= miso;
        case (mode)
        IDLE:
            if (cs_set) begin
                cs_n <= !cs_sel; gap <= 0; busy <= 1; mode <= GAP;
            end else if (go) begin
                sh <= din; mosi <= din[7]; nbit <= 0; div <= 0; busy <= 1; mode <= XFER;
            end
        XFER: begin
            div <= div + 1'b1;
            if (div == HALF - 1) begin
                div <= 0;
                if (!sck) sck <= 1;
                else begin                      // falling edge: take the bit sampled while high
                    sck  <= 0;
                    sh   <= {sh[6:0], miso_r};
                    mosi <= sh[6];
                    nbit <= nbit + 1'b1;
                    if (nbit == 7) begin dout <= {sh[6:0], miso_r}; gap <= 5'd28; mode <= GAP; end
                end
            end
        end
        GAP: begin
            gap <= gap + 1'b1;
            if (gap == 5'd31) begin busy <= 0; mode <= IDLE; end
        end
        default: mode <= IDLE;
        endcase
    end
endmodule
