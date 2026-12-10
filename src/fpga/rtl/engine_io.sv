// REVIEW: KEY PROTECTION for the TX* and FL_WRITE rows: these are the only instructions
// that move data out of the chip. Engine unit 4 of 4: UART, SPI flash and byte memory.
// No cryptography here.
//
//   instruction    reads                       writes
//   RX             UART                        bytes[imm .. imm+len)
//   TX             bytes[imm .. imm+len)       UART
//   TX_BYTE        imm                         UART
//   TX_PACK        a                           UART: imm 0 = 10 bits per coefficient (t1, SimpleBitPack),
//                                                    imm 1 = 20 bits of gamma1 - a (z, BitPack)
//   FL_SELECT      imm                         flash chip select: 1 = select, 0 = deselect
//   FL_BYTE        imm                         flash
//   FL_WRITE       bytes[imm .. imm+len)       flash
//   FL_READ        flash                       bytes[imm .. imm+len)
//   FL_WAIT        flash status register       -          returns when the write / erase is done
//   BYTES_ZERO     -                           bytes[imm .. imm+len)
//   BYTES_CMP      bytes[imm .. imm+len),      reject     if the two ranges differ
//                  bytes[8*d .. 8*d+len)
//
// a is a polynomial slot. `reject` is a one-clock pulse; the engine keeps the flag.
//
// State kept between instructions: the flash chip select (FL_SELECT ... FL_SELECT), and
// `abort`, which stays high after an RX that timed out until the next instruction of this
// unit. Every other register below is set again when an instruction starts.
module engine_io
    import mldsa_math::*;
    import isa::*;
