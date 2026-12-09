// REVIEW: PLUMBING. Runs the program built by commands.sv and mldsa_algorithm.sv. Control instructions (jumps, loops, waiting for the
// host or the button) are handled here; every other instruction is handed to the engine,
// one at a time.
module sequencer
    import isa::*;
    import commands::build_program;
#(
    parameter bit TEST_MODE   = 0,
    parameter int BTN_TIMEOUT = 1_000_000_000,  // 10 s to press the button
    parameter int RX_TIMEOUT  = 100_000_000     // 1 s between payload bytes
) (
    input  logic        clk,

    input  logic [7:0]  rx_data,
    input  logic        rx_valid,
    output logic [7:0]  tx_data,
    output logic        tx_start,
    input  logic        tx_busy,

    input  logic [7:0]  rnd_data,
    input  logic        rnd_valid,
    input  logic        btn_press,      // one-clock pulse per (debounced) press

    output logic        key_valid   = 0,
    output logic        waiting_btn = 0,
    output logic        busy,
    output logic [15:0] key_id,

    output logic        flash_cs_n,
    output logic        flash_sck,
    output logic        flash_mosi,
    input  logic        flash_miso
);

    instr_t rom [256];

    initial begin
        program_t prog;
        prog = build_program(TEST_MODE);
        for (int k = 0; k < 256; k++) begin
            rom[k] = prog[k];
        end
    end

    logic [7:0]  pc      = 0;
    logic [7:0]  ret     = 0;   // return address for CALL / RET
    logic [7:0]  cmd     = 0;   // last command byte from the host
    logic [2:0]  i       = 0;   // loop counters
    logic [2:0]  j       = 0;
    logic [15:0] kappa   = 0;   // ExpandMask counter
    logic [29:0] btimer  = 0;   // button timeout
    logic        waiting = 0;   // an engine instruction is running

    instr_t ins;
    assign ins = rom[pc];

    logic [7:0] next;
    assign next = pc + 1'b1;

    assign busy = waiting;

    // Operands with the loop counters added in.
    function automatic logic [5:0] slot(slot_t s);
        return s[5:0] + (s[6] ? i : 3'd0) + (s[7] ? j : 3'd0);
    endfunction

    logic [15:0] value;
    always_comb begin
        case (ins.vsel)
            V_PLUS_I:       value = ins.imm + i;
            V_PLUS_J:       value = ins.imm + j;
            V_PLUS_KAPPA_I: value = ins.imm + kappa + i;
            default:        value = ins.imm;
        endcase
    end

    logic        e_start = 0;
    logic        e_clr   = 0;
    op_t         e_op    = P_ZERO;
    logic [5:0]  e_d     = 0;
    logic [5:0]  e_a     = 0;
    logic [5:0]  e_b     = 0;
    logic [15:0] e_imm   = 0;
    logic [7:0]  e_len   = 0;
    logic        e_busy;
    logic        e_rej;
    logic        e_abort;

    engine #(
        .RX_TIMEOUT(RX_TIMEOUT)
    ) u_eng (
        .clk,
        .start      (e_start),
        .op         (e_op),
        .d          (e_d),
        .a          (e_a),
        .b          (e_b),
        .imm        (e_imm),
        .len        (e_len),
        .busy       (e_busy),
        .rej        (e_rej),
        .clr_rej    (e_clr),
        .abort      (e_abort),
        .rx_data,
        .rx_valid,
        .tx_data,
        .tx_start,
        .tx_busy,
        .rnd_data,
        .rnd_valid,
        .key_id,
        .flash_cs_n,
        .flash_sck,
        .flash_mosi,
        .flash_miso
    );

    always_ff @(posedge clk) begin
        e_start <= 0;
        e_clr   <= 0;

        if (waiting) begin
            // Wait for the engine. If RX timed out (host stopped sending), drop the command.
            if (!e_start && !e_busy) begin
                waiting <= 0;
                pc      <= e_abort ? PC_MAIN : next;
            end

        end else if (ins.op < JMP) begin
            // Engine instruction: start it.
            e_op    <= ins.op;
            e_d     <= slot(ins.d);
            e_a     <= slot(ins.a);
            e_b     <= slot(ins.b);
            e_imm   <= value;
            e_len   <= ins.len;
            e_start <= 1;
            waiting <= 1;

        end else begin
            // Control instruction.
            pc <= next;
            case (ins.op)
                JMP: begin
                    pc <= ins.target;
                end
                CALL: begin
                    ret <= next;
                    pc  <= ins.target;
                end
                RET: begin
                    pc <= ret;
                end
                SET_I: begin
                    i <= 0;
                end
                SET_J: begin
                    j <= 0;
                end
                LOOP_I: begin
                    i <= i + 1'b1;
                    if (i + 1 < ins.imm) begin
                        pc <= ins.target;
                    end
                end
                LOOP_J: begin
                    j <= j + 1'b1;
                    if (j + 1 < ins.imm) begin
                        pc <= ins.target;
                    end
                end
                REJ_CLEAR: begin
                    e_clr <= 1;
                end
                IF_REJ: begin
                    if (e_rej) begin
                        pc <= ins.target;
                    end
                end
                KAPPA_ZERO: begin
                    kappa <= 0;
                end
                KAPPA_ADD: begin
                    kappa <= kappa + ins.imm;
                end
                WAIT_CMD: begin
                    pc <= pc;
                    if (rx_valid) begin
                        cmd <= rx_data;
                        pc  <= next;
                    end
                end
                IF_CMD: begin
                    if (cmd == ins.imm[7:0]) begin
                        pc <= ins.target;
                    end
                end
                IF_NOKEY: begin
                    if (!key_valid) begin
                        pc <= ins.target;
                    end
                end
                SET_KEY: begin
                    key_valid <= ins.imm[0];
                end
                WAIT_BUTTON: begin
                    pc          <= pc;
                    waiting_btn <= 1;
                    if (btn_press) begin
                        waiting_btn <= 0;
                        btimer      <= 0;
                        pc          <= next;
                    end else if (btimer == BTN_TIMEOUT) begin
                        waiting_btn <= 0;
                        btimer      <= 0;
                        pc          <= ins.target;
                    end else begin
                        btimer <= btimer + 1'b1;
                    end
                end
                default: begin
                    pc <= PC_MAIN;
                end
            endcase
        end
    end

endmodule
