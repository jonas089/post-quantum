// REVIEW: CRYPTO. ML-DSA-65 parameters and the arithmetic in Z_q (FIPS 204), used by
// the engine. Check against the standard.
package mldsa_math;

    localparam logic [22:0] Q         = 23'd8380417;
    localparam logic [22:0] HALF_Q    = 23'd4190208;  // (q - 1) / 2
    localparam logic [22:0] N_INV     = 23'd8347681;  // 256^-1 mod q
    localparam logic [22:0] GAMMA1    = 23'd524288;   // 2^19
    localparam logic [22:0] GAMMA2    = 23'd261888;   // (q - 1) / 32
    localparam logic [22:0] BETA      = 23'd196;      // tau * eta = 49 * 4
    localparam logic [22:0] Z_BOUND   = GAMMA1 - BETA;
    localparam logic [22:0] LOW_BOUND = GAMMA2 - BETA;
    localparam int          OMEGA     = 55;           // maximum number of hints
    localparam int          K         = 6;            // A is a K x L matrix
    localparam int          L         = 5;

    // An element of Z_q, always in [0, q).
    typedef logic [22:0] coeff_t;

    function automatic coeff_t fadd(coeff_t x, coeff_t y);
        logic [23:0] s;
        s = x + y;
        return (s >= Q) ? s - Q : s[22:0];
    endfunction

    function automatic coeff_t fsub(coeff_t x, coeff_t y);
        return (x >= y) ? x - y : x + Q - y;
    endfunction

    // |x|, with x read as a centered value in (-q/2, q/2].
    function automatic coeff_t abs_centered(coeff_t x);
        return (x > HALF_Q) ? Q - x : x;
    endfunction

    // Decompose (Alg. 36): x = r1 * 2*gamma2 + r0, split into three pipeline steps
    // (2*gamma2 = 523776 = 2^19 - 2^9). The result keeps r1 and |r0|.
    typedef struct packed {
        logic [3:0]  r1;
        logic [19:0] r0_abs;
    } decomp_t;

    // Step 1: m = floor(x / 2gamma2), 0 .. 15 (16 only for x close to q).
    function automatic logic [4:0] dec_quot(coeff_t x);
        logic [4:0] m;
        m = 0;
        for (int t = 1; t <= 16; t++) begin
            if (x >= t * 523776) begin
                m++;
            end
        end
        return m;
    endfunction

    // Step 2: r = x - m * 2gamma2
    function automatic logic [19:0] dec_rem(coeff_t x, logic [4:0] m);
        return x - (({18'd0, m} << 19) - ({18'd0, m} << 9));
    endfunction

    // Step 3: r0 = r mod± 2gamma2, and the special case x - r0 = q - 1 (r1 = 0, r0 - 1).
    function automatic decomp_t dec_final(logic [19:0] r, logic [4:0] m);
        decomp_t    o;
        logic [4:0] r1;
        logic       neg;
        if (r > 20'd261888) begin
            r1       = m + 1'b1;
            o.r0_abs = 20'd523776 - r;
            neg      = 1;
        end else begin
            r1       = m;
            o.r0_abs = r;
            neg      = 0;
        end
        if (r1 == 5'd16) begin
            r1       = 0;
            o.r0_abs = neg ? o.r0_abs + 1'b1 : 20'd1;
        end
        o.r1 = r1[3:0];
        return o;
    endfunction

    // NTT twiddle factor k: zeta^BitRev8(k) mod q with zeta = 1753 (FIPS 204 Appendix B).
    function automatic coeff_t zeta(int k);
        logic [63:0] r;
        logic [63:0] base;
        int          e;
        r    = 1;
        base = 1753;
        e    = 0;
        for (int t = 0; t < 8; t++) begin
            e |= ((k >> t) & 1) << (7 - t);
        end
        while (e != 0) begin
            if (e & 1) begin
                r = (r * base) % Q;
            end
            base = (base * base) % Q;
            e >>= 1;
        end
        return r[22:0];
    endfunction

endpackage
