// Basys 3 ML-DSA-65 hardware key: board pins, button, LEDs and the 7-segment display.
//
//   btnC         approve a pending sign / rotate / wipe (all LEDs blink while waiting)
//   7-segment    key ID (first two bytes of rho), "----" when no key is loaded
//   led[0]       a key is loaded
//   led[1]       busy
//   QSPI flash   holds the bitstream and, in its last 64 KB sector, the key seed
//
// What the key does, and the UART protocol, is in commands.sv.
// Hardware entry point. The program the hardware runs, and every source file: rtl/files.f.
module top #(
    parameter int CLKS_PER_BIT = 100,            // 1 Mbaud at 100 MHz
    parameter bit TEST_MODE    = 0,
    parameter int BTN_TIMEOUT  = 1_000_000_000,  // 10 s
    parameter int DEBOUNCE     = 1_000_000,      // 10 ms
    parameter int RX_TIMEOUT   = 100_000_000     // 1 s
) (
    input  logic        clk,
    input  logic        btnC,
    input  logic        uart_rx,
    output logic        uart_tx,
    output logic [15:0] led,
    output logic [6:0]  seg,
    output logic [3:0]  an,
    output logic        dp,

    // configuration flash, used as a plain SPI flash
    output logic        qspi_cs,
    output logic        qspi_dq0,   // MOSI
    input  logic        qspi_dq1,   // MISO
    output logic        qspi_dq2,   // WP#, held inactive
    output logic        qspi_dq3    // HOLD#, held inactive
);

    logic [7:0] rx_data;
    logic       rx_valid;
    logic [7:0] tx_data;
    logic       tx_start;
    logic       tx_busy;

    uart_rx #(
        .CLKS_PER_BIT(CLKS_PER_BIT)
    ) u_rx (
        .clk,
        .rx    (uart_rx),
        .data  (rx_data),
        .valid (rx_valid)
    );

    uart_tx #(
        .CLKS_PER_BIT(CLKS_PER_BIT)
    ) u_tx (
        .clk,
        .data  (tx_data),
        .start (tx_start),
        .tx    (uart_tx),
        .busy  (tx_busy)
    );

    logic [7:0] rnd_data;
    logic       rnd_valid;

    trng u_trng (
        .clk,
        .data  (rnd_data),
        .valid (rnd_valid)
    );

    // Synchronize, debounce, and pulse for one clock on each press.
    logic [1:0]                      bsync   = 0;
    logic                            bstable = 0;
    logic                            bprev   = 0;
    logic [$clog2(DEBOUNCE + 1)-1:0] bcnt    = 0;
    logic                            btn_press;

    always_ff @(posedge clk) begin
        bsync <= {bsync[0], btnC};
        bprev <= bstable;
        if (bsync[1] == bstable) begin
            bcnt <= 0;
        end else if (bcnt == DEBOUNCE) begin
            bstable <= bsync[1];
            bcnt    <= 0;
        end else begin
            bcnt <= bcnt + 1'b1;
        end
    end

    assign btn_press = bstable && !bprev;

    logic        key_valid;
    logic        waiting_btn;
    logic        busy;
    logic [15:0] key_id;
    logic        flash_sck;

    sequencer #(
        .TEST_MODE   (TEST_MODE),
        .BTN_TIMEOUT (BTN_TIMEOUT),
        .RX_TIMEOUT  (RX_TIMEOUT)
    ) u_key (
        .clk,
        .rx_data,
        .rx_valid,
        .tx_data,
        .tx_start,
        .tx_busy,
        .rnd_data,
        .rnd_valid,
        .btn_press,
        .key_valid,
        .waiting_btn,
        .busy,
        .key_id,
        .flash_cs_n (qspi_cs),
        .flash_sck,
        .flash_mosi (qspi_dq0),
        .flash_miso (qspi_dq1)
    );

    assign qspi_dq2 = 1'b1;
    assign qspi_dq3 = 1'b1;

    // The flash clock pin (CCLK) can only be driven through STARTUPE2.
`ifndef SIM
    STARTUPE2 #(
        .PROG_USR      ("FALSE"),
        .SIM_CCLK_FREQ (0.0)
    ) u_startup (
        .CFGCLK    (),
        .CFGMCLK   (),
        .EOS       (),
        .PREQ      (),
        .CLK       (1'b0),
        .GSR       (1'b0),
        .GTS       (1'b0),
        .KEYCLEARB (1'b1),
        .PACK      (1'b0),
        .USRCCLKO  (flash_sck),
        .USRCCLKTS (1'b0),
        .USRDONEO  (1'b1),
        .USRDONETS (1'b1)
    );
`endif

    logic [25:0] tick = 0;

    always_ff @(posedge clk) begin
        tick <= tick + 1'b1;
    end

    assign led = waiting_btn ? {16{tick[23]}} : {14'd0, busy, key_valid};

    // Segments for a hex digit, active high, bit order gfedcba.
    function automatic logic [6:0] hex7(logic [3:0] h);
        case (h)
            4'h0:    return 7'h3F;
            4'h1:    return 7'h06;
            4'h2:    return 7'h5B;
            4'h3:    return 7'h4F;
            4'h4:    return 7'h66;
            4'h5:    return 7'h6D;
            4'h6:    return 7'h7D;
            4'h7:    return 7'h07;
            4'h8:    return 7'h7F;
            4'h9:    return 7'h6F;
            4'hA:    return 7'h77;
            4'hB:    return 7'h7C;
            4'hC:    return 7'h39;
            4'hD:    return 7'h5E;
            4'hE:    return 7'h79;
            default: return 7'h71;
        endcase
    endfunction

    // The four digits are lit one after another; the leftmost shows the high nibble of rho[0].
    logic [1:0] digit;
    logic [3:0] nibble;
    assign digit  = tick[17:16];
    assign nibble = key_id[4 * (3 - digit) +: 4];

    assign an  = ~(4'b0001 << (3 - digit));
    assign seg = ~(key_valid ? hex7(nibble) : 7'h40);   // 7'h40 = "-"
    assign dp  = 1'b1;

endmodule
