// 8N1 UART receiver. `valid` pulses for one clock when `data` holds a new byte.
module uart_rx #(
    parameter CLKS_PER_BIT = 868            // 100 MHz / 115200 baud
) (
    input  wire       clk,
    input  wire       rx,
    output reg  [7:0] data  = 8'd0,
    output reg        valid = 1'b0
);
    localparam W = $clog2(CLKS_PER_BIT);
    localparam IDLE = 2'd0, START = 2'd1, DATA = 2'd2, STOP = 2'd3;

    // Two-flop synchronizer: rx is asynchronous to clk.
    reg rx_meta = 1'b1, rx_s = 1'b1;
    always @(posedge clk) begin
        rx_meta <= rx;
        rx_s    <= rx_meta;
    end

    reg [1:0]   state = IDLE;
    reg [W-1:0] cnt   = 0;
    reg [2:0]   bitn  = 0;

    always @(posedge clk) begin
        valid <= 1'b0;
        case (state)
            IDLE: if (!rx_s) begin
                cnt   <= 0;
                state <= START;
            end
            START: if (cnt == CLKS_PER_BIT/2 - 1) begin   // middle of start bit
                cnt   <= 0;
                bitn  <= 0;
                state <= rx_s ? IDLE : DATA;              // glitch -> back to idle
            end else cnt <= cnt + 1'b1;
            DATA: if (cnt == CLKS_PER_BIT - 1) begin      // middle of a data bit
                cnt  <= 0;
                data <= {rx_s, data[7:1]};                // LSB first
                if (bitn == 3'd7) state <= STOP;
                else              bitn  <= bitn + 1'b1;
            end else cnt <= cnt + 1'b1;
            STOP: if (cnt == CLKS_PER_BIT - 1) begin      // middle of stop bit
                valid <= rx_s;                            // drop framing errors
                state <= IDLE;
            end else cnt <= cnt + 1'b1;
        endcase
    end
endmodule