#(
    parameter int RX_TIMEOUT = 100_000_000  // clocks between host bytes before RX gives up
) (
    input  logic        clk,

    // The instruction. op, d, a, imm, len stay as they are until busy drops.
    input  logic        start,
    input  op_t         op,
    input  logic [5:0]  d,
    input  logic [5:0]  a,
    input  logic [15:0] imm,
    input  logic [7:0]  len,
    output logic        busy   = 0,
    output logic        reject = 0,
    output logic        abort  = 0,     // RX timed out

    // UART
    input  logic [7:0]  rx_data,
    input  logic        rx_valid,
    output logic [7:0]  tx_data  = 0,
    output logic        tx_start = 0,
    input  logic        tx_busy,

    // SPI flash pins
    output logic        flash_cs_n,
    output logic        flash_sck,
    output logic        flash_mosi,
    input  logic        flash_miso,

    // Byte RAM: bytes[b_addr] is read or written; bytes[c_addr] is the other side of BYTES_CMP.
    output logic [8:0]  b_addr,
    input  logic [7:0]  b_rdata,
    output logic [8:0]  c_addr,
    input  logic [7:0]  c_rdata,
    output logic        bw_en   = 0,
    output logic [8:0]  bw_addr = 0,
    output logic [7:0]  bw_data = 0,

    // Polynomial RAM, read only (TX_PACK). Address = {slot, index}.
    output logic [13:0] pa_addr = 0,
    input  coeff_t      pa_dout
);

    logic       f_cs_set = 0;
    logic       f_cs_sel = 0;
    logic       f_go     = 0;
    logic [7:0] f_din    = 0;
    logic [7:0] f_dout;
    logic       f_busy;

    spi_flash u_flash (
        .clk,
        .cs_set (f_cs_set),
        .cs_sel (f_cs_sel),
        .go     (f_go),
        .din    (f_din),
        .dout   (f_dout),
        .busy   (f_busy),
        .cs_n   (flash_cs_n),
        .sck    (flash_sck),
        .mosi   (flash_mosi),
        .miso   (flash_miso)
    );

    // Ready for a new byte. A byte started in the last clock hasn't reached `busy` yet.
    logic f_rdy;
    assign f_rdy = !f_busy && !f_go && !f_cs_set;

    logic tx_rdy;
    assign tx_rdy = !tx_busy && !tx_start;

    typedef enum logic [4:0] {
        IDLE,
        // RX, TX, TX_BYTE
        UART_RX, UART_TX, UART_BYTE,
        // TX_PACK
        PACK_READ, PACK_WAIT, PACK_LOAD, PACK_SEND,
        // FL_SELECT, FL_BYTE, FL_WRITE, FL_READ
        FL_SELECT_S, FL_BYTE_S, FL_WRITE_S, FL_READ_GO, FL_READ_STORE,
        // FL_WAIT
        FL_POLL_SELECT, FL_POLL_CMD, FL_POLL_GO, FL_POLL_CHECK,
        // all flash instructions: wait for the last byte
        FL_DONE,
        // BYTES_ZERO, BYTES_CMP
        BYTES_ZERO_S, BYTES_CMP_S
    } state_t;

    state_t st = IDLE;

    logic [8:0]  idx = 0;       // coefficient index
    logic [8:0]  cnt = 0;       // byte index

    assign b_addr = imm[8:0] + cnt;
    assign c_addr = {d, 3'b000} + cnt;

    logic [26:0] tmo = 0;       // RX: clocks since the last byte

    // TX_PACK
    logic [27:0] acc = 0;       // bit buffer
    logic [4:0]  nb  = 0;       // number of bits in acc

    // blocking temporary (used only inside one state)
    coeff_t      tz;

    // The instruction is finished.
    task automatic done();
        busy <= 0;
        st   <= IDLE;
    endtask

    // Next byte: finish after `len` bytes.
    task automatic next_byte();
        cnt <= cnt + 1'b1;
        if (cnt == len - 1) begin
            done();
        end
    endtask

    always_ff @(posedge clk) begin
        // one-clock pulses
        reject   <= 0;
        bw_en    <= 0;
        tx_start <= 0;
        f_go     <= 0;
        f_cs_set <= 0;

        case (st)

            IDLE: begin
                if (start) begin
                    idx   <= 0;
                    cnt   <= 0;
                    busy  <= 1;
                    abort <= 0;
                    case (op)
                        RX: begin
                            tmo <= 0;
                            st  <= UART_RX;
                        end
                        TX:         st <= UART_TX;
                        TX_BYTE:    st <= UART_BYTE;
                        TX_PACK: begin
                            acc <= 0;
                            nb  <= 0;
                            st  <= PACK_READ;
                        end
                        FL_SELECT:  st <= FL_SELECT_S;
                        FL_BYTE:    st <= FL_BYTE_S;
                        FL_WRITE:   st <= FL_WRITE_S;
                        FL_READ:    st <= FL_READ_GO;
                        FL_WAIT:    st <= FL_POLL_SELECT;
                        BYTES_ZERO: st <= BYTES_ZERO_S;
                        BYTES_CMP:  st <= BYTES_CMP_S;
                        default:    busy <= 0;
                    endcase
                end
            end

            // ---- RX: if the host stops sending, give up and raise `abort`

            UART_RX: begin
                if (rx_valid) begin
                    bw_en   <= 1;
                    bw_addr <= b_addr;
                    bw_data <= rx_data;
                    tmo     <= 0;
                    next_byte();
                end else if (tmo == RX_TIMEOUT) begin
                    abort <= 1;
                    done();
                end else begin
                    tmo <= tmo + 1'b1;
                end
            end

            // ---- TX

            UART_TX: begin
                if (tx_rdy) begin
                    tx_data  <= b_rdata;
                    tx_start <= 1;
                    next_byte();
                end
            end

            // ---- TX_BYTE

            UART_BYTE: begin
                if (tx_rdy) begin
                    tx_data  <= imm[7:0];
                    tx_start <= 1;
                    done();
                end
            end

            // ---- TX_PACK: bit-packed, LSB first
            // imm 0: t1, 10 bits (SimpleBitPack). imm 1: gamma1 - z, 20 bits (BitPack).

            PACK_READ: begin
                pa_addr <= {a, idx[7:0]};
                st      <= PACK_WAIT;
            end

            PACK_WAIT: begin
                st <= PACK_LOAD;
            end

            PACK_LOAD: begin
                tz = fsub(GAMMA1, pa_dout);
                if (imm[0]) begin
                    acc <= acc | ({8'd0, tz[19:0]} << nb);
                    nb  <= nb + 5'd20;
                end else begin
                    acc <= acc | ({18'd0, pa_dout[9:0]} << nb);
                    nb  <= nb + 5'd10;
                end
                st <= PACK_SEND;
            end

            PACK_SEND: begin
                if (nb >= 8) begin
                    if (tx_rdy) begin
                        tx_data  <= acc[7:0];
                        tx_start <= 1;
                        acc      <= acc >> 8;
                        nb       <= nb - 5'd8;
                    end
                end else begin
                    idx <= idx + 1'b1;
                    if (idx == 255) begin
                        done();
                    end else begin
                        st <= PACK_READ;
                    end
                end
            end

            // ---- FL_SELECT

            FL_SELECT_S: begin
                if (f_rdy) begin
                    f_cs_set <= 1;
                    f_cs_sel <= imm[0];
                    st       <= FL_DONE;
                end
            end

            // ---- FL_BYTE

            FL_BYTE_S: begin
                if (f_rdy) begin
                    f_go  <= 1;
                    f_din <= imm[7:0];
                    st    <= FL_DONE;
                end
            end

            // ---- FL_WRITE

            FL_WRITE_S: begin
                if (f_rdy) begin
                    f_go  <= 1;
                    f_din <= b_rdata;
                    cnt   <= cnt + 1'b1;
                    if (cnt == len - 1) begin
                        st <= FL_DONE;
                    end
                end
            end

            // ---- FL_READ: send 00, keep what comes back

            FL_READ_GO: begin
                if (f_rdy) begin
                    f_go  <= 1;
                    f_din <= 8'h00;
                    st    <= FL_READ_STORE;
                end
            end

            FL_READ_STORE: begin
                if (f_rdy) begin
                    bw_en   <= 1;
                    bw_addr <= b_addr;
                    bw_data <= f_dout;
                    cnt     <= cnt + 1'b1;
                    if (cnt == len - 1) begin
                        done();
                    end else begin
                        st <= FL_READ_GO;
                    end
                end
            end

            // ---- FL_WAIT
            // Read the status register (command 05) until bit 0 (write in progress) is clear.

            FL_POLL_SELECT: begin
                if (f_rdy) begin
                    f_cs_set <= 1;
                    f_cs_sel <= 1;
                    st       <= FL_POLL_CMD;
                end
            end

            FL_POLL_CMD: begin
                if (f_rdy) begin
                    f_go  <= 1;
                    f_din <= 8'h05;
                    st    <= FL_POLL_GO;
                end
            end

            FL_POLL_GO: begin
                if (f_rdy) begin
                    f_go  <= 1;
                    f_din <= 8'h00;
                    st    <= FL_POLL_CHECK;
                end
            end

            FL_POLL_CHECK: begin
                if (f_rdy) begin
                    if (f_dout[0]) begin
                        f_go  <= 1;
                        f_din <= 8'h00;
                    end else begin
                        f_cs_set <= 1;
                        f_cs_sel <= 0;
                        st       <= FL_DONE;
                    end
                end
            end

            FL_DONE: begin
                if (f_rdy) begin
                    done();
                end
            end

            // ---- BYTES_ZERO

            BYTES_ZERO_S: begin
                bw_en   <= 1;
                bw_addr <= b_addr;
                bw_data <= 0;
                next_byte();
            end

            // ---- BYTES_CMP

            BYTES_CMP_S: begin
                if (b_rdata != c_rdata) begin
                    reject <= 1;
                end
                next_byte();
            end

            default: begin
                st <= IDLE;
            end
        endcase
    end

endmodule
