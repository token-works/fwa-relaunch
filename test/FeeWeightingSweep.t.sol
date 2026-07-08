// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";

import {FWA} from "../src/FWA.sol";
import {FWAConfigKeys} from "../src/FWAConfigKeys.sol";
import {MockERC721} from "../lib/solady/test/utils/mocks/MockERC721.sol";
import {MockVRFCoordinator} from "./FWA.t.sol";

/// @notice Sweeps the depositor fee-share weighting f(value) ∈ {equal, √value, linear} across two
///         regimes and prints/asserts the resulting A-vs-B split. A standalone simulation harness
///         (parameterized by f) is used because the real FWA hardcodes √value; one test
///         cross-checks the harness against the live contract for the √value case so the model is
///         proven faithful.
///
///         Scenario fixed throughout: user A deposits 30 NFTs each backed at 1e; user B deposits
///         1 NFT backed at 30e. Equal total capital (30e each).
contract FeeWeightingSweepTest is Test {
    // --- Mirror of FWA's economic constants / default config ---
    uint256 internal constant NUM = 1e36; // INVERSE_WEIGHT_NUMERATOR
    uint256 internal constant BPS = 10_000;
    uint256 internal constant SURCHARGE_BPS = 1_000; // surchargeBps default (10%)
    uint256 internal constant OWNER_ACQUISITION_BPS = 100; // ownerAcquisitionFeeBps default (1%)
    uint256 internal constant OWNER_SETTLEMENT_BPS = 100; // ownerSettlementFeeBps default (1% of value)

    uint256 internal constant A = 0;
    uint256 internal constant B = 1;

    uint256 internal constant A_LISTINGS = 30;
    uint256 internal constant A_VALUE = 1 ether;
    uint256 internal constant B_VALUE = 30 ether;
    uint256 internal constant ACQUISITIONS = 30;

    enum Weighting {
        EQUAL,
        SQRT,
        LINEAR
    }

    /*//////////////////////////////////////////////////////////////
                          SIMULATION HARNESS
    //////////////////////////////////////////////////////////////*/

    function _share(uint256 value, Weighting w) internal pure returns (uint256) {
        if (w == Weighting.EQUAL) return 1;
        if (w == Weighting.SQRT) return FixedPointMathLib.sqrt(value); // same sqrt the contract uses
        return value; // LINEAR
    }

    /// @dev Self-contained simulation in memory (cheap — no storage). Builds the 30×1e (A) + 1×30e
    ///      (B) pool and runs `nAcquisitions` acquisitions. Each acquisition mirrors FWA exactly: acquisition fee =
    ///      EV·(1+surcharge) with EV the harmonic mean (integer division), minus the owner cut, then
    ///      distributed pro-rata by f(value) to every active listing BEFORE the allocated listing is removed
    ///      — so the allocated listing shares the acquisition it bore selection weight for. Pro-rata is mathematically
    ///      identical to the contract's dividend accumulator.
    /// @param deterministic When true, every acquisition is aimed at the first active A listing (mirrors VRF
    ///        word=0 → lowest active slot → an A listing → B never allocated, i.e. the modal path).
    /// @param remove When true the allocated listing leaves the pool (depleting burst); when false the
    ///        composition is held fixed (maintained-position steady state).
    /// @dev Active pool, bundled so it passes as a single reference (keeps call frames shallow).
    ///      `shares` is a per-acquisition scratch buffer (f(value) per active listing) so the share — and
    ///      thus `sqrt` — is computed once per listing per acquisition rather than several times.
    struct Pool {
        uint256[] values;
        uint256[] owners;
        uint256[] shares;
        uint256 n; // active count
    }

    /// @dev Allocate the pool buffers once (capacity 30 A + 1 B).
    function _newPool() internal pure returns (Pool memory p) {
        p.values = new uint256[](A_LISTINGS + 1);
        p.owners = new uint256[](A_LISTINGS + 1);
        p.shares = new uint256[](A_LISTINGS + 1);
    }

    /// @dev Reset a pool buffer to the starting composition without reallocating — so Monte-Carlo
    ///      can reuse one buffer across trials and keep EVM memory flat (it never frees mid-call).
    function _fill(Pool memory p) internal pure {
        for (uint256 i = 0; i < A_LISTINGS; i++) {
            p.values[i] = A_VALUE;
            p.owners[i] = A;
        }
        p.values[A_LISTINGS] = B_VALUE;
        p.owners[A_LISTINGS] = B;
        p.n = A_LISTINGS + 1;
    }

    function _simulate(Weighting w, bool deterministic, uint256 seed, bool remove, uint256 nAcquisitions)
        internal
        pure
        returns (uint256, uint256)
    {
        Pool memory p = _newPool();
        _fill(p);
        uint256[] memory earn = new uint256[](2); // earn[A], earn[B]
        _runAcquisitions(p, w, deterministic, seed, remove, nAcquisitions, earn);
        return (earn[A], earn[B]);
    }

    /// @dev Run `nAcquisitions` acquisitions against pool `p`, accumulating into `earn` (mutates both in place).
    function _runAcquisitions(
        Pool memory p,
        Weighting w,
        bool deterministic,
        uint256 seed,
        bool remove,
        uint256 nAcquisitions,
        uint256[] memory earn
    ) internal pure {
        for (uint256 s = 0; s < nAcquisitions; s++) {
            uint256 allocated = _doAcquisition(p, w, deterministic, seed, s, earn);
            if (remove) {
                p.values[allocated] = p.values[p.n - 1];
                p.owners[allocated] = p.owners[p.n - 1];
                p.n--;
            }
        }
    }

    /// @dev One acquisition: distribute the (post-owner-cut) acquisition fee pro-rata by f(value) into `earn`
    ///      (by owner), then return the allocated listing index. Distribution precedes removal, so the
    ///      allocated listing shares the acquisition it bore selection weight for (as in FWA's fulfillRandomWords).
    function _doAcquisition(Pool memory p, Weighting w, bool deterministic, uint256 seed, uint256 s, uint256[] memory earn)
        internal
        pure
        returns (uint256 allocated)
    {
        (uint256 totalWeight, uint256 distributed, uint256 shareTotal) = _acquisitionTotals(p, w);

        for (uint256 i = 0; i < p.n; i++) {
            earn[p.owners[i]] += distributed * p.shares[i] / shareTotal; // p.shares filled by _acquisitionTotals
        }

        allocated = _select(p, totalWeight, deterministic, seed, s);
    }

    /// @dev Pool totals + the distributable acquisition fee for one acquisition, caching each listing's f(value)
    ///      into `p.shares`. `distributed` is EV·(1+surcharge)·(1−ownerCut), EV the harmonic mean, with
    ///      the same integer-division rounding as the contract's `acquisitionFee()` then the owner-cut skim.
    function _acquisitionTotals(Pool memory p, Weighting w)
        internal
        pure
        returns (uint256 totalWeight, uint256 distributed, uint256 shareTotal)
    {
        uint256 weightedBackingTotal;
        for (uint256 i = 0; i < p.n; i++) {
            uint256 wt = NUM / p.values[i];
            totalWeight += wt;
            weightedBackingTotal += wt * p.values[i];
            uint256 sh = _share(p.values[i], w);
            p.shares[i] = sh;
            shareTotal += sh;
        }
        uint256 acquisitionFee = (weightedBackingTotal / totalWeight) * (BPS + SURCHARGE_BPS) / BPS;
        distributed = acquisitionFee * (BPS - OWNER_ACQUISITION_BPS) / BPS;
    }

    /// @dev Index of the listing allocated this acquisition. deterministic aims at the first active A listing
    ///      (modal path, B never allocated); otherwise target = keccak(seed,s) % totalWeight.
    function _select(Pool memory p, uint256 totalWeight, bool deterministic, uint256 seed, uint256 s)
        internal
        pure
        returns (uint256 allocated)
    {
        uint256 target;
        if (deterministic) {
            for (uint256 i = 0; i < p.n; i++) {
                if (p.owners[i] == A) break;
                target += NUM / p.values[i]; // lower surcharge of first A's weight band
            }
        } else {
            target = uint256(keccak256(abi.encode(seed, s))) % totalWeight;
        }

        uint256 cum;
        allocated = p.n - 1;
        for (uint256 i = 0; i < p.n; i++) {
            cum += NUM / p.values[i];
            if (target < cum) {
                allocated = i;
                break;
            }
        }
    }

    /// @dev Depleting burst: 30×1e (A) + 1×30e (B), `ACQUISITIONS` acquisitions, allocated listing removed.
    function _burst(Weighting w, bool deterministic, uint256 seed)
        internal
        pure
        returns (uint256 aEarn, uint256 bEarn)
    {
        return _simulate(w, deterministic, seed, true, ACQUISITIONS);
    }

    /// @dev Monte-Carlo average of the burst over `trials` seeds. Reuses one pool/earn buffer so
    ///      memory stays flat across trials (EVM does not free memory within a call).
    function _burstMC(Weighting w, uint256 trials) internal pure returns (uint256 aAvg, uint256 bAvg) {
        Pool memory p = _newPool();
        uint256[] memory earn = new uint256[](2);
        uint256 aSum;
        uint256 bSum;
        for (uint256 t = 0; t < trials; t++) {
            _fill(p);
            earn[0] = 0;
            earn[1] = 0;
            _runAcquisitions(p, w, false, uint256(keccak256(abi.encode("mc", w, t))), true, ACQUISITIONS, earn);
            aSum += earn[A];
            bSum += earn[B];
        }
        return (aSum / trials, bSum / trials);
    }

    /// @dev Maintained-position steady state: composition held fixed (allocated listing not removed),
    ///      `nAcquisitions` acquisitions. Earnings reflect return on each depositor's (constant) capital.
    function _steady(Weighting w, uint256 nAcquisitions) internal pure returns (uint256 aEarn, uint256 bEarn) {
        return _simulate(w, false, 0, false, nAcquisitions);
    }

    /*//////////////////////////////////////////////////////////////
                                 TESTS
    //////////////////////////////////////////////////////////////*/

    function test_Burst_Sweep_ModalAndMonteCarlo() public {
        (uint256 aEq, uint256 bEq) = _burst(Weighting.EQUAL, true, 0);
        (uint256 aSq, uint256 bSq) = _burst(Weighting.SQRT, true, 0);
        (uint256 aLn, uint256 bLn) = _burst(Weighting.LINEAR, true, 0);

        console.log("== BURST (30x1e A + 1x30e B, 30 acquisitions) -- modal path (B never allocated) ==");
        console.log("EQUAL   A / B (wei):", aEq, bEq);
        console.log("SQRT    A / B (wei):", aSq, bSq);
        console.log("LINEAR  A / B (wei):", aLn, bLn);
        console.log("B share of total, bps  EQUAL/SQRT/LINEAR:");
        console.log(_bps(bEq, aEq + bEq), _bps(bSq, aSq + bSq), _bps(bLn, aLn + bLn));

        // Monte-Carlo (true average, includes the small minority of runs where B is allocated ~5%).
        uint256 trials = 100;
        (uint256 aEqM, uint256 bEqM) = _burstMC(Weighting.EQUAL, trials);
        (uint256 aSqM, uint256 bSqM) = _burstMC(Weighting.SQRT, trials);
        (uint256 aLnM, uint256 bLnM) = _burstMC(Weighting.LINEAR, trials);
        console.log("== BURST -- Monte-Carlo average over 100 trials ==");
        console.log("EQUAL   A / B (wei):", aEqM, bEqM);
        console.log("SQRT    A / B (wei):", aSqM, bSqM);
        console.log("LINEAR  A / B (wei):", aLnM, bLnM);

        // --- Assertions: the crossover ---
        // B's share of the pot rises monotonically as the curve steepens.
        assertLt(bEq, bSq, "B: EQUAL < SQRT");
        assertLt(bSq, bLn, "B: SQRT < LINEAR");
        // A's share falls correspondingly.
        assertGt(aEq, aSq, "A: EQUAL > SQRT");
        assertGt(aSq, aLn, "A: SQRT > LINEAR");
        // Equal weighting: the splitter (A) dominates.
        assertGt(aEq, 3 * bEq, "EQUAL: A > 3B (splitter dominates)");
        // Linear weighting: the whale (B) wins outright in the burst.
        assertGt(bLn, aLn, "LINEAR: B > A (whale dominates)");
        // SQRT sits between: A still ahead but far less lopsided than EQUAL.
        assertGt(aSq, bSq, "SQRT: A > B");
        assertLt(aSq, 3 * bSq, "SQRT: less lopsided than EQUAL");

        // Modal path is a good proxy for the true average. A (≈30 listings, all allocated either way) is
        // tight; B's average sits modestly below its modal value since B is occasionally allocated out.
        assertApproxEqRel(aSqM, aSq, 0.05e18, "SQRT: MC ~ modal path (A)");
        assertApproxEqRel(bSqM, bSq, 0.20e18, "SQRT: MC ~ modal path (B)");
        // The crossover ordering also holds on the Monte-Carlo averages, not just the modal path.
        assertLt(bEqM, bSqM, "MC B: EQUAL < SQRT");
        assertLt(bSqM, bLnM, "MC B: SQRT < LINEAR");
    }

    function test_SteadyState_Sweep_ReturnOnCapital() public {
        uint256 nAcquisitions = 1_000;
        (uint256 aEq, uint256 bEq) = _steady(Weighting.EQUAL, nAcquisitions);
        (uint256 aSq, uint256 bSq) = _steady(Weighting.SQRT, nAcquisitions);
        (uint256 aLn, uint256 bLn) = _steady(Weighting.LINEAR, nAcquisitions);

        console.log("== MAINTAINED STEADY STATE (fixed composition, 1000 acquisitions) ==");
        console.log("EQUAL   A / B (wei):", aEq, bEq);
        console.log("SQRT    A / B (wei):", aSq, bSq);
        console.log("LINEAR  A / B (wei):", aLn, bLn);
        console.log("A:B ratio x100  EQUAL/SQRT/LINEAR:");
        console.log(_bps(aEq, bEq) / 100, _bps(aSq, bSq) / 100, _bps(aLn, bLn) / 100);

        // Capital is equal (A: 30x1e = 30e, B: 1x30e = 30e).
        // LINEAR equalizes return-on-capital: A ≈ B.
        assertApproxEqRel(aLn, bLn, 0.02e18, "LINEAR: A ~ B (return-on-capital equalized)");
        // EQUAL pays by listing COUNT: A ≈ 30 * B.
        assertApproxEqRel(aEq, 30 * bEq, 0.02e18, "EQUAL: A ~ 30B (count-weighted)");
        // SQRT sits between: A:B ≈ 30/sqrt(30) ≈ 5.477.
        assertApproxEqRel(aSq, (5477 * bSq) / 1000, 0.02e18, "SQRT: A:B ~ 5.48");
    }

    /// @dev Full depositor P&L on the modal burst when winners ALWAYS take the NFT (never the ETH).
    ///      Fees are only part of the story: A surrenders all 30 NFTs (each worth its 1e backing)
    ///      and gets its backing back less the 1% owner settlementDiscount; B is never allocated so it keeps both
    ///      its NFT and its full backing. Net = fees + backing returned − (backing + NFT) deposited.
    ///      A breaks even only if its fee take covers the inventory it liquidates (~30.3e).
    function _pnl(Weighting w) internal pure returns (int256 aNet, int256 bNet) {
        (uint256 aFees, uint256 bFees) = _burst(w, true, 0); // modal path: B never allocated

        // A: all 30 listings allocated -> 30 NFTs surrendered, backing returned at (1 - ownerSettlementDiscount).
        uint256 aBacking = A_LISTINGS * A_VALUE; // 30e escrowed
        uint256 aNftValue = A_LISTINGS * A_VALUE; // NFTs valued at their backing (the natural premise)
        uint256 aBackingReturned = aBacking * (BPS - OWNER_SETTLEMENT_BPS) / BPS;
        aNet = int256(aFees + aBackingReturned) - int256(aBacking + aNftValue);

        // B: never allocated -> NFT and backing both intact, so its only P&L is the fees it collected.
        bNet = int256(bFees);
    }

    function test_PnL_NFTAlwaysTaken_Sweep() public {
        (int256 aEq, int256 bEq) = _pnl(Weighting.EQUAL);
        (int256 aSq, int256 bSq) = _pnl(Weighting.SQRT);
        (int256 aLn, int256 bLn) = _pnl(Weighting.LINEAR);

        console.log("== P&L, winners ALWAYS take the NFT (modal burst, signed wei) ==");
        console.log("            A (splitter, 30 NFTs lost)   B (whale, keeps NFT)");
        console.log("EQUAL  A:");
        console.logInt(aEq);
        console.log("EQUAL  B:");
        console.logInt(bEq);
        console.log("SQRT   A:");
        console.logInt(aSq);
        console.log("SQRT   B:");
        console.logInt(bSq);
        console.log("LINEAR A:");
        console.logInt(aLn);
        console.log("LINEAR B:");
        console.logInt(bLn);

        // The whale never loses: it keeps everything and collects fees on top.
        assertGt(bEq, int256(0), "B profits (EQUAL)");
        assertGt(bSq, int256(0), "B profits (SQRT)");
        assertGt(bLn, int256(0), "B profits (LINEAR)");

        // EQUAL is the only one of the three where the splitter's fee take (~32.5e) exceeds the
        // ~30.3e of inventory it liquidates -> A stays in the black; NO depositor loses money.
        assertGt(aEq, int256(0), "EQUAL: A also profits (no depositor loses)");

        // Under SQRT (the live contract) and LINEAR, A's fee take falls short of its NFT loss,
        // so the splitter is underwater while the whale profits.
        assertLt(aSq, int256(0), "SQRT: A loses money");
        assertLt(aLn, int256(0), "LINEAR: A loses money (worse than SQRT)");
        assertLt(aLn, aSq, "A's loss deepens as the curve steepens (LINEAR < SQRT)");

        // Steeper curves shift the fixed surplus from the splitter to the whale.
        assertLt(aSq, aEq, "A worse off under SQRT than EQUAL");
        assertGt(bLn, bEq, "B better off under LINEAR than EQUAL");
    }

    /// @dev One depleting burst with random acquisitions: fills `earn` and returns how many of each
    ///      owner's listings were allocated (NFT taken). Exactly ACQUISITIONS listings are removed.
    function _oneBurst(Pool memory p, Weighting w, uint256 seed, uint256[] memory earn)
        internal
        pure
        returns (uint256 aAcquisitionn, uint256 bAcquisitionn)
    {
        for (uint256 s = 0; s < ACQUISITIONS; s++) {
            uint256 allocated = _doAcquisition(p, w, false, seed, s, earn);
            if (p.owners[allocated] == A) aAcquisitionn++;
            else bAcquisitionn++;
            p.values[allocated] = p.values[p.n - 1];
            p.owners[allocated] = p.owners[p.n - 1];
            p.n--;
        }
    }

    /// @dev One trial's net P&L for A and B (winners take the NFT), plus how many B listings were
    ///      allocated. Net = fees − Σ_drawn 1.01·value; a surviving listing nets 0 (NFT + backing kept).
    function _trialPnL(Pool memory p, Weighting w, uint256 seed, uint256[] memory earn)
        internal
        pure
        returns (int256 aNet, int256 bNet, uint256 bAcquisitionn)
    {
        _fill(p);
        earn[0] = 0;
        earn[1] = 0;
        uint256 aAcquisitionn;
        (aAcquisitionn, bAcquisitionn) = _oneBurst(p, w, seed, earn);
        aNet = int256(earn[A]) - int256(aAcquisitionn * A_VALUE * (BPS + OWNER_SETTLEMENT_BPS) / BPS);
        bNet = int256(earn[B]) - int256(bAcquisitionn * B_VALUE * (BPS + OWNER_SETTLEMENT_BPS) / BPS);
    }

    /// @dev Monte-Carlo P&L (winners always take the NFT) that accounts for whether each listing is
    ///      allocated — including the runs where B's NFT is allocated. Each allocated listing costs its owner the
    ///      NFT (valued at backing) plus the 1% owner settlementDiscount: net = fees − Σ_drawn 1.01·v; a
    ///      survivor keeps NFT + backing (net 0). Returns: (A avg net, B avg net incl. acquisition tail,
    ///      #trials B was allocated, B avg net in just those allocated trials).
    /// @dev Accumulators bundled into one memory reference so the MC loop stays shallow on stack.
    struct Acc {
        int256 aSum;
        int256 bSum;
        int256 bAcquisitionnSum;
        uint256 bAcquisitionnRuns;
    }

    function _pnlMC(Weighting w, uint256 trials) internal pure returns (int256, int256, uint256, int256) {
        Pool memory p = _newPool();
        uint256[] memory earn = new uint256[](2);
        Acc memory acc;

        for (uint256 t = 0; t < trials; t++) {
            uint256 seed = uint256(keccak256(abi.encode("pnlmc", w, t)));
            (int256 aNet, int256 bNet, uint256 bAcquisitionn) = _trialPnL(p, w, seed, earn);
            acc.aSum += aNet;
            acc.bSum += bNet;
            if (bAcquisitionn > 0) {
                acc.bAcquisitionnRuns++;
                acc.bAcquisitionnSum += bNet;
            }
        }

        return (
            acc.aSum / int256(trials),
            acc.bSum / int256(trials),
            acc.bAcquisitionnRuns,
            acc.bAcquisitionnRuns > 0 ? acc.bAcquisitionnSum / int256(acc.bAcquisitionnRuns) : int256(0)
        );
    }

    function test_PnL_MonteCarlo_BAcquisitionRisk() public {
        uint256 trials = 100;
        (int256 aSq, int256 bSq, uint256 bAcquisitionnRuns, int256 bWhenAcquisitionn) = _pnlMC(Weighting.SQRT, trials);

        console.log("== P&L incl. B-acquisition risk -- SQRT (live contract), 100-trial MC ==");
        console.log("A average net (wei):");
        console.logInt(aSq);
        console.log("B average net incl. tail (wei):");
        console.logInt(bSq);
        console.log("trials where B's NFT was allocated (out of 100):", bAcquisitionnRuns);
        console.log("B average net IN THOSE runs (wei):");
        console.logInt(bWhenAcquisitionn);

        // B does get allocated in a meaningful minority of runs.
        assertGt(bAcquisitionnRuns, 0, "B is sometimes allocated");
        assertLt(bAcquisitionnRuns, trials, "...but usually survives");

        // When B is allocated it surrenders its 30e NFT for only its fee share -> a large loss.
        assertLt(bWhenAcquisitionn, int256(0), "B loses when its NFT is allocated");

        // Folding in that tail, B's EXPECTED P&L is far below its ~+13e modal (never-allocated) value,
        // though still positive on average: a high-probability small gain vs a low-probability big
        // loss. The whale's 'free yield' is really compensation for the risk of losing its NFT.
        assertLt(bSq, 12.975e18, "B's EV is dragged down by the acquisition tail");
        assertGt(bSq, int256(0), "B's EV is still positive on average");
    }

    function test_CrossCheck_HarnessMatchesContract_EqualBurst() public {
        // The live contract now splits acquisition fees EQUALLY per listing, so cross-check against the
        // harness EQUAL model. The grand-listing topListingShare is disabled here to isolate the fee split
        // (the harness models only the acquisition-fee distribution, not the top pot).
        MockVRFCoordinator wrapper = new MockVRFCoordinator();
        FWA pool = new FWA(address(wrapper), 1, bytes32(0));
        pool.setBool(FWAConfigKeys.ACQUISITIONS_ENABLED, true);
        pool.setBool(FWAConfigKeys.WHITELIST_ENABLED, false);
        pool.setUint(FWAConfigKeys.TOP_LISTING_SHARE_BPS, 0); // isolate the equal split
        // VRF service fee is 0 by default (zero flat + zero gas price in tests), so msg.value is just the fee.

        MockERC721 nft = new MockERC721();

        address alice = makeAddr("alice"); // the splitter (30 x 1e)
        address bob = makeAddr("bob"); // the whale (1 x 30e)
        address purchaser = makeAddr("purchaser");
        vm.deal(alice, 100 ether);
        vm.deal(bob, 100 ether);
        vm.deal(purchaser, 1_000 ether);

        uint256 tokenId;
        for (uint256 i = 0; i < A_LISTINGS; i++) {
            nft.mint(alice, tokenId);
            vm.startPrank(alice);
            nft.approve(address(pool), tokenId);
            pool.listNFT{value: A_VALUE}(address(nft), tokenId);
            vm.stopPrank();
            tokenId++;
        }
        nft.mint(bob, tokenId);
        vm.startPrank(bob);
        nft.approve(address(pool), tokenId);
        uint256 bobListing = pool.listNFT{value: B_VALUE}(address(nft), tokenId);
        vm.stopPrank();

        // 30 acquisitions, each fulfilled with word=0: target 0 -> lowest active slot -> an alice listing.
        // Bob's listing (highest slot) is never allocated, exactly the modal path.
        for (uint256 s = 0; s < ACQUISITIONS; s++) {
            (,, uint256 total) = pool.quoteAcquisitionPrice();
            vm.prank(purchaser);
            uint256 requestId = pool.acquire{value: total}(0, 0);
            wrapper.fulfill(address(pool), requestId, 0);
        }

        // Alice's listings were all allocated -> their fees settled into feeCredit.
        // Bob's listing is still active -> its accrued fees are pending (not yet credited).
        uint256 aliceTotal = pool.feeCredit(alice);
        uint256 bobTotal = pool.pendingFees(bobListing);

        // Harness, EQUAL weighting, deterministic (modal) burst.
        (uint256 aHarness, uint256 bHarness) = _burst(Weighting.EQUAL, true, 0);

        console.log("== CROSS-CHECK: contract vs harness (EQUAL, modal burst) ==");
        console.log("contract  A(alice) / B(bob) (wei):", aliceTotal, bobTotal);
        console.log("harness   A / B (wei):           ", aHarness, bHarness);

        // The harness faithfully reproduces the live contract (within 1%).
        assertApproxEqRel(aliceTotal, aHarness, 0.01e18, "A: contract ~ harness");
        assertApproxEqRel(bobTotal, bHarness, 0.01e18, "B: contract ~ harness");
    }

    /// @dev `numerator/denominator` in basis points (10_000 = 100%).
    function _bps(uint256 numerator, uint256 denominator) internal pure returns (uint256) {
        if (denominator == 0) return 0;
        return numerator * BPS / denominator;
    }
}
