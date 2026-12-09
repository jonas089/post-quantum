// REVIEW: KEY PROTECTION. Power-up and the host commands: what the hardware key receives,
// what it sends, when it needs the button, and how the seed is stored in flash. The
// ML-DSA computations themselves are in mldsa_algorithm.sv.
//
// Every byte that leaves the chip is sent from this file (tx, tx_byte, tx_pack_*, and
// fl_write for the flash record). Check that only public data is sent to the host (see the
// SECRET / public marks in isa.sv), and that every key use and change waits for the button.
//
// Reading guide: see mldsa_algorithm.sv.
package commands;
    import isa::*;
    import mldsa_math::K;
    import mldsa_math::L;
    import mldsa_algorithm::*;

    // Labels.
    int MAIN, BOOT;
    int CMD_INFO, CMD_PUBKEY, CMD_ROTATE, CMD_SIGN, CMD_WIPE, CMD_TEST_KEYGEN, CMD_TEST_SIGN;
    int INFO_NO, SEND_SIGNATURE;
    int REPLY_OK, REPLY_NOKEY, REPLY_DENIED, REPLY_FLASH;

    function automatic program_t build_program(bit test_mode);
        prog = '0;
        // Two passes: the first one only finds out where the labels are.
        for (int pass = 0; pass < 2; pass++) begin
            pc = 0;
            jmp(BOOT);
            command_loop(test_mode);  // must start at PC_MAIN = 1
            power_up();
            commands();
            if (test_mode) begin
                test_commands();      // simulation only: not part of the bitstream
            end
            keygen();                 // mldsa_algorithm.sv
            sign();
        end
