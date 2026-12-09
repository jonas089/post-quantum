// Entropy source: 8 free-running ring oscillators of different lengths, XORed, sampled
// by clk and decimated (32 samples XORed per bit). Emits one byte every 256 clocks.
// The output is only ever absorbed into SHAKE256 (with host entropy for key generation),
// never used raw. Simulation (`SIM`) replaces the oscillators with an LFSR.
module trng (
    input  wire       clk,
    output reg  [7:0] data  = 0,
    output reg        valid = 0
);
    wire raw;
`ifdef SIM
    reg [31:0] lfsr = 32'hACE1_2468;
    always @(posedge clk) lfsr <= {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
    assign raw = lfsr[0];
`else
    wire [7:0] ro_out;
    genvar r, s;
    generate
        for (r = 0; r < 8; r = r + 1) begin : ro
            localparam STAGES = 3 + 2*r;            // 3, 5, ... 17 inverters
            (* DONT_TOUCH = "true", ALLOW_COMBINATORIAL_LOOPS = "true" *) wire [STAGES-1:0] n;
            for (s = 0; s < STAGES; s = s + 1) begin : inv
                (* DONT_TOUCH = "true" *)
                LUT1 #(.INIT(2'b01)) u (.O(n[(s+1) % STAGES]), .I0(n[s]));
            end
            assign ro_out[r] = n[0];
        end
    endgenerate
    (* ASYNC_REG = "true" *) reg [7:0] s1 = 0, s2 = 0;
    always @(posedge clk) begin s1 <= ro_out; s2 <= s1; end
    assign raw = ^s2;
`endif

    reg       bit_acc = 0;
    reg [4:0] dec = 0;
    reg [2:0] nbits = 0;
    reg [7:0] sh = 0;
    always @(posedge clk) begin
        valid   <= 0;
        bit_acc <= bit_acc ^ raw;
        dec     <= dec + 1'b1;
        if (dec == 5'd31) begin
            bit_acc <= 0;
            sh    <= {sh[6:0], bit_acc ^ raw};
            nbits <= nbits + 1'b1;
            if (nbits == 3'd7) begin
                data  <= {sh[6:0], bit_acc ^ raw};
                valid <= 1;
            end
        end
    end
endmodule
