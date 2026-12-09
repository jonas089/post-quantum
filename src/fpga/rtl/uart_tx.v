// 8N1 UART transmitter. Pulse `start` while !busy to send `data`.
module uart_tx #(
    parameter CLKS_PER_BIT = 868
) (
    input  wire       clk,
    input  wire [7:0] data,
    input  wire       start,
    output wire       tx,
    output wire       busy
);
    localparam W = $clog2(CLKS_PER_BIT);

    reg [9:0]   shreg = 10'h3FF;   // idle line is high
    reg [3:0]   nbits = 0;
    reg [W-1:0] cnt   = 0;

    assign tx   = shreg[0];
    assign busy = (nbits != 0);

    always @(posedge clk) begin
        if (!busy) begin
            if (start) begin
                shreg <= {1'b1, data, 1'b0};          // stop, data (LSB first), start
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
