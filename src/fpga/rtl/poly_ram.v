// Polynomial memory: 64 slots x 256 coefficients x 23 bits, true dual port, 1-clock read latency.
// Address = {slot[5:0], index[7:0]}.
module poly_ram (
    input  wire        clk,
    input  wire [13:0] addr_a, input wire we_a, input wire [22:0] din_a, output reg [22:0] dout_a,
    input  wire [13:0] addr_b, input wire we_b, input wire [22:0] din_b, output reg [22:0] dout_b
);
    (* ram_style = "block" *) reg [22:0] mem [0:16383];

    always @(posedge clk) begin
        if (we_a) mem[addr_a] <= din_a;
        dout_a <= mem[addr_a];
    end
    always @(posedge clk) begin
        if (we_b) mem[addr_b] <= din_b;
        dout_b <= mem[addr_b];
    end
endmodule
