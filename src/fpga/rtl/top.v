// Basys 3 ML-DSA-65 hardware key.
//   btnC        : approve a pending sign / rotate request (LEDs blink while waiting)
//   7-segment   : key ID (first two bytes of rho), "----" when no key is loaded
//   led[0]      : key loaded     led[1] : busy
//   QSPI flash  : holds the bitstream and, in its last 64 KB sector, the key seed
// See hwkey.v for the UART protocol.
module top #(
    parameter CLKS_PER_BIT = 100,               // 1 Mbaud @ 100 MHz
    parameter TEST_MODE    = 0,
    parameter BTN_TIMEOUT  = 1_000_000_000,     // 10 s
    parameter DEBOUNCE     = 1_000_000,         // 10 ms
    parameter RX_TIMEOUT   = 100_000_000        // 1 s
) (
    input  wire        clk,
    input  wire        btnC,
    input  wire        uart_rx,
    output wire        uart_tx,
    output wire [15:0] led,
    output wire [6:0]  seg,
    output wire [3:0]  an,
    output wire        dp,
    output wire        qspi_cs,                 // configuration flash, used as plain SPI
    output wire        qspi_dq0,                // MOSI
    input  wire        qspi_dq1,                // MISO
    output wire        qspi_dq2,                // WP#   (inactive)
    output wire        qspi_dq3                 // HOLD# (inactive)
);
    // ---- UART
    wire [7:0] rx_data, tx_data;
    wire       rx_valid, tx_start, tx_busy;
    uart_rx #(.CLKS_PER_BIT(CLKS_PER_BIT)) u_rx (.clk(clk), .rx(uart_rx), .data(rx_data), .valid(rx_valid));
    uart_tx #(.CLKS_PER_BIT(CLKS_PER_BIT)) u_tx (.clk(clk), .data(tx_data), .start(tx_start), .tx(uart_tx), .busy(tx_busy));

    // ---- entropy
    wire [7:0] rnd_data;
    wire       rnd_valid;
    trng u_trng (.clk(clk), .data(rnd_data), .valid(rnd_valid));

    // ---- button: synchronize, debounce, pulse on press
    reg [1:0]  bsync = 0;
    reg        bstable = 0, bprev = 0;
    reg [$clog2(DEBOUNCE+1)-1:0] bcnt = 0;
    always @(posedge clk) begin
        bsync <= {bsync[0], btnC};
        bprev <= bstable;
        if (bsync[1] == bstable) bcnt <= 0;
        else if (bcnt == DEBOUNCE) begin bstable <= bsync[1]; bcnt <= 0; end
        else bcnt <= bcnt + 1'b1;
    end
    wire btn_press = bstable && !bprev;

    // ---- key
    wire        key_valid, waiting_btn, busy;
    wire [15:0] key_id;
    wire        flash_sck;
    hwkey #(.TEST_MODE(TEST_MODE), .BTN_TIMEOUT(BTN_TIMEOUT), .RX_TIMEOUT(RX_TIMEOUT)) u_key (
        .clk(clk), .rx_data(rx_data), .rx_valid(rx_valid),
        .tx_data(tx_data), .tx_start(tx_start), .tx_busy(tx_busy),
        .rnd_data(rnd_data), .rnd_valid(rnd_valid), .btn_press(btn_press),
        .key_valid(key_valid), .waiting_btn(waiting_btn), .busy(busy), .key_id(key_id),
        .flash_cs_n(qspi_cs), .flash_sck(flash_sck), .flash_mosi(qspi_dq0), .flash_miso(qspi_dq1));
    assign qspi_dq2 = 1'b1;
    assign qspi_dq3 = 1'b1;

    // the flash clock pin (CCLK) is only reachable through STARTUPE2
`ifndef SIM
    STARTUPE2 #(.PROG_USR("FALSE"), .SIM_CCLK_FREQ(0.0)) u_startup (
        .CFGCLK(), .CFGMCLK(), .EOS(), .PREQ(),
        .CLK(1'b0), .GSR(1'b0), .GTS(1'b0), .KEYCLEARB(1'b1), .PACK(1'b0),
        .USRCCLKO(flash_sck), .USRCCLKTS(1'b0), .USRDONEO(1'b1), .USRDONETS(1'b1));
`endif

    // ---- LEDs and display
    reg [25:0] tick = 0;
    always @(posedge clk) tick <= tick + 1'b1;
    assign led = waiting_btn ? {16{tick[23]}} : {14'd0, busy, key_valid};

    function [6:0] hex7(input [3:0] h);           // active-high gfedcba
        case (h)
            4'h0: hex7 = 7'h3F; 4'h1: hex7 = 7'h06; 4'h2: hex7 = 7'h5B; 4'h3: hex7 = 7'h4F;
            4'h4: hex7 = 7'h66; 4'h5: hex7 = 7'h6D; 4'h6: hex7 = 7'h7D; 4'h7: hex7 = 7'h07;
            4'h8: hex7 = 7'h7F; 4'h9: hex7 = 7'h6F; 4'hA: hex7 = 7'h77; 4'hB: hex7 = 7'h7C;
            4'hC: hex7 = 7'h39; 4'hD: hex7 = 7'h5E; 4'hE: hex7 = 7'h79; default: hex7 = 7'h71;
        endcase
    endfunction
    wire [1:0] digit  = tick[17:16];
    wire [3:0] nibble = key_id[4*(3-digit) +: 4];  // leftmost digit = high nibble of rho[0]
    assign an  = ~(4'b0001 << (3 - digit));
    assign seg = ~(key_valid ? hex7(nibble) : 7'h40);
    assign dp  = 1'b1;
endmodule
