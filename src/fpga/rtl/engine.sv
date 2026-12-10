// Executes one instruction (op_t in isa.sv) at a time: pulse `start` with the operands,
// and `busy` drops when the instruction is done. The operands must stay as they are until
// then (the sequencer only changes them when it starts an instruction).
//
// The work is done by four units. Each one implements a group of instructions and can be
// reviewed on its own; the table at the top of each file says what every instruction
// reads and writes.
//
//   engine_poly.sv        polynomial arithmetic, NTT, Power2Round
//   engine_decompose.sv   norm checks, MakeHint, w1Encode
//   engine_hash.sv        SHAKE input / output, the samplers
//   engine_io.sv          UART, flash, byte memory
//
// This file only holds what the units share, and connects it to the unit that is running:
//
//   polynomial RAM   64 slots x 256 coefficients   all four units
//   byte RAM         512 bytes                     decompose (write), hash, io
//   SHAKE core                                     hash, decompose (absorb only)
//   reject flag                                    set by decompose and io
//
// All key material lives only in the two RAMs (memory map: isa.sv) and, while a hash is
// being computed, in the SHAKE state.
module engine
    import mldsa_math::*;
    import isa::*;
#(
    parameter int RX_TIMEOUT = 100_000_000  // clocks between host bytes before RX gives up
) (
    input  logic        clk,

    input  logic        start,
    input  op_t         op,
    input  logic [5:0]  d,              // polynomial slots
    input  logic [5:0]  a,
    input  logic [5:0]  b,
    input  logic [15:0] imm,
    input  logic [7:0]  len,
    output logic        busy,
    output logic        rej,            // sticky reject flag (CHK_*, MAKEHINT, BYTES_CMP)
    input  logic        clr_rej,
    output logic        abort,          // the instruction was an RX that timed out

    input  logic [7:0]  rx_data,
    input  logic        rx_valid,
    output logic [7:0]  tx_data,
    output logic        tx_start,
    input  logic        tx_busy,

    input  logic [7:0]  rnd_data,
    input  logic        rnd_valid,

    output logic [15:0] key_id,         // first two bytes of rho (public)

    output logic        flash_cs_n,
    output logic        flash_sck,
    output logic        flash_mosi,
    input  logic        flash_miso
);

    // ---- which unit runs which instruction

    typedef enum logic [1:0] {
        U_POLY,
        U_DEC,
        U_HASH,
        U_IO
    } unit_t;

    function automatic unit_t unit_of(op_t o);
        case (o)
            P_ZERO, P_COPY, P_ADD, P_SUB, P_MUL, P_MAC, P_NTT, P_INTT, P_POWER2ROUND:
                return U_POLY;
            P_MAKEHINT, CHK_Z, CHK_LOW, CHK_CT0, H_W1:
                return U_DEC;
            H_INIT, H_ABSORB, H_BYTE, H_NONCE, H_TRNG, H_FINISH, H_SQUEEZE,
            SAMPLE_A, SAMPLE_ETA, SAMPLE_MASK, SAMPLE_BALL:
                return U_HASH;
            default:    // RX, TX, TX_BYTE, TX_PACK, FL_*, BYTES_ZERO, BYTES_CMP
                return U_IO;
        endcase
    endfunction

    // The unit of the instruction that is running, or that ran last. A unit's last write
    // arrives one clock after its busy drops, so the RAMs stay connected to it until the
    // next instruction starts.
    unit_t active = U_IO;

    always_ff @(posedge clk) begin
        if (start) begin
            active <= unit_of(op);
        end
    end

    logic poly_busy, dec_busy, hash_busy, io_busy;
    assign busy = poly_busy || dec_busy || hash_busy || io_busy;

    // ---- reject flag

    logic rej_q = 0;
    logic dec_reject, io_reject;
    assign rej = rej_q || dec_reject || io_reject;

    always_ff @(posedge clk) begin
        if (clr_rej) begin
            rej_q <= 0;
        end
        if (dec_reject || io_reject) begin
            rej_q <= 1;
        end
    end

    // ---- polynomial RAM: both ports go to the running unit

    logic [13:0] poly_pa_addr, poly_pb_addr;
    logic        poly_pa_we,   poly_pb_we;
    coeff_t      poly_pa_din,  poly_pb_din;
    logic [13:0] dec_pa_addr,  dec_pb_addr;
    logic [13:0] hash_pa_addr, hash_pb_addr;
    logic        hash_pa_we,   hash_pb_we;
    coeff_t      hash_pa_din,  hash_pb_din;
    logic [13:0] io_pa_addr;

    logic [13:0] pa_addr, pb_addr;
    logic        pa_we,   pb_we;
    coeff_t      pa_din,  pb_din;
    coeff_t      pa_dout, pb_dout;

    always_comb begin
        pa_we  = 0;
        pb_we  = 0;
        pa_din = poly_pa_din;
        pb_din = poly_pb_din;
        case (active)
            U_POLY: begin
                pa_addr = poly_pa_addr;
                pb_addr = poly_pb_addr;
                pa_we   = poly_pa_we;
                pb_we   = poly_pb_we;
            end
            U_DEC: begin
                pa_addr = dec_pa_addr;
                pb_addr = dec_pb_addr;
            end
            U_HASH: begin
                pa_addr = hash_pa_addr;
                pb_addr = hash_pb_addr;
                pa_we   = hash_pa_we;
                pb_we   = hash_pb_we;
                pa_din  = hash_pa_din;
                pb_din  = hash_pb_din;
            end
            default: begin
                pa_addr = io_pa_addr;
                pb_addr = poly_pb_addr;     // port B is not used
            end
        endcase
    end

    poly_ram u_pram (
        .clk,
        .addr_a (pa_addr),
        .we_a   (pa_we),
        .din_a  (pa_din),
        .dout_a (pa_dout),
        .addr_b (pb_addr),
        .we_b   (pb_we),
        .din_b  (pb_din),
        .dout_b (pb_dout)
    );

    // ---- byte RAM: one write port, two read ports (the second one only for BYTES_CMP)

    logic [7:0] bmem [512];

    logic       dec_bw_en,   hash_bw_en,   io_bw_en;
    logic [8:0] dec_bw_addr, hash_bw_addr, io_bw_addr;
    logic [7:0] dec_bw_data, hash_bw_data, io_bw_data;

    logic       bw_en;
    logic [8:0] bw_addr;
    logic [7:0] bw_data;

    always_comb begin
        case (active)
            U_DEC: begin
                bw_en   = dec_bw_en;
                bw_addr = dec_bw_addr;
                bw_data = dec_bw_data;
            end
            U_HASH: begin
                bw_en   = hash_bw_en;
                bw_addr = hash_bw_addr;
                bw_data = hash_bw_data;
            end
            U_IO: begin
                bw_en   = io_bw_en;
                bw_addr = io_bw_addr;
                bw_data = io_bw_data;
            end
            default: begin
                bw_en   = 0;
                bw_addr = io_bw_addr;
                bw_data = io_bw_data;
            end
        endcase
    end

    always_ff @(posedge clk) begin
        if (bw_en) begin
            bmem[bw_addr] <= bw_data;
        end
    end

    logic [8:0] hash_b_addr, io_b_addr, io_c_addr;
    logic [8:0] b_addr;
    logic [7:0] b_rdata, c_rdata;
    assign b_addr  = (active == U_HASH) ? hash_b_addr : io_b_addr;
    assign b_rdata = bmem[b_addr];
    assign c_rdata = bmem[io_c_addr];

    assign key_id = {bmem[B_RHO], bmem[B_RHO + 1]};

    // ---- SHAKE: commands come from the hash unit; H_W1 (decompose unit) absorbs too

    logic       hash_sh_init, hash_sh_256, hash_sh_abs, hash_sh_fin, hash_sh_next;
    logic [7:0] hash_sh_in;
    logic       dec_sh_abs;
    logic [7:0] dec_sh_in;

    logic       sh_abs;
    logic [7:0] sh_in;
    logic [7:0] sh_out;
    logic       sh_ready;
    assign sh_abs = hash_sh_abs || dec_sh_abs;
    assign sh_in  = (active == U_DEC) ? dec_sh_in : hash_sh_in;

    shake u_shake (
        .clk,
        .init     (hash_sh_init),
        .shake256 (hash_sh_256),
        .absorb   (sh_abs),
        .in_byte  (sh_in),
        .finish   (hash_sh_fin),
        .next     (hash_sh_next),
        .out_byte (sh_out),
        .ready    (sh_ready)
    );

    // Ready for a new command. A command pulsed in the last clock hasn't reached `ready` yet.
    logic sh_rdy;
    assign sh_rdy = sh_ready && !(hash_sh_init || sh_abs || hash_sh_fin || hash_sh_next);

    // ---- RX timeout: only counts for the instruction that has just run

    logic io_abort;
    assign abort = io_abort && (active == U_IO);

    // ---- the units

    engine_poly u_poly (
        .clk,
        .start   (start && unit_of(op) == U_POLY),
        .op,
        .d,
        .a,
        .b,
        .busy    (poly_busy),
        .pa_addr (poly_pa_addr),
        .pa_we   (poly_pa_we),
        .pa_din  (poly_pa_din),
        .pa_dout,
        .pb_addr (poly_pb_addr),
        .pb_we   (poly_pb_we),
        .pb_din  (poly_pb_din),
        .pb_dout
    );

    engine_decompose u_dec (
        .clk,
        .start   (start && unit_of(op) == U_DEC),
        .op,
        .a,
        .b,
        .imm,
        .busy    (dec_busy),
        .reject  (dec_reject),
        .pa_addr (dec_pa_addr),
        .pa_dout,
        .pb_addr (dec_pb_addr),
        .pb_dout,
        .bw_en   (dec_bw_en),
        .bw_addr (dec_bw_addr),
        .bw_data (dec_bw_data),
        .sh_rdy,
        .sh_abs  (dec_sh_abs),
        .sh_in   (dec_sh_in)
    );

    engine_hash u_hash (
        .clk,
        .start   (start && unit_of(op) == U_HASH),
        .op,
        .d,
        .imm,
        .len,
        .busy    (hash_busy),
        .sh_rdy,
        .sh_out,
        .sh_init (hash_sh_init),
        .sh_256  (hash_sh_256),
        .sh_abs  (hash_sh_abs),
        .sh_in   (hash_sh_in),
        .sh_fin  (hash_sh_fin),
        .sh_next (hash_sh_next),
        .rnd_data,
        .rnd_valid,
        .b_addr  (hash_b_addr),
        .b_rdata,
        .bw_en   (hash_bw_en),
        .bw_addr (hash_bw_addr),
        .bw_data (hash_bw_data),
        .pa_addr (hash_pa_addr),
        .pa_we   (hash_pa_we),
        .pa_din  (hash_pa_din),
        .pa_dout,
        .pb_addr (hash_pb_addr),
        .pb_we   (hash_pb_we),
        .pb_din  (hash_pb_din)
    );

    engine_io #(
        .RX_TIMEOUT(RX_TIMEOUT)
    ) u_io (
        .clk,
        .start   (start && unit_of(op) == U_IO),
        .op,
        .d,
        .a,
        .imm,
        .len,
        .busy    (io_busy),
        .reject  (io_reject),
        .abort   (io_abort),
        .rx_data,
        .rx_valid,
        .tx_data,
        .tx_start,
        .tx_busy,
        .flash_cs_n,
        .flash_sck,
        .flash_mosi,
        .flash_miso,
        .b_addr  (io_b_addr),
        .b_rdata,
        .c_addr  (io_c_addr),
        .c_rdata,
        .bw_en   (io_bw_en),
        .bw_addr (io_bw_addr),
        .bw_data (io_bw_data),
        .pa_addr (io_pa_addr),
        .pa_dout
    );

endmodule
