// `make map`: prints the program the ROM holds, one line per pc, with its labels.
// Runs build_program() like sequencer.sv does; the FPGA is not involved.
// Slots print as number[+i][+j]; byte addresses as hex.
module program_map;
    import isa::*;
    import commands::*;
    import mldsa_algorithm::*;

    parameter bit TEST_MODE = 0;

    function automatic string slot_s(slot_t s);
        string r;
        r = $sformatf("%0d", s[5:0]);
        if (s[6]) r = {r, "+i"};
        if (s[7]) r = {r, "+j"};
        return r;
    endfunction

    function automatic string vsel_s(vsel_t v);
        case (v)
            V_PLUS_I:       return "+i";
            V_PLUS_J:       return "+j";
            V_PLUS_KAPPA_I: return "+kappa+i";
            default:        return "";
        endcase
    endfunction

    initial begin
        program_t   p;
        string      label [int];
        int         n;
        instr_t     x;
        string      ops;
        string      name;

        p = build_program(TEST_MODE);
        n = isa::pc;

        label[MAIN] = "MAIN";  label[BOOT] = "BOOT";
        label[CMD_INFO] = "CMD_INFO";  label[CMD_PUBKEY] = "CMD_PUBKEY";
        label[CMD_ROTATE] = "CMD_ROTATE";  label[CMD_SIGN] = "CMD_SIGN";
        label[CMD_WIPE] = "CMD_WIPE";  label[INFO_NO] = "INFO_NO";
        label[SEND_SIGNATURE] = "SEND_SIGNATURE";
        label[REPLY_OK] = "REPLY_OK";  label[REPLY_NOKEY] = "REPLY_NOKEY";
        label[REPLY_DENIED] = "REPLY_DENIED";  label[REPLY_FLASH] = "REPLY_FLASH";
        label[KEYGEN] = "KEYGEN";  label[SIGN] = "SIGN";  label[REJECT] = "REJECT";
        if (TEST_MODE) begin
            label[CMD_TEST_KEYGEN] = "CMD_TEST_KEYGEN";
            label[CMD_TEST_SIGN]   = "CMD_TEST_SIGN";
        end

        $display("PROGRAM (TEST_MODE=%0d): %0d of 256 lines", TEST_MODE, n);
        for (int k = 0; k < n; k++) begin
            x = p[k];
            if (label.exists(k)) $display("%s:", label[k]);
            case (x.op)
                JMP, CALL, IF_REJ, IF_NOKEY, WAIT_BUTTON:
                    ops = $sformatf("-> %0d%s", x.target,
                                    label.exists(x.target) ? {" ", label[x.target]} : "");
                LOOP_I, LOOP_J:
                    ops = $sformatf("n=%0d -> %0d", x.imm, x.target);
                IF_CMD:
                    ops = $sformatf("'%c' -> %0d %s", x.imm[7:0], x.target,
                                    label.exists(x.target) ? label[x.target] : "");
                RET, SET_I, SET_J, REJ_CLEAR, KAPPA_ZERO, WAIT_CMD, H_FINISH, FL_WAIT:
                    ops = "";
                P_ZERO, P_NTT, P_INTT, SAMPLE_A, SAMPLE_ETA, SAMPLE_MASK, SAMPLE_BALL:
                    ops = $sformatf("d=%s", slot_s(x.d));
                P_COPY:
                    ops = $sformatf("d=%s a=%s", slot_s(x.d), slot_s(x.a));
                P_ADD, P_SUB, P_MUL:
                    ops = $sformatf("d=%s a=%s b=%s", slot_s(x.d), slot_s(x.a), slot_s(x.b));
                P_POWER2ROUND:
                    ops = $sformatf("d=%s b=%s", slot_s(x.d), slot_s(x.b));
                P_MAKEHINT:
                    ops = $sformatf("a=%s b=%s poly=%0d%s", slot_s(x.a), slot_s(x.b), x.imm, vsel_s(x.vsel));
                CHK_Z, CHK_LOW, CHK_CT0, H_W1:
                    ops = $sformatf("a=%s", slot_s(x.a));
                TX_PACK:
                    ops = $sformatf("a=%s %s", slot_s(x.a), x.imm[0] ? "z (20 bit)" : "t1 (10 bit)");
                H_ABSORB, H_SQUEEZE, RX, TX, FL_WRITE, FL_READ, BYTES_ZERO:
                    ops = $sformatf("bytes[0x%03h..+%0d]", x.imm, x.len);
                BYTES_CMP:
                    ops = $sformatf("bytes[0x%03h..+%0d] vs bytes[0x%03h..]", x.imm, x.len, x.d * 8);
                H_INIT:
                    ops = x.imm[0] ? "SHAKE256" : "SHAKE128";
                default:
                    ops = $sformatf("%0d%s", x.imm, vsel_s(x.vsel));
            endcase
            name = x.op.name();
            while (name.len() < 14) name = {name, " "};
            $display("  %3d  %s %s", k, name, ops);
        end
        $finish;
    end
endmodule
