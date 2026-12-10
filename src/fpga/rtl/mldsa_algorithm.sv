// REVIEW: CRYPTO. ML-DSA-65 KeyGen and Sign, step by step as in FIPS 204 (algorithm
// numbers in the comments), written with the instructions from isa.sv. Check against the
// standard.
//
// Both are subroutines (call / ret) and do no I/O: inputs and outputs are in memory, and
// commands.sv decides what is received and sent.
//
// Reading guide:
//   for_i(n); ... end_i();   loop for i = 0 .. n-1 (the same for j)
//   T + I                    polynomial slot T + i, i.e. "the i-th polynomial of t"
//   B_XI, S1H, ...           byte addresses and polynomial slots, see isa.sv
//   NAME = pc;               a label that jumps and calls can go to
package mldsa_algorithm;
    import isa::*;
    import mldsa_math::K;
    import mldsa_math::L;

    // Entry points.
    int KEYGEN, SIGN;

    // Internal label.
    int REJECT;

    // ML-DSA.KeyGen_internal (Alg. 6)
    //   in:  xi (B_XI)
    //   out: public key rho (B_RHO), t1 (T);
    //        secret key K (B_K), NTT(s1) (S1H), NTT(s2) (S2H), NTT(t0) (T0H)
    function void keygen();
        KEYGEN = pc;

        // (rho, rho', K) = H(xi || k || l, 128)
        h_init(SHAKE256);
        h_absorb(B_XI, 32);
        h_byte(K);
        h_byte(L);
        h_finish();
        h_squeeze(B_RHO, 128);

        // (s1, s2) = ExpandS(rho')  (Alg. 33)
        for_i(L);
            expand_s(S1H + I, 0);
            ntt(S1H + I);
        end_i();
        for_i(K);
            expand_s(S2H + I, L);
        end_i();

        // t = NTT^-1(A * NTT(s1)) + s2, with A = ExpandA(rho)  (Alg. 32)
        // (t1, t0) = Power2Round(t)  (Alg. 35)
        for_i(K);
            zero(T + I);
            for_j(L);
                expand_a(AT);                 // AT = A[i][j]
                mul(TMP, AT, S1H + J);        // TMP  = A[i][j] * NTT(s1[j])
                add(T + I, T + I, TMP);       // T[i] += TMP
            end_j();
            intt(T + I);
            add(T + I, T + I, S2H + I);       // T[i] = t[i]
            ntt(S2H + I);
            power2round(T + I, T0H + I);      // T[i] = t1[i], T0H[i] = t0[i]
            ntt(T0H + I);
        end_i();

        ret();
    endfunction

    // ML-DSA.Sign_internal (Alg. 7), starting from mu (the host computes mu = H(tr || M', 64))
    //   in:  mu (B_MU), rnd (B_RND), the secret key
    //   out: the signature: c~ (B_CT), z (YH), h (B_HINT, already HintBitPack-encoded)
    function void sign();
        SIGN = pc;

        // rho'' = H(K || rnd || mu, 64)
        h_init(SHAKE256);
        h_absorb(B_K, 32);
        h_absorb(B_RND, 32);
        h_absorb(B_MU, 64);
        h_finish();
        h_squeeze(B_RHOPP, 64);
        kappa_zero();

        // A rejected attempt starts over here.
        REJECT = pc;
        rej_clear();

        // y = ExpandMask(rho'', kappa)  (Alg. 34)
        for_i(L);
            expand_mask(Y + I);
            copy(YH + I, Y + I);
            ntt(YH + I);                      // YH[i] = NTT(y[i])
        end_i();
        kappa_add(L);

        // w = NTT^-1(A * NTT(y))
        for_i(K);
            zero(W + I);
            for_j(L);
                expand_a(AT);
                mul(TMP, AT, YH + J);         // TMP  = A[i][j] * NTT(y[j])
                add(W + I, W + I, TMP);       // W[i] += TMP
            end_j();
            intt(W + I);
        end_i();

        // c~ = H(mu || w1Encode(HighBits(w)), 48)  (Alg. 28)
        h_init(SHAKE256);
        h_absorb(B_MU, 64);
        for_i(K);
            h_w1(W + I);
        end_i();
        h_finish();
        h_squeeze(B_CT, 48);

        // c = SampleInBall(c~), kept as NTT(c)  (Alg. 29)
        h_init(SHAKE256);
        h_absorb(B_CT, 48);
        h_finish();
        zero(C);
        sample_ball(C);
        ntt(C);

        // z = y + c * s1; reject if ||z|| >= gamma1 - beta
        for_i(L);
            mul(TMP, C, S1H + I);
            intt(TMP);                        // TMP = c * s1[i]
            add(YH + I, Y + I, TMP);          // YH[i] = z[i]
            chk_z(YH + I);
        end_i();
        if_rej(REJECT);

        // r0 = LowBits(w - c * s2); reject if ||r0|| >= gamma2 - beta
        for_i(K);
            mul(TMP, C, S2H + I);
            intt(TMP);                        // TMP = c * s2[i]
            sub(W + I, W + I, TMP);           // W[i] = w[i] - c * s2[i]
            chk_low(W + I);
        end_i();
        if_rej(REJECT);

        // h = MakeHint(-c * t0, w - c * s2 + c * t0)  (Alg. 39)
        // reject if ||c * t0|| >= gamma2 or if there are more than omega hints
        bytes_zero(B_HINT, 61);
        for_i(K);
            mul(TMP, C, T0H + I);
            intt(TMP);                        // TMP = c * t0[i]
            chk_ct0(TMP);
            add(TMP2, W + I, TMP);
            make_hint(W + I, TMP2);           // hint positions -> B_HINT
        end_i();
        if_rej(REJECT);

        ret();
    endfunction

    // s = RejBoundedPoly(rho' || IntegerToBytes(nonce + i, 2)), part of ExpandS
    function void expand_s(slot_t s, int nonce);
        h_init(SHAKE256);
        h_absorb(B_RHOP, 64);
        h_nonce(nonce, V_PLUS_I);
        h_finish();
        sample_eta(s);
    endfunction

    // s = A[i][j] = RejNTTPoly(rho || IntegerToBytes(j, 1) || IntegerToBytes(i, 1))
    function void expand_a(slot_t s);
        h_init(SHAKE128);
        h_absorb(B_RHO, 32);
        h_byte(0, V_PLUS_J);
        h_byte(0, V_PLUS_I);
        h_finish();
        sample_a(s);
    endfunction

    // s = y[i], from H(rho'' || IntegerToBytes(kappa + i, 2))
    function void expand_mask(slot_t s);
        h_init(SHAKE256);
        h_absorb(B_RHOPP, 64);
        h_nonce(0, V_PLUS_KAPPA_I);
        h_finish();
        sample_mask(s);
    endfunction

endpackage