`ifdef SIM
        if (MAIN != PC_MAIN) begin
            $fatal(1, "the command loop must start at PC_MAIN");
        end
        if (pc > 256) begin
            $fatal(1, "the program has %0d instructions, the ROM holds 256", pc);
        end
`endif
        return prog;
    endfunction

    function void command_loop(bit test_mode);
        MAIN = pc;
        wait_cmd();
        if_cmd("I", CMD_INFO);
        if_cmd("P", CMD_PUBKEY);
        if_cmd("R", CMD_ROTATE);
        if_cmd("S", CMD_SIGN);
        if_cmd("W", CMD_WIPE);
        if (test_mode) begin
            if_cmd("T", CMD_TEST_KEYGEN);
            if_cmd("U", CMD_TEST_SIGN);
            if_cmd("B", BOOT);
        end
        reply(ST_BADCMD);

        REPLY_OK = pc;
        reply(ST_OK);
        REPLY_NOKEY = pc;
        reply(ST_NOKEY);
        REPLY_DENIED = pc;
        reply(ST_DENIED);
        REPLY_FLASH = pc;
        reply(ST_FLASH);
    endfunction

    // Power-up: load the record xi || H(xi, 16) from flash. If the check value matches,
    // regenerate the key from xi. Otherwise (erased or corrupted) start without a key.
    function void power_up();
        BOOT = pc;
        set_key(0);
        flash_read(B_XI, 48);
        check_value(B_RHOP);
        if_differ(B_XI + 32, B_RHOP, 16, MAIN);
        call(KEYGEN);
        set_key(1);
        jmp(MAIN);
    endfunction

    function void commands();
        // 'I': reply 01 if a key is loaded, else 00.
        CMD_INFO = pc;
        if_nokey(INFO_NO);
        reply(1);
        INFO_NO = pc;
        reply(0);

        // 'P': send the public key, pkEncode (Alg. 22) = rho || SimpleBitPack(t1[i], 10 bits).
        CMD_PUBKEY = pc;
        if_nokey(REPLY_NOKEY);
        tx_byte(ST_OK);
        tx(B_RHO, 32);
        for_i(K);
            tx_pack_t1(T + I);
        end_i();
        jmp(MAIN);

        // 'R' entropy[32]: make a new key, after the button press.
        CMD_ROTATE = pc;
        rx(B_XI, 32);
        wait_button(REPLY_DENIED);
        // xi = H(TRNG[512] || entropy, 32): neither the FPGA nor the host alone decides it.
        h_init(SHAKE256);
        h_trng(512);
        h_absorb(B_XI, 32);
        h_finish();
        h_squeeze(B_XI, 32);
        call(KEYGEN);
        set_key(1);
        // Save xi || H(xi, 16) in flash, read it back and compare. This is the one place
        // where a secret (xi) leaves the FPGA: anyone with physical access to the board can
        // read the flash. B_RHOP (rho') is free after KeyGen, so it holds the read-back copy.
        check_value(B_RHOPP);
        flash_erase();
        flash_program(B_XI, 32, B_RHOPP, 16);
        flash_read(B_RHOP, 48);
        if_differ(B_RHOP, B_XI, 32, REPLY_FLASH);
        if_differ(B_RHOP + 32, B_RHOPP, 16, REPLY_FLASH);
        jmp(REPLY_OK);

        // 'W': forget the key and erase it from flash, after the button press.
        CMD_WIPE = pc;
        wait_button(REPLY_DENIED);
        set_key(0);
        bytes_zero(B_XI, 160);  // xi, rho, rho', K
        flash_erase();
        jmp(REPLY_OK);

        // 'S' mu[64]: sign, after the button press. rnd comes from the TRNG (hedged signing).
        CMD_SIGN = pc;
        rx(B_MU, 64);
        if_nokey(REPLY_NOKEY);
        wait_button(REPLY_DENIED);
        // rnd = H(TRNG[64], 32)
        h_init(SHAKE256);
        h_trng(64);
        h_finish();
        h_squeeze(B_RND, 32);
        call(SIGN);

        // Send the accepted signature, sigEncode (Alg. 26):
        // c~ || BitPack(z, gamma1 - 1, gamma1) || HintBitPack(h).
        // Rejected attempts never get here, so nothing about them is sent.
        SEND_SIGNATURE = pc;
        tx_byte(ST_OK);
        tx(B_CT, 48);
        for_i(L);
            tx_pack_z(YH + I);
        end_i();
        tx(B_HINT, 61);
        jmp(MAIN);
    endfunction

    // Simulation only, to compare with the Rust library:
    //   'T' xi[32]: KeyGen from a given seed.  'U' mu[64] rnd[32]: sign with a given rnd.
    function void test_commands();
        CMD_TEST_KEYGEN = pc;
        rx(B_XI, 32);
        call(KEYGEN);
        set_key(1);
        jmp(REPLY_OK);

        CMD_TEST_SIGN = pc;
        rx(B_MU, 64);
        rx(B_RND, 32);
        if_nokey(REPLY_NOKEY);
        call(SIGN);
        jmp(SEND_SIGNATURE);
    endfunction

    // bytes[dst .. dst+16) = H(xi, 16), the check value stored next to xi in flash
    function void check_value(int dst);
        h_init(SHAKE256);
        h_absorb(B_XI, 32);
        h_finish();
        h_squeeze(dst, 16);
    endfunction

    // Go to target unless bytes[x .. x+n) == bytes[y .. y+n). y must be a multiple of 8.
    function void if_differ(int x, int y, int n, int target);
        rej_clear();
        bytes_cmp(x, y, n);
        if_rej(target);
    endfunction

    // Send one status byte and go back to the command loop.
    function void reply(int status);
        tx_byte(status);
        jmp(MAIN);
    endfunction

    // SPI flash. The key record is at address F_SECTOR:0000.
    function void flash_cmd(int code, bit with_address);
        fl_select();
        fl_byte(code);
        if (with_address) begin
            fl_byte(F_SECTOR);
            fl_byte(0);
            fl_byte(0);
        end
    endfunction

    // 03: read data
    function void flash_read(int addr, int n);
        flash_cmd(8'h03, 1);
        fl_read(addr, n);
        fl_deselect();
    endfunction

    // 06: write enable, then D8: erase the 64 KB sector
    function void flash_erase();
        flash_cmd(8'h06, 0);
        fl_deselect();
        flash_cmd(8'hD8, 1);
        fl_deselect();
        fl_wait();
    endfunction

    // 06: write enable, then 02: page program bytes[a1 .. a1+n1) || bytes[a2 .. a2+n2)
    function void flash_program(int a1, int n1, int a2, int n2);
        flash_cmd(8'h06, 0);
        fl_deselect();
        flash_cmd(8'h02, 1);
        fl_write(a1, n1);
        fl_write(a2, n2);
        fl_deselect();
        fl_wait();
    endfunction

endpackage
