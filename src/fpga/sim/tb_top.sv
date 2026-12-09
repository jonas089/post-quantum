// Testbench for the ML-DSA hardware key. Talks to `top` over its UART pins exactly like
// the host does and compares against vectors from the Rust library (sim/vectors.rs).
// Prints "ALL TESTS PASSED" or "TEST FAILED" (the Makefile checks for these).
`timescale 1ns/1ps
module tb_top;
    localparam CPB     = 8;                  // fast baud for simulation
    localparam BIT_NS  = CPB * 10;
    localparam LONG    = 40_000_000;         // clocks to wait for keygen / sign

    reg clk = 0;
    always #5 clk = ~clk;

    reg  rx = 1'b1, btn = 1'b0;
    wire tx, f_cs, f_mosi, f_miso;
    top #(.CLKS_PER_BIT(CPB), .TEST_MODE(1), .BTN_TIMEOUT(50_000), .DEBOUNCE(4),
          .RX_TIMEOUT(100_000)) dut (
        .clk(clk), .btnC(btn), .uart_rx(rx), .uart_tx(tx), .led(), .seg(), .an(), .dp(),
        .qspi_cs(f_cs), .qspi_dq0(f_mosi), .qspi_dq1(f_miso), .qspi_dq2(), .qspi_dq3());
    flash_model fm (.cs_n(f_cs), .sck(dut.flash_sck), .mosi(f_mosi), .miso(f_miso));

    // ---------------- reference vectors
    localparam PK_BYTES = 1952, SIG_BYTES = 3309;
    reg [7:0] seed [0:31], mu [0:63], rnd [0:31], pk [0:PK_BYTES-1], sig [0:SIG_BYTES-1];
    initial begin
        $readmemh("vectors/seed.hex", seed);
        $readmemh("vectors/mu.hex",   mu);
        $readmemh("vectors/rnd.hex",  rnd);
        $readmemh("vectors/pk.hex",   pk);
        $readmemh("vectors/sig.hex",  sig);
    end

    // ---------------- host -> FPGA
    task send(input [7:0] b);
        integer k;
        begin
            rx = 0; #(BIT_NS);
            for (k = 0; k < 8; k = k + 1) begin rx = b[k]; #(BIT_NS); end
            rx = 1; #(BIT_NS);
        end
    endtask

    // ---------------- FPGA -> host (background receiver)
    reg [7:0] rbuf [0:32767];
    integer   rcount = 0, rpos = 0;
    reg [7:0] r;
    integer   m;
    always begin
        @(negedge tx);
        #(BIT_NS + BIT_NS/2);
        for (m = 0; m < 8; m = m + 1) begin r[m] = tx; #(BIT_NS); end
        rbuf[rcount] = r;
        rcount = rcount + 1;
    end

    integer errors = 0;
    integer t0;

    // wait for n more reply bytes
    task wait_bytes(input integer n, input integer max_clocks);
        integer c;
        begin
            c = 0;
            while (rcount - rpos < n && c < max_clocks) begin @(posedge clk); c = c + 1; end
            if (rcount - rpos < n) begin
                $display("FAIL: timeout waiting for %0d bytes (got %0d), pc %0d, engine state %0s",
                         n, rcount - rpos, dut.u_key.pc, dut.u_key.u_eng.st.name());
                errors = errors + 1;
                $display("TEST FAILED: %0d error(s)", errors);
                $finish;
            end
        end
    endtask

    task expect_status(input [7:0] want, input [8*40-1:0] what, input integer max_clocks);
        begin
            wait_bytes(1, max_clocks);
            if (rbuf[rpos] !== want) begin
                $display("FAIL %0s: status %02x, want %02x", what, rbuf[rpos], want);
                errors = errors + 1;
            end else
                $display("ok   %0s (status %02x, %0d us)", what, want, ($time - t0) / 1000);
            rpos = rpos + 1;
        end
    endtask

    // compare the next n reply bytes with ref (selected by which: 0 = pk, 1 = sig)
    task expect_bytes(input integer which, input integer n, input [8*40-1:0] what);
        integer k, bad;
        reg [7:0] want;
        begin
            wait_bytes(n, LONG);
            bad = 0;
            for (k = 0; k < n; k = k + 1) begin
                want = (which == 0) ? pk[k] : sig[k];
                if (rbuf[rpos + k] !== want) begin
                    if (bad < 5) $display("     %0s byte %0d: got %02x want %02x", what, k, rbuf[rpos + k], want);
                    bad = bad + 1;
                end
            end
            rpos = rpos + n;
            if (bad) begin $display("FAIL %0s: %0d bytes differ", what, bad); errors = errors + 1; end
            else       $display("ok   %0s matches the Rust library (%0d bytes)", what, n);
        end
    endtask

    task skip_bytes(input integer n);
        begin wait_bytes(n, LONG); rpos = rpos + n; end
    endtask

    task press_button;
        begin
            repeat (2000) @(posedge clk);
            btn = 1; repeat (100) @(posedge clk); btn = 0;
        end
    endtask

    integer k, diff, rot_pk, cmp;

    // reboot (re-run the power-up sequence) and check whether a key came back
    task reboot(input [7:0] want_info, input [8*40-1:0] what);
        begin
            send("B"); repeat (LONG / 4) @(posedge clk);
            t0 = $time; send("I"); expect_status(want_info, what, 10_000);
        end
    endtask
    initial begin
        $dumpfile("tb_top.vcd");
        $dumpvars(1, tb_top);
        repeat (20_000) @(posedge clk);         // power-up: flash read (empty) finishes

        t0 = $time; send("I");             expect_status(8'h00, "info (no key)", 10_000);
        t0 = $time; send("P");             expect_status(8'h01, "get pk without key", 10_000);
        t0 = $time; send("S"); for (k = 0; k < 64; k = k + 1) send(mu[k]);
                                           expect_status(8'h01, "sign without key", 10_000);

        t0 = $time; send("T"); for (k = 0; k < 32; k = k + 1) send(seed[k]);
                                           expect_status(8'h00, "keygen from test seed", LONG);
        t0 = $time; send("I");             expect_status(8'h01, "info (key loaded)", 10_000);
        t0 = $time; send("P");             expect_status(8'h00, "get pk", 10_000);
                                           expect_bytes(0, PK_BYTES, "public key");

        t0 = $time; send("U"); for (k = 0; k < 64; k = k + 1) send(mu[k]);
                               for (k = 0; k < 32; k = k + 1) send(rnd[k]);
                                           expect_status(8'h00, "sign (fixed rnd)", LONG);
                                           expect_bytes(1, SIG_BYTES, "signature");

        t0 = $time; send("S"); for (k = 0; k < 64; k = k + 1) send(mu[k]);
                                           expect_status(8'h02, "sign, button not pressed", 200_000);
        t0 = $time; send("S"); for (k = 0; k < 64; k = k + 1) send(mu[k]);
                    press_button;          expect_status(8'h00, "sign, button pressed", LONG);
                                           skip_bytes(SIG_BYTES);

        t0 = $time; send("R"); for (k = 0; k < 32; k = k + 1) send(8'h55);
                    press_button;          expect_status(8'h00, "rotate key", LONG);
        t0 = $time; send("P");             expect_status(8'h00, "get rotated pk", 10_000);
        wait_bytes(PK_BYTES, LONG);
        rot_pk = rpos;
        diff = 0;
        for (k = 0; k < PK_BYTES; k = k + 1) if (rbuf[rpos + k] !== pk[k]) diff = diff + 1;
        rpos = rpos + PK_BYTES;
        if (diff < 1500) begin $display("FAIL rotated pk too similar (%0d bytes differ)", diff); errors = errors + 1; end
        else               $display("ok   rotated pk differs from the old one (%0d bytes)", diff);

        t0 = $time; send("X");             expect_status(8'h03, "unknown command", 10_000);
        t0 = $time; send("S"); for (k = 0; k < 10; k = k + 1) send(mu[k]);   // host stops mid-payload
        repeat (150_000) @(posedge clk);
        if (rcount != rpos) begin $display("FAIL reply to an incomplete command"); errors = errors + 1; end
        t0 = $time; send("I");             expect_status(8'h01, "incomplete command dropped", 10_000);

        // ---- persistence
        if (fm.programs != 1) begin $display("FAIL rotate wrote flash %0d times", fm.programs); errors = errors + 1; end
        else                        $display("ok   rotate stored the key record in flash");
        reboot(8'h01, "reboot: key reloaded");
        t0 = $time; send("P");             expect_status(8'h00, "get pk after reboot", 10_000);
        wait_bytes(PK_BYTES, LONG);
        cmp = 0;
        for (k = 0; k < PK_BYTES; k = k + 1) if (rbuf[rpos + k] !== rbuf[rot_pk + k]) cmp = cmp + 1;
        rpos = rpos + PK_BYTES;
        if (cmp) begin $display("FAIL pk after reboot differs (%0d bytes)", cmp); errors = errors + 1; end
        else           $display("ok   pk after reboot = rotated pk");

        fm.mem[3] = fm.mem[3] ^ 8'h01;             // corrupt one seed bit
        reboot(8'h00, "reboot: corrupt record ignored");
        fm.mem[3] = fm.mem[3] ^ 8'h01;
        reboot(8'h01, "reboot: repaired record");

        t0 = $time; send("W");             expect_status(8'h02, "wipe, button not pressed", 200_000);
        t0 = $time; send("I");             expect_status(8'h01, "key still there", 10_000);
        t0 = $time; send("W"); press_button; expect_status(8'h00, "wipe", LONG);
        t0 = $time; send("I");             expect_status(8'h00, "info after wipe", 10_000);
        reboot(8'h00, "reboot after wipe: no key");

        if (errors == 0) $display("ALL TESTS PASSED");
        else             $display("TEST FAILED: %0d error(s)", errors);
        $finish;
    end
endmodule
