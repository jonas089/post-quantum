// REVIEW: PLUMBING. I/O blocks: UART (host link), SPI flash (key record), TRNG (entropy).

// 8N1. `valid` pulses for one clock when `data` holds a new byte.
module uart_rx #(
    parameter int CLKS_PER_BIT = 868   // 100 MHz / 115200 baud
) (
    input  logic       clk,
    input  logic       rx,
    output logic [7:0] data  = 0,
    output logic       valid = 0
);
    localparam int W = $clog2(CLKS_PER_BIT);

    typedef enum logic [1:0] {
        IDLE,
        START,
        DATA,
        STOP
    } state_t;

    // Two-flop synchronizer: rx is asynchronous to clk.
    logic rx_meta = 1;
    logic rx_s    = 1;

    always_ff @(posedge clk) begin
        rx_meta <= rx;
        rx_s    <= rx_meta;
    end

    state_t       state = IDLE;
    logic [W-1:0] cnt   = 0;
    logic [2:0]   bitn  = 0;

    always_ff @(posedge clk) begin
        valid <= 0;
        case (state)
            IDLE: begin
                if (!rx_s) begin
                    cnt   <= 0;
                    state <= START;
                end
            end
            // middle of the start bit; a glitch goes back to idle
            START: begin
                if (cnt == CLKS_PER_BIT / 2 - 1) begin
                    cnt   <= 0;
                    bitn  <= 0;
                    state <= rx_s ? IDLE : DATA;
                end else begin
                    cnt <= cnt + 1'b1;
                end
            end
            // middle of a data bit, LSB first
            DATA: begin
                if (cnt == CLKS_PER_BIT - 1) begin
                    cnt  <= 0;
                    data <= {rx_s, data[7:1]};
                    if (bitn == 3'd7) begin
                        state <= STOP;
                    end else begin
                        bitn <= bitn + 1'b1;
                    end
                end else begin
                    cnt <= cnt + 1'b1;
                end
            end
            // middle of the stop bit; drop the byte on a framing error
            STOP: begin
                if (cnt == CLKS_PER_BIT - 1) begin
                    valid <= rx_s;
                    state <= IDLE;
                end else begin
                    cnt <= cnt + 1'b1;
                end
            end
        endcase
    end
endmodule

// 8N1. Pulse `start` while not `busy` to send `data`.
module uart_tx #(
    parameter int CLKS_PER_BIT = 868
) (
    input  logic       clk,
    input  logic [7:0] data,
    input  logic       start,
    output logic       tx,
    output logic       busy
);
    localparam int W = $clog2(CLKS_PER_BIT);

    logic [9:0]   shreg = 10'h3FF;   // the idle line is high
    logic [3:0]   nbits = 0;
    logic [W-1:0] cnt   = 0;

    assign tx   = shreg[0];
    assign busy = (nbits != 0);

    always_ff @(posedge clk) begin
        if (!busy) begin
            if (start) begin
                shreg <= {1'b1, data, 1'b0};   // stop bit, data (LSB first), start bit
                nbits <= 4'd10;
                cnt   <= 0;
            end
        end else if (cnt == CLKS_PER_BIT - 1) begin
            cnt   <= 0;
            shreg <= {1'b1, shreg[9:1]};
            nbits <= nbits - 1'b1;
        end else begin
            cnt <= cnt + 1'b1;
        end
    end
endmodule

// Byte-level SPI master (mode 0) for the Basys 3 configuration flash. The engine sends
// the flash commands; this module only moves bytes and drives chip select.
//   cs_set pulse:  cs_n <= !cs_sel, then busy for 32 clocks (CS setup / deselect time)
//   go pulse:      shift din out MSB first while shifting dout in
// SCK = clk / (2 * HALF). After power-up it sends 8 dummy clocks with CS high, because the
// first USRCCLKO edges after configuration are swallowed by STARTUPE2.
module spi_flash #(
    parameter int HALF = 4   // 12.5 MHz SCK at 100 MHz
) (
    input  logic       clk,
    input  logic       cs_set,
    input  logic       cs_sel,
    input  logic       go,
    input  logic [7:0] din,
    output logic [7:0] dout = 0,
    output logic       busy = 1,
    output logic       cs_n = 1,
    output logic       sck  = 0,
    output logic       mosi = 0,
    input  logic       miso
);
    typedef enum logic [1:0] {
        IDLE,
        XFER,
        GAP
    } mode_t;

    mode_t      mode   = XFER;   // power-up: one dummy byte with CS high
    logic [3:0] div    = 0;
    logic [2:0] nbit   = 0;
    logic [7:0] sh     = 0;
    logic [4:0] gap    = 0;
    logic       miso_r = 0;

    always_ff @(posedge clk) begin
        miso_r <= miso;
        case (mode)
            IDLE: begin
                if (cs_set) begin
                    cs_n <= !cs_sel;
                    gap  <= 0;
                    busy <= 1;
                    mode <= GAP;
                end else if (go) begin
                    sh   <= din;
                    mosi <= din[7];
                    nbit <= 0;
                    div  <= 0;
                    busy <= 1;
                    mode <= XFER;
                end
            end
            XFER: begin
                div <= div + 1'b1;
                if (div == HALF - 1) begin
                    div <= 0;
                    if (!sck) begin
                        sck <= 1;
                    end else begin
                        // falling edge: take the bit sampled while SCK was high
                        sck  <= 0;
                        sh   <= {sh[6:0], miso_r};
                        mosi <= sh[6];
                        nbit <= nbit + 1'b1;
                        if (nbit == 7) begin
                            dout <= {sh[6:0], miso_r};
                            gap  <= 5'd28;
                            mode <= GAP;
                        end
                    end
                end
            end
            GAP: begin
                gap <= gap + 1'b1;
                if (gap == 5'd31) begin
                    busy <= 0;
                    mode <= IDLE;
                end
            end
            default: begin
                mode <= IDLE;
            end
        endcase
    end
endmodule

// Entropy source: 8 free-running ring oscillators of different lengths, XORed, sampled
// by clk and decimated (32 samples XORed per bit). Emits one byte every 256 clocks.
// The output is only ever absorbed into SHAKE256 (together with host entropy for key
// generation), never used raw. In simulation (SIM) an LFSR replaces the oscillators.
module trng (
    input  logic       clk,
    output logic [7:0] data  = 0,
    output logic       valid = 0
);
    logic raw;

`ifdef SIM
    logic [31:0] lfsr = 32'hACE1_2468;

    always_ff @(posedge clk) begin
        lfsr <= {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
    end

    assign raw = lfsr[0];
`else
    logic [7:0] ro_out;

    for (genvar r = 0; r < 8; r++) begin : ro
        localparam int STAGES = 3 + 2 * r;   // 3, 5, ... 17 inverters
        (* DONT_TOUCH = "true", ALLOW_COMBINATORIAL_LOOPS = "true" *)
        wire [STAGES-1:0] n;
        for (genvar s = 0; s < STAGES; s++) begin : inv
            (* DONT_TOUCH = "true" *)
            LUT1 #(.INIT(2'b01)) u (
                .O  (n[(s + 1) % STAGES]),
                .I0 (n[s])
            );
        end
        assign ro_out[r] = n[0];
    end

    (* ASYNC_REG = "true" *) logic [7:0] s1 = 0;
    (* ASYNC_REG = "true" *) logic [7:0] s2 = 0;

    always_ff @(posedge clk) begin
        s1 <= ro_out;
        s2 <= s1;
    end

    assign raw = ^s2;
`endif

    logic       bit_acc = 0;
    logic [4:0] dec     = 0;
    logic [2:0] nbits   = 0;
    logic [7:0] sh      = 0;

    always_ff @(posedge clk) begin
        valid   <= 0;
        bit_acc <= bit_acc ^ raw;
        dec     <= dec + 1'b1;
        if (dec == 5'd31) begin
            bit_acc <= 0;
            sh      <= {sh[6:0], bit_acc ^ raw};
            nbits   <= nbits + 1'b1;
            if (nbits == 3'd7) begin
                data  <= {sh[6:0], bit_acc ^ raw};
                valid <= 1;
            end
        end
    end
endmodule
