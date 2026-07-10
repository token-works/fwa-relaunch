// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// Solady
import {ERC721} from "solady/src/tokens/ERC721.sol";
import {Ownable} from "solady/src/auth/Ownable.sol";
import {ReentrancyGuard} from "solady/src/utils/ReentrancyGuard.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {FixedPointMathLib} from "solady/src/utils/FixedPointMathLib.sol";

// Chainlink VRF v2.5 — SUBSCRIPTION model. We do NOT inherit `VRFConsumerBaseV2Plus`: it declares a
// non-virtual `rawFulfillRandomWords` (so its callback can't be re-authorized) and pulls in Chainlink's
// `ConfirmedOwner`, which would clash with Solady's `Ownable`. Instead FWA hand-rolls the minimal consumer
// glue below (coordinator storage + a coordinator-only `rawFulfillRandomWords`), keeping Solady ownership
// and a single VRF path. Subscription is used over direct funding because the wrapper's real mainnet
// callback latency (median 7, p95 46, max 102 blocks) both trips the pool's slippage guard constantly and
// breaks the late-callback anti-steering window; subscription callbacks land within ~5-7 blocks.
import {IVRFCoordinatorV2Plus} from "@chainlink/contracts/src/v0.8/vrf/dev/interfaces/IVRFCoordinatorV2Plus.sol";
import {VRFV2PlusClient} from "@chainlink/contracts/src/v0.8/vrf/dev/libraries/VRFV2PlusClient.sol";

// Uniswap v4 — FWA buys FWAToken for purchasers by driving the ETH/FWAToken pool directly (as an unlock
// callback), exactly like FWAToken's own buyback path. FWAToken, its hook and pool live in src/FWAToken.sol.
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {CurrencySettler} from "@uniswap/v4-core/test/utils/CurrencySettler.sol";
import {POOL_LP_FEE, POOL_TICK_SPACING} from "./FWAToken.sol";
import {FWAConfigKeys} from "./FWAConfigKeys.sol";

interface ITokenBurnable {
    function burn(uint256 amount) external;
}

/// @title FWA
/// @notice A randomized NFT acquisition pool with depositor-funded standing bids. A depositor lists
///         an ERC721 together with a chosen amount of ETH backing. That backing does two things: it
///         sets the listing's selection weight INVERSELY (weight is `NUM / backing`, so a
///         lightly-backed listing is selected more often and a richly-backed one less often), and it
///         funds an irrevocable standing bid from the depositor to reacquire the NFT. A purchaser
///         pays an expected-value-priced acquisition fee for a Chainlink VRF draw that allocates one
///         randomly selected listing in proportion to its weight. The purchaser then either keeps
///         the NFT or accepts the depositor's standing bid — selling the NFT back to its depositor
///         for the escrowed ETH. The two outcomes are mutually exclusive: a purchaser can never
///         retain both the NFT and the ETH.
/// @dev Economic design:
///      - Each listing's backing ETH is escrowed per listing and only ever settles that listing's
///        standing bid, so the contract is always solvent and any un-allocated listing is fully
///        withdrawable by its depositor.
///      - Acquisitions are priced at the pool's expected value times a protocol surcharge:
///        `EV = Σ(weightᵢ·backingᵢ) / Σweightᵢ`. With inverse weights (`weightᵢ·backingᵢ ≈ NUM`)
///        this reduces to the harmonic mean of the backings — so a pool of richer listings prices
///        *cheaper*, reflecting that an acquisition is far more likely to land a lightly-backed one.
///      - Acquisition fees are shared among depositors EQUALLY per active listing via a dividend
///        accumulator (each listing's fee share is a flat 1), so a lightly-backed listing earns the
///        same per-acquisition fee as a richly-backed one. This keeps acquisitions cheap and small
///        deposits attractive. Fees accrue as a withdrawable credit.
///      - The size incentive lives in a separate, marketable TOP-BACKED LISTING: a single tracked
///        top listing earns a `topListingShareBps` share off every acquisition into a visible,
///        growing pot that settles to the top holder's credit when their listing is allocated,
///        withdrawn, or taken over. The top slot tracks committed backing — a deposit (or a raise)
///        that clears the current top by `topThresholdBps` auto-seizes it, a vacant top is taken by
///        the next deposit, and an already-active listing seizes it via `claimTopSpot` once it
///        clears the bar. Reducing your own backing — a withdraw or a lower re-price — forfeits it.
///        Richly-backed listings also have low (inverse) weight, so they are allocated rarely and
///        hold the top slot longer, compounding the incentive for the highest-committed backers.
///      Selection runs in O(TREE_DEPTH) via a sparse segment tree over active listing slots.
///      Uses Chainlink VRF v2.5 SUBSCRIPTION (native payment): an owner-managed subscription pays the
///      fulfillment gas, and the purchaser pays a `vrfServiceFee` out of `msg.value` that self-funds the
///      subscription — so an acquisition never draws down escrowed backing or fees.
contract FWA is Ownable, ReentrancyGuard, IUnlockCallback {
    using CurrencySettler for Currency;

    /*//////////////////////////////////////////////////////////////
                                TYPES
    //////////////////////////////////////////////////////////////*/

    enum ListingStatus {
        None,
        Active,
        Allocated,
        Withdrawn,
        Settled,
        // A deposit made while an acquisition was pending: escrowed but NOT yet in the selection
        // pool. It matures into `Active` after `activationDelayBlocks` via the FIFO staging queue,
        // so a deposit can never be informed by an in-flight VRF word. Appended last so the numeric
        // values of the pre-existing states stay stable for indexers.
        Staged
    }

    enum AcquisitionStatus {
        None,
        Pending,
        Fulfilled,
        Cancelled, // cancelled via cancelAcquisition after the acquisition timeout; escrowed fee refunded
        Refunded // callback landed on an empty pool; escrowed fee refunded, no listing allocated
    }

    struct Listing {
        address collection;
        address depositor;
        address purchaser;
        uint256 tokenId;
        uint256 weight; // selection weight; derived as NUM / backing (weight ∝ 1 / backing)
        uint256 value; // backing ETH escrowed for this listing (funds the depositor's standing bid)
        uint256 feeShare; // fee-distribution share key, √backing, fixed at deposit
        uint256 feeDebt; // dividend-accumulator checkpoint (scaled by SCALE)
        uint256 slot;
        uint64 allocatedAt; // timestamp the listing was allocated; gates the purchaser settlement window
        ListingStatus status;
    }

    struct Acquisition {
        address purchaser;
        uint256 requestBlock; // block the acquisition was requested; gates the cancellation timeout
        uint256 priceEscrowed; // acquisition fee held until the acquisition settles (distributed) or is refunded
        uint256 listingId;
        AcquisitionStatus status;
    }

    /*//////////////////////////////////////////////////////////////
                               CONSTANTS
    //////////////////////////////////////////////////////////////*/

    /*
        Supports 2^32 simultaneously active listings.

        This does NOT allocate 2^32 storage slots. The tree is a mapping,
        so only nodes that are actually touched consume storage.

        Each insertion/removal/selection takes roughly TREE_DEPTH steps.
    */
    uint256 internal constant TREE_DEPTH = 32;
    uint256 internal constant CAPACITY = 1 << TREE_DEPTH;

    /*
        Segment tree layout:

                           node 1
                         /        \
                    node 2         node 3
                    / ...           ... \

        Leaves begin at index CAPACITY.

        Listing slot 1           => tree node CAPACITY
        Listing slot 2           => tree node CAPACITY + 1
        Listing slot CAPACITY    => tree node (2 * CAPACITY) - 1
    */
    uint256 internal constant LEAF_BASE = CAPACITY;

    /// @notice Denominator for basis-point math.
    uint256 public constant BPS = 10_000;

    /// @notice Fixed-point numerator for the inverse selection weight. A listing's acquisition weight is
    ///         `INVERSE_WEIGHT_NUMERATOR / value`, so selection weight are INVERSELY proportional to backing.
    ///         As a shared constant it cancels in the relative selection weight between any two listings and
    ///         only sets the absolute precision of the weights; sized far above any realistic
    ///         backing so `NUM / value` never rounds to zero for a sane listing.
    uint256 internal constant INVERSE_WEIGHT_NUMERATOR = 1e36;

    /// @notice Fixed-point scale for the fee dividend accumulator. Fees are shared by the
    ///         per-listing key `√value` (summed into `feeShareTotal`); SCALE keeps
    ///         `fee·SCALE / feeShareTotal` from rounding to zero and silently dropping fees.
    ///         The product `feeShare·accFeePerEV` is bounded by `Σfees·SCALE` (≈1e60 for any
    ///         realistic fee history), comfortably within uint256.
    uint256 internal constant SCALE = 1e36;

    /*//////////////////////////////////////////////////////////////
                              VRF CONFIG
    //////////////////////////////////////////////////////////////*/

    /// @notice Chainlink VRF v2.5 coordinator. FWA requests randomness against `vrfSubId` and the
    ///         coordinator calls `rawFulfillRandomWords` back (the only authorized caller). Owner-settable
    ///         (`setAddr(VRF_COORDINATOR)`) so a Chainlink coordinator migration can be followed without redeploy.
    IVRFCoordinatorV2Plus internal s_vrfCoordinator;

    /// @notice The VRF subscription that pays fulfillment gas. Owned by an EOA/multisig (which runs
    ///         `createSubscription`/`addConsumer` and can cancel/recover); FWA only funds it via the
    ///         permissionless `fundSubscriptionWithNative`, self-funded from the collected `vrfServiceFee`.
    uint256 internal vrfSubId;

    /// @notice VRF gas lane (key hash) selecting the price ceiling for requests. Owner-settable.
    bytes32 internal vrfKeyHash;

    /// @notice Number of random words requested per acquisition.
    uint32 internal constant NUM_WORDS = 1;

    /// @notice Gas limit for the VRF fulfillment callback. `fulfillRandomWords` is fixed-depth (no
    ///         unbounded loops — the O(TREE_DEPTH) selection walk plus fee/top/FWAToken settlement), but
    ///         the FIRST acquisition pays cold-storage (zero->nonzero SSTORE) costs that in-memory unit
    ///         benchmarks warm away: a real Sepolia-fork execution with FWAToken wired measured ~578k gas
    ///         (vs ~266k warm). The limit MUST clear that or the coordinator's callback runs out of
    ///         gas and the acquisition is never recorded (a silently-lost acquisition).
    /// @dev    Set to 1,300,000 because `fulfillRandomWords` force-drains the staging queue (up to
    ///         `maxActivationsPerCallback` segment-tree inserts, each ~104k gas) before selection. Sized
    ///         for the worst honored callback ≈ cold base (~578k) + `maxActivationsPerCallback`(3) × ~104k
    ///         ≈ 890k, leaving ~40% headroom. The drain is additionally bounded by a `gasleft()` reserve
    ///         so selection + settlement + FWAToken accounting always finish. Under the SUBSCRIPTION model
    ///         the coordinator bills the subscription only the ACTUAL gas used (not this limit), so a
    ///         generous limit is not paid for per request — but it MUST stay ≤ the coordinator's
    ///         `maxGasLimit` on the target chain (2,500,000 on mainnet). Owner-adjustable UPWARD only:
    ///         floored at `MIN_CALLBACK_GAS_LIMIT` so it always covers a full `maxActivationsPerCallback`
    ///         drain before the `gasleft()` reserve, keeping the backlog-refund fork (and the steering
    ///         re-roll it enables) unreachable via the gas path.
    uint32 public callbackGasLimit = 1_300_000;

    /// @notice Floor on `callbackGasLimit`. Sized so a worst-case honored callback — cold base (~578k) +
    ///         `maxActivationsPerCallback`(3) expensive activations (top-seizure) + the
    ///         `STAGING_DRAIN_GAS_RESERVE`(800k) tail — always completes without the drain tripping the
    ///         reserve and taking the `AcquisitionRefundedBacklog` fork. Enforced in `setUint`.
    uint32 internal constant MIN_CALLBACK_GAS_LIMIT = 1_300_000;

    /// @notice Block confirmations the coordinator waits before responding. Floored at
    ///         `MIN_REQUEST_CONFIRMATIONS` (3) — this is both the Chainlink mainnet minimum and the
    ///         security axiom the anti-steering window relies on (no VRF word can exist before
    ///         `requestBlock + requestConfirmations`); see `_checkWindowInvariants`.
    uint16 internal requestConfirmations = 3;

    /// @notice Floor on `requestConfirmations`. It is the security axiom — no VRF word can exist before
    ///         this many blocks — so the setters never let it drop below the Chainlink minimum of 3.
    uint256 internal constant MIN_REQUEST_CONFIRMATIONS = 3;

    /*//////////////////////////////////////////////////////////////
                          VRF SERVICE FEE (SUBSCRIPTION)
    //////////////////////////////////////////////////////////////*/

    /// @notice Gas figure the purchaser's `vrfServiceFee` is priced on — the EXPECTED real fulfillment
    ///         cost (~700k), NOT `callbackGasLimit`. The coordinator bills the subscription only the actual
    ///         gas used (~270-550k), so pricing on a padded expected-actual with a margin reliably
    ///         over-collects vs the real charge, keeping the subscription solvent. Owner-adjustable.
    uint256 internal vrfServiceGasEstimate = 700_000;

    /// @notice Margin over raw gas cost in the `vrfServiceFee`, in bps. Sits at/above the coordinator's
    ///         native premium (24% on mainnet) so the collected fee covers premium + flat fee + buffer.
    uint256 internal vrfServiceMarginBps = 3_000; // 30%

    /// @notice Flat wei component of the `vrfServiceFee`, covering the coordinator's fixed native flat fee
    ///         (which does not scale with gas). Owner-adjustable; `0` disables the flat component.
    uint256 internal vrfServiceFlatWei;

    /// @notice ETH collected from purchasers' VRF service fees, held to refill the subscription via
    ///         `topUpSubscription`. Tracked separately from escrowed backing/fees so it is never
    ///         commingled with the per-listing solvency pool.
    uint256 public vrfReserve;

    /// @notice Auto-forward `vrfReserve` into the subscription from within `acquire` once it reaches this
    ///         threshold, so the sub self-funds without an owner transaction. `0` disables auto-forward
    ///         (the permissionless `topUpSubscription` can still be called). Owner-adjustable.
    uint256 internal vrfAutoTopUpThreshold = 0.05 ether;

    /*//////////////////////////////////////////////////////////////
                            ACQUISITION WINDOWS
    //////////////////////////////////////////////////////////////*/

    /// @notice Blocks a deposit made while an acquisition is pending must age in the FIFO staging
    ///         queue before it joins the selection pool (D). A VRF word for request `r` cannot exist
    ///         before `r + requestConfirmations`, so a word-informed deposit matures no earlier than
    ///         `r + requestConfirmations + activationDelayBlocks`, strictly later than the latest
    ///         callback any honored acquisition can have (`r + maxCallbackDelayBlocks`). That gap is
    ///         the reorg safety margin. Owner-adjustable; the setters keep
    ///         `maxCallbackDelayBlocks < requestConfirmations + activationDelayBlocks`.
    uint256 public activationDelayBlocks = 10;

    /// @notice A VRF callback landing more than this many blocks after its request is gracefully
    ///         refunded instead of paid out (R) — the "late-callback refund". Bounds when a callback
    ///         can still steer: past `requestBlock + R` a callback is dead, which is what lets the
    ///         exit gate reopen without waiting for callbacks to actually land. Must stay strictly
    ///         below `requestConfirmations + activationDelayBlocks` (enforced in the setters) so no
    ///         honored callback can ever observe a word-informed staging activation.
    uint256 public maxCallbackDelayBlocks = 8;

    /// @notice Hard ceiling on staging activations drained inside a single `fulfillRandomWords`
    ///         callback, AND the cap on the staging queue length (`_createListing`). IMMUTABLE by design:
    ///         the anti-steering guarantee rests on the invariant "the block-matured backlog never exceeds
    ///         what one callback drain clears", which is enforced in TWO places — the push-time queue cap
    ///         and the callback drain bound. If this value could change at runtime those two could
    ///         desynchronize (lower it against a live backlog, or raise it past what `callbackGasLimit`
    ///         covers) and re-open the word-informed select-vs-refund steering re-roll. Set once at
    ///         deployment with NO `setUint` branch, so it is immutable in practice and both sites always
    ///         read the same value that can never drift. Kept low (3) to hold `callbackGasLimit` — and thus
    ///         the per-request VRF fee — tight; `callbackGasLimit` is floored at `MIN_CALLBACK_GAS_LIMIT` so
    ///         draining 3 activations can never trip the `gasleft()` reserve and reach the backlog-refund
    ///         fork. Changing it requires a redeploy (FWA is the redeployable leg — see docs/MIGRATION.md).
    ///         (Left a storage variable rather than a `constant` only because, under `optimizer_runs = 1`,
    ///         the constant form shifted the storage layout and grew the runtime bytecode past EIP-170.)
    uint256 internal maxActivationsPerCallback = 3;

    /// @notice Gas the staging drain leaves unspent when invoked inside the VRF callback, reserved so
    ///         the remainder of `fulfillRandomWords` (selection walk + fee/top/FWAToken settlement, or a
    ///         refund) always completes. A staged activation is a full O(TREE_DEPTH) tree insert plus
    ///         accumulator work; worst-case fresh-subtree inserts run into the low hundreds of thousands
    ///         of gas, and the baseline callback tail measured ~578k, so ~800k of headroom keeps the
    ///         drain from starving the settlement it precedes.
    uint256 internal constant STAGING_DRAIN_GAS_RESERVE = 800_000;

    /// @notice Number of acquisitions whose VRF callback has not yet resolved. Incremented per request
    ///         and decremented on every terminal callback outcome and on `cancelAcquisition`, so it is
    ///         exactly the count of live VRF words. `0` means no word can exist — the fast path that
    ///         lets deposits activate inline and exits/re-prices settle instantly.
    uint256 public pendingAcquisitionCount;

    /// @notice A pending acquisition whose VRF callback has not landed within this many blocks of the
    ///         request becomes cancellable, refunding the purchaser's escrowed acquisition fee. Bounded
    ///         below by `requestConfirmations` so an acquisition can never be cancelled before a
    ///         legitimate callback could realistically arrive. Owner-adjustable.
    uint256 public selectionTimeoutBlocks = 30;

    /// @notice Upper bound on the configurable block windows, ≈ 1 day at 12s blocks, so none of the
    ///         staging delay, late-callback horizon, or cancellation timeout can be configured to an
    ///         unreasonable span.
    uint256 internal constant MAX_WINDOW_BLOCKS = 7_200;

    /// @notice Max acquisitions a single `acquireBatch` batch may fire, bounding the request-tx loop.
    ///         Owner-adjustable.
    uint256 internal maxAcquisitionsPerTx = 5;

    /// @notice Block number of the most recent acquisition request. The exit gate blocks withdrawals
    ///         and re-prices while `pendingAcquisitionCount != 0` and
    ///         `block.number <= lastSelectionBlock + maxCallbackDelayBlocks`: past that horizon every
    ///         still-pending request is already refund-only (its callback can no longer be honored),
    ///         so an exit then can't steer anything, and the gate reopens without waiting for callbacks.
    uint256 internal lastSelectionBlock;

    /// @notice Gates acquisitions. Starts `false` so the pool deploys in a "loading" phase: deposits
    ///         and withdrawals work, but no one can acquisition until the owner opens the game. Owner
    ///         flips it on with `setBool(ACQUISITIONS_ENABLED, true)`.
    bool internal acquisitionsEnabled;

    /// @notice Emergency switch. When on, acquisitions (`acquire`) and deposits (`listNFT`)
    ///         are halted and depositors may withdraw immediately — the withdrawal lock window
    ///         is bypassed. Purchaser claims, acquisition fulfillment, and acquisition cancellation still settle
    ///         so nothing locks. Owner-toggled, independent of `acquisitionsEnabled`.
    bool internal withdrawOnly;

    /// @notice When true, only collections in `collectionWhitelisted` may be deposited as NEW
    ///         listings; flip it off to allow any ERC721. Affects deposits only — listings already in
    ///         the pool, plus acquisitions and claims, are never gated by the whitelist. Owner-toggled.
    bool internal whitelistEnabled = true;

    /// @notice Collections allowed for NEW listing deposits while `whitelistEnabled` is true.
    mapping(address => bool) public collectionWhitelisted;

    /// @dev Owner-appointed address (typically a curation contract) also allowed to update the
    ///      collection whitelist. Zero (the default) means owner-only. Set via
    ///      `setAddr(WHITELIST_MANAGER, ...)`; indexers track it through `ConfigSet`.
    address internal whitelistManager;

    /*//////////////////////////////////////////////////////////////
                            ECONOMIC CONFIG
    //////////////////////////////////////////////////////////////*/

    /// @notice Protocol surcharge added on top of expected value when pricing an acquisition, in bps.
    uint256 internal surchargeBps = 1_000; // 10%

    /// @notice Max allowed drift, in bps, between the acquisition fee escrowed at request time and the
    ///         live acquisition fee when the VRF callback lands. If the pool's price has moved more than
    ///         this in EITHER direction, the acquisition is refunded instead of paid out — preventing a
    ///         thin pool from being drained by concurrent acquisitions that lock in a stale cheap price.
    uint256 public selectionSlippageBps = 500; // 5%

    /// @notice Fraction of a listing's backing a purchaser receives if they take ETH, in bps.
    ///         The retained remainder is the settlement penalty, routed per `retainedToProtocol`.
    uint256 public settlementDiscountBps = 8_500; // purchaser gets 85% on an ETH settlement

    /// @notice How long the purchaser has the exclusive right to choose NFT-or-ETH. After it lapses
    ///         the depositor may resolve the listing themselves (`depositorReclaimBacking` /
    ///         `depositorReclaimNFT`); the purchaser can still claim too. Must be <= `finalizeWindow`.
    uint256 public settlementWindow = 24 hours;

    /// @notice After this elapses from the acquisition with no resolution, `finalizeUnsettled` becomes
    ///         permissionless (default: NFT to purchaser, backing to depositor), so assets never
    ///         lock even if both parties walk away. Must be >= `settlementWindow`.
    uint256 public finalizeWindow = 7 days;

    /// @notice Minimum backing ETH a deposit must escrow. `0` disables the floor. Guards against dust
    ///         listings that would distort the pool's pricing and selection weight, and — because the
    ///         acquisition-fee split is a flat share per active listing — raises the capital cost of
    ///         sybil fee-farming with many tiny listings. Defaults to a non-zero floor for that reason;
    ///         owner-adjustable (including back to `0`).
    uint256 internal minBacking = 0.01 ether;

    /// @notice Lower bound on the ETH settlementDiscount, so the purchaser's ETH option can never be
    ///         configured to pay out (almost) nothing.
    uint256 internal constant MIN_SETTLEMENT_DISCOUNT_BPS = 5_000;

    /// @notice Protocol fee on each acquisition, in bps of the pool acquisition fee, routed to the owner.
    ///         Carved out of the depositor surcharge — the purchaser pays the same total. `0` disables.
    uint256 public ownerAcquisitionFeeBps = 100; // 1%

    /// @notice Protocol fee on an NFT-outcome resolution (`keepNFT` / `depositorReclaimBacking` /
    ///         `finalizeUnsettled`), in bps of the listing value, taken from the depositor's backing
    ///         return. ETH settlements are NOT charged this — there the retained settlementDiscount is the
    ///         protocol's whole take (see `retainedToProtocol`), so the purchaser keeps the full
    ///         `settlementDiscountBps`. Bounded to `<= settlementDiscountBps`. `0` disables.
    uint256 public ownerSettlementFeeBps = 100; // 1% of listing value

    /// @notice Destination of the retained settlementDiscount on an ETH claim — the `1 - settlementDiscountBps` slice of
    ///         backing a purchaser forgoes by accepting the bid instead of taking the NFT. When true (the
    ///         default), that settlement penalty accrues to the protocol; when false it is shared among
    ///         active depositors (the original behaviour). Owner-toggled; does not change what the
    ///         purchaser receives, only who keeps the forgone remainder.
    bool public retainedToProtocol = true;

    /// @notice Slice of each acquisition's distributable fee routed to the top-listing pot, in bps.
    ///         Carved before the equal per-listing distribution and credited to the top holder; the
    ///         purchaser pays the same total. `0` disables (topListingShare folds back into the equal split).
    uint256 public topListingShareBps = 500; // 5% of the distributable acquisition fee

    /// @notice Hysteresis for seizing the top: a challenger's backing must be at least the current
    ///         top's value × (1 + `topThresholdBps`/BPS) to take it via `claimTopSpot`.
    ///         `0` means ties (>=) acquire. Stops the top from flipping on a dust-sized overtake.
    uint256 public topThresholdBps = 1_000; // must exceed the top by 10%

    /*//////////////////////////////////////////////////////////////
                            LISTING STORAGE
    //////////////////////////////////////////////////////////////*/

    uint256 public nextListingId = 1;

    mapping(uint256 listingId => Listing) public listings;

    /// @notice Recipient entitled to pull a resolved listing's NFT whose delivery reverted at
    ///         resolution (a pausable/non-standard/misbehaving collection). `0` if none pending.
    ///         The ETH side of that resolution already settled; only the NFT is outstanding.
    mapping(uint256 listingId => address recipient) public stuckNFTRecipient;

    /*//////////////////////////////////////////////////////////////
                          STAGING QUEUE (FIFO)
    //////////////////////////////////////////////////////////////*/

    /*
        Deposits made while an acquisition is pending are parked here — escrowed but excluded from
        every pool total and from the selection tree — until they mature (`activationDelayBlocks`).
        A doubly-linked list keyed by listing ID so `cancelStagedListing` unlinks in O(1) and leaves
        no tombstone for the callback drain to scan. FIFO: activation always drains from the head, and
        because entries are pushed in block order, once the head is not yet matured no later entry is.
    */
    uint256 internal stagingHead; // first (oldest) staged listing; 0 when empty
    uint256 internal stagingTail; // last (newest) staged listing; 0 when empty
    mapping(uint256 listingId => uint256) internal stagingNext; // toward the tail; 0 = none
    mapping(uint256 listingId => uint256) internal stagingPrev; // toward the head; 0 = none

    /// @notice Live staging-queue length, kept in lockstep with the FIFO by `_stagingPush`/`_stagingUnlink`.
    uint256 internal stagedCount;

    /// @notice Optional tightening of the staging-queue cap. The EFFECTIVE cap is always bounded by
    ///         `maxActivationsPerCallback` (enforced in `_createListing`), so the block-matured backlog can
    ///         never exceed what one `fulfillRandomWords` drain clears — the callback therefore always fully
    ///         sweeps and selects (never the `AcquisitionRefundedBacklog` fork), which is what closes the
    ///         word-informed select-vs-refund steering re-roll and the backlog-stuffing DoS. `0` (the
    ///         default) means "just the drain bound"; a non-zero value only ever tightens the cap to a
    ///         SMALLER number (a value above the drain bound has no effect). A deposit that would exceed
    ///         the effective cap reverts `StagingQueueFull`. Owner-set via `setUint(MAX_STAGED_LISTINGS, ...)`.
    uint256 internal maxStagedListings;

    /// @notice Block a staged listing entered the queue; it matures at
    ///         `listingStagedAtBlock + activationDelayBlocks`. Kept in its own mapping (rather than the
    ///         `Listing` struct) so the public `listings()` getter ABI an indexer relies on stays stable.
    mapping(uint256 listingId => uint256) public listingStagedAtBlock;

    /*
        Active slot => permanent listing ID.

        A listing ID is never reused.
        A tree slot can be reused after its listing leaves the active pool.
    */
    mapping(uint256 slot => uint256 listingId) public slotToListing;

    uint256 public activeListingCount;
    uint256 public totalWeight;

    /// @notice Σ(weightᵢ · valueᵢ) over active listings. Drives the expected-value acquisition price:
    ///         with inverse weights each term `weightᵢ·valueᵢ ≈ NUM`, so this tracks
    ///         ≈ `activeListingCount · NUM` and `weightedBackingTotal / totalWeight` works out to
    ///         the harmonic mean of the values. (Fee distribution uses `feeShareTotal`, not this.)
    uint256 public weightedBackingTotal;

    /// @notice Σ feeShareᵢ over active listings — the denominator for the fee dividend accumulator.
    ///         Each listing's share is a flat 1 (equal-per-listing distribution), so this tracks
    ///         `activeListingCount`. Kept as its own running sum so the fee basis stays independent of
    ///         the EV-based acquisition-price basis (`weightedBackingTotal`). The size incentive that the old
    ///         √value weighting provided now lives in the separate top-listing topListingShare.
    uint256 public feeShareTotal;

    /*//////////////////////////////////////////////////////////////
                          FEE DISTRIBUTION
    //////////////////////////////////////////////////////////////*/

    /// @dev Accumulated fee per unit of fee share (a flat 1 per listing), scaled by SCALE.
    ///      A listing's pending fees are `feeShare * accFeePerEV / SCALE - feeDebt`.
    uint256 internal accFeePerEV;

    /// @notice Withdrawable earnings (settled acquisition-fee share) per depositor.
    mapping(address depositor => uint256 amount) public feeCredit;

    /// @notice Protocol fees accrued — the acquisition-fee cut, the settlementDiscount cut, and any distribution
    ///         that had no active pool to receive it — held in-contract until paid out via the
    ///         permissionless `payoutFees`.
    uint256 public accruedOwnerFees;

    /// @notice Destination for protocol fees. Owner-configurable; defaults to the deployer.
    ///         Anyone may call `payoutFees` to push the accrued balance here.
    address public payoutAddress;

    /*//////////////////////////////////////////////////////////////
                              TOP LISTING
    //////////////////////////////////////////////////////////////*/

    /// @notice The active listing currently holding the top; `0` when vacant. The top earns a
    ///         topListingShare off every acquisition (`topListingShareBps`). A deposit or claim that clears the bar
    ///         auto-seizes it, but we store only this id: on vacate we never scan for or backfill to
    ///         the next-largest listing — the top simply opens until the next deposit or claim takes it.
    uint256 public topListingId;

    /// @notice TopListingShare accrued for the CURRENT top holder but not yet settled — a visible, growing
    ///         pot. It is credited to the holder's `feeCredit` the moment the top is vacated (its
    ///         listing is allocated, withdrawn, or taken over) and then resets to 0 for the next holder, so
    ///         each holder banks exactly what accrued during their tenure.
    uint256 public topListingPot;

    /*//////////////////////////////////////////////////////////////
                              FWAToken TOKEN
    //////////////////////////////////////////////////////////////*/

    /// @notice The FWAToken incentive token. FWA is registered as a distributor on it, so it can move the
    ///         emission bucket it holds and deliver pool buys without tripping the transfer lock.
    address public token;
    /// @notice The Uniswap v4 PoolManager for the ETH/FWAToken pool, used to buy FWAToken for purchasers.
    IPoolManager public tokenPoolManager;
    /// @notice The FWAToken pool's hook (the third leg of the pool key alongside the token + ETH).
    address public tokenHook;

    /// @notice Whether a purchaser may accept the bid as FWAToken via `acceptBidAsTokens`. Owner-toggled; `acceptDepositorBid` (the
    ///         plain ETH settlement) is always available regardless.
    bool internal acceptBidAsTokensEnabled = true;

    /// @notice Emission window: each bucket streams uniformly over 15 days (1% of supply per bucket per day
    ///         at the 150M bucket size).
    uint256 internal constant EMISSION_DAYS = 15;
    uint256 internal constant EMISSION_DURATION = EMISSION_DAYS * 1 days;

    /// @notice Timestamp emissions began — set the first time acquisitions are enabled. 0 = not started.
    uint256 public emissionStart;

    // FWAToken-specific per-listing / per-acquisition fields are kept in their own mappings (rather than added to
    // the Listing/Acquisition structs) so the public `listings()` / `acquisitions()` getter ABIs an indexer relies on
    // stay stable.

    /// @notice √value, the FWAToken-emission share key, fixed at deposit / re-price.
    mapping(uint256 listingId => uint256) public listingSqrtBacking;
    /// @notice FWAToken-emission accumulator checkpoint for a listing (scaled by SCALE).
    mapping(uint256 listingId => uint256) public listingTokenDebt;
    /// @notice ETH slice of an acquisition's surcharge earmarked to buy FWAToken for the purchaser on success.
    mapping(uint256 requestId => uint256) public acquisitionTokenSlice;

    // --- Mechanism 1: dynamic surcharge split (purchaser FWAToken buy via pull-credit) ---

    /// @notice Cold-gap band, in seconds. An acquisition at gap ≤ `hotGap` routes 0% of the surcharge to a FWAToken
    ///         buy (all to depositors); at gap ≥ `coldGap`, 100%; linear between. `hotGap < coldGap`.
    uint256 internal hotGap = 60; // 1 min
    uint256 internal coldGap = 3600; // 60 min
    /// @notice Static override for the surcharge split. `-1` uses the dynamic cold-gap curve above; a
    ///         value in `[0, BPS]` forces exactly that fraction of every acquisition's surcharge to the purchaser's
    ///         FWAToken buy (0 = all to depositors, BPS = all buys FWAToken), ignoring activity.
    int256 internal forcedTokenShareBps = -1;
    /// @notice Timestamp of the most recent acquisition request, for the cold-gap measurement.
    uint256 internal lastAcquisitionTs;
    /// @notice Per-purchaser ETH earmarked (on successful acquisitions) to buy FWAToken, pulled by `claimAccruedTokens`.
    mapping(address purchaser => uint256 ethOwed) public tokenBuyAllowance;
    /// @notice Total outstanding `tokenBuyAllowance` ETH — a liability tracked for solvency.
    uint256 public tokenBuyAllowanceTotal;
    /// @notice True only while FWA is mid-swap buying FWAToken. The FWAToken hook reads this to authorize the
    ///         buy while external buys are gated — sender-agnostic, so it survives any routing change.
    ///         Set true/false around the swap inside `unlockCallback`; the PoolManager lock makes the
    ///         window exclusive, so no external buy can occur while it is up.
    bool public isBuying;

    // --- Mechanism 2: depositor emission (continuous, √value-weighted) ---

    /// @notice Σ √value over active listings — the FWAToken-emission accumulator denominator.
    uint256 public sqrtBackingTotal;
    /// @notice Accumulated FWAToken per unit of √value, scaled by SCALE.
    uint256 public accTokenPerSqrt;
    /// @notice Last time `accTokenPerSqrt` was advanced (capped at the emission end).
    uint256 public lastTokenAccrual;
    /// @notice FWAToken emitted to depositors per second (depositor bucket / EMISSION_DURATION).
    uint256 internal depositorRatePerSec;
    /// @notice Settled FWAToken owed to a depositor (from exits / re-prices), pulled via `withdrawTokens`.
    mapping(address depositor => uint256 amount) public tokenCredit;

    // --- Protocol-fee -> FWAToken buy pressure (Phase-2 sink) ---

    /// @notice Fraction of accrued protocol fees (the in-game cuts: acquisition cut + NFT-settlementDiscount + retained
    ///         settlementDiscount) routed into FWAToken buy pressure on `payoutFees`; the rest still pays out to the
    ///         owner. `0` = off (default) — flip on for Phase 2. The LP 1% fee is never included.
    ///         The buy/burn/redistribute then happens in the FWAToken token's TWAP `buyback`; the sink mode
    ///         (burn vs redistribute) lives there.
    uint256 internal protocolFeeToTokenBps;

    // --- Mechanism 3: purchaser emission (discrete daily epochs) ---

    /// @notice FWAToken pot for each day, split pro-rata by that day's successful acquisitions.
    uint256 public purchaserDailyPot;
    /// @notice Extra FWAToken routed into a day's purchaser pot by buybacks (Mechanism 2 → purchaser side).
    ///         Adds on top of the fixed `purchaserDailyPot` during emission days; sole pot afterwards.
    mapping(uint256 epoch => uint256) public purchaserEpochPot;
    mapping(uint256 epoch => uint256 acquisitions) public acquisitionsInEpoch;
    mapping(uint256 epoch => mapping(address purchaser => uint256 acquisitions)) public userAcquisitionsInEpoch;
    mapping(uint256 epoch => mapping(address purchaser => bool)) public purchaserClaimed;
    /// @notice Closed days with zero acquisitions whose pot the owner has reclaimed (can't be double-swept).
    mapping(uint256 epoch => bool) public purchaserEpochSwept;

    /*//////////////////////////////////////////////////////////////
                          SPARSE SEGMENT TREE
    //////////////////////////////////////////////////////////////*/

    /*
        tree[node] contains the total weight beneath that node.

        This replaces a giant array. Unused nodes simply return zero.
    */
    mapping(uint256 node => uint256 weight) internal tree;

    /*//////////////////////////////////////////////////////////////
                            SLOT FREE LIST
    //////////////////////////////////////////////////////////////*/

    /*
        Slots are initially allocated sequentially.

        When a listing is allocated or withdrawn, its slot is placed into
        a linked-list free pool and can be assigned to another listing.
    */
    uint256 internal nextUnusedSlot = 1;
    uint256 internal freeSlotHead;

    mapping(uint256 slot => uint256 nextFreeSlot) internal nextFreeSlot;

    /*//////////////////////////////////////////////////////////////
                              ACQUISITION STORAGE
    //////////////////////////////////////////////////////////////*/

    mapping(uint256 requestId => Acquisition) public acquisitions;

    /*//////////////////////////////////////////////////////////////
                                EVENTS
    //////////////////////////////////////////////////////////////*/

    event NFTListed(
        uint256 indexed listingId,
        uint256 indexed slot,
        address indexed depositor,
        address collection,
        uint256 tokenId,
        uint256 weight,
        uint256 value
    );

    /// @param value The listing's backing/weight, so an indexer can debit the pool's active value
    ///        from this event alone (no join back to `NFTListed`).
    event ListingWithdrawn(uint256 indexed listingId, address indexed depositor, uint256 value);

    /// @dev A deposit landed while an acquisition was pending, so it was parked in the staging queue
    ///      instead of activating immediately. It becomes selectable once activated (`NFTListed`) after
    ///      `activationDelayBlocks`. `stagedAtBlock` lets an indexer compute the maturity block.
    event ListingStaged(
        uint256 indexed listingId,
        address indexed depositor,
        address collection,
        uint256 tokenId,
        uint256 value,
        uint256 stagedAtBlock
    );

    /// @dev A depositor cancelled a still-staged listing before it activated; NFT + backing returned.
    event StagedListingCancelled(uint256 indexed listingId, address indexed depositor, uint256 value);

    /// @dev A depositor re-priced an active listing's backing. `newWeight` lets an indexer update
    ///      the active pool weight/value from this event alone.
    event BackingUpdated(
        uint256 indexed listingId, address indexed depositor, uint256 oldBacking, uint256 newBacking, uint256 newWeight
    );

    event AcquisitionRequested(uint256 indexed requestId, address indexed purchaser, uint256 acquisitionFee, uint256 totalWeight);

    /// @dev A stale pending acquisition was cancelled (`cancelAcquisition`) and its escrowed acquisition fee refunded.
    event AcquisitionCancelled(uint256 indexed requestId, address indexed purchaser, uint256 refund);

    /// @dev An acquisition's callback landed on an empty pool: no listing could be allocated, so the escrowed
    ///      acquisition fee was refunded to the purchaser.
    event AcquisitionRefundedNoListing(uint256 indexed requestId, address indexed purchaser, uint256 refund);

    /// @dev An acquisition's callback landed after the pool's price drifted past `selectionSlippageBps` from
    ///      the escrowed fee, so the acquisition was refunded instead of paid out. Distinct from
    ///      `AcquisitionRefundedNoListing` so the two refund causes are distinguishable off-chain.
    event AcquisitionRefundedSlippage(
        uint256 indexed requestId, address indexed purchaser, uint256 refund, uint256 escrowedFee, uint256 liveFee
    );

    /// @dev An acquisition's callback landed more than `maxCallbackDelayBlocks` after the request, so it
    ///      was refunded rather than honored (the late-callback refund that keeps a lingering,
    ///      possibly word-informed callback from steering). Distinct cause for off-chain accounting.
    event AcquisitionRefundedLate(
        uint256 indexed requestId, address indexed purchaser, uint256 refund, uint256 requestBlock, uint256 landedBlock
    );

    /// @dev An acquisition's callback could not clear the block-matured staging backlog within its
    ///      activation bound / gas reserve, so it was refunded instead of selecting against a
    ///      half-swept pool. Only reachable under deliberate queue stuffing.
    event AcquisitionRefundedBacklog(uint256 indexed requestId, address indexed purchaser, uint256 refund);

    /// @param depositor The listing's depositor, and `value` its backing/weight, so an indexer can
    ///        debit the pool's active value and attribute the deposit duration from this event
    ///        alone (no join back to `NFTListed`).
    event NFTAllocated(
        uint256 indexed requestId,
        uint256 indexed listingId,
        address indexed purchaser,
        address depositor,
        uint256 value,
        uint256 randomWord
    );

    event NFTKept(uint256 indexed listingId, address indexed purchaser, address indexed depositor, uint256 backing);

    /// @dev Old listing settled keepNFT-style but the NFT stayed in custody, re-listed as
    ///      `newListingId` with the purchaser as depositor. Purchaser/depositor/new backing are
    ///      recoverable from `NFTAllocated` plus the new listing's `NFTListed`/`ListingStaged`,
    ///      which fire separately.
    event NFTRelisted(uint256 indexed listingId, uint256 indexed newListingId, uint256 toDepositor);

    event DepositorBidAccepted(
        uint256 indexed listingId, address indexed purchaser, address indexed depositor, uint256 payout, uint256 retained
    );

    /// @dev Purchaser cashed out via `acceptBidAsTokens`: `ethPayout` of backing bought `tokenOut` FWAToken for them.
    event DepositorBidAcceptedAsTokens(
        uint256 indexed listingId,
        address indexed purchaser,
        address indexed depositor,
        uint256 ethPayout,
        uint256 retained,
        uint256 tokenOut
    );

    event UnsettledFinalized(uint256 indexed listingId, address indexed purchaser, address indexed depositor);

    /// @dev A resolved listing's NFT could not be delivered (the collection reverted); `recipient`
    ///      may pull it later via `recoverStuckNFT`. The resolution's ETH legs still settled.
    event NFTDeliveryFailed(uint256 indexed listingId, address indexed recipient, address collection, uint256 tokenId);

    event StuckNFTRecovered(uint256 indexed listingId, address indexed recipient);

    /// @dev Acquisition-fee share settled into a depositor's withdrawable `feeCredit`, keyed by the
    ///      listing whose accrued fees were settled. (Distributions with no active pool to receive
    ///      them are routed to protocol fees and emit `OwnerFeesAccrued` instead.) An indexer can
    ///      track each address's claimable balance as `Σ EarningsAccrued − Σ EarningsWithdrawn`.
    event EarningsAccrued(address indexed depositor, uint256 indexed listingId, uint256 amount);

    event EarningsWithdrawn(address indexed depositor, uint256 amount);

    /// @dev A single-value owner-config change (`setUint`/`setBool`/`setAddr`). `key` is a
    ///      `FWAConfigKeys` constant (globally unique across the three dispatchers); bools encode
    ///      as 0/1, addresses as `uint256(uint160(a))`, the VRF key hash as `uint256(keyHash)`.
    event ConfigSet(uint256 indexed key, uint256 value);
    /// @dev A purchaser paid `amount` wei of VRF service fee, escrowed in `vrfReserve` to refill the sub.
    event VrfServiceFeePaid(address indexed purchaser, uint256 amount);
    /// @dev `amount` wei of accumulated VRF service fees was pushed into the subscription's native balance.
    event SubscriptionFunded(uint256 indexed subId, uint256 amount);
    event CollectionWhitelistSet(address indexed collection, bool allowed);

    /// @dev Protocol fee accrued (from an acquisition, a claim, or an unallocated distribution).
    event OwnerFeesAccrued(uint256 amount);
    /// @dev Accrued protocol fees paid out to the payout address.
    event FeesPaidOut(address indexed to, uint256 amount);

    /// @dev The top moved to `listingId` (`0` = vacated); `depositor` is the new holder (or `0`).
    event TopListingSet(uint256 indexed listingId, address indexed depositor);
    /// @dev An acquisition's topListingShare was added to the live pot for the current top holder.
    event TopListingFunded(uint256 indexed listingId, uint256 amount, uint256 newPot);
    /// @dev The top was vacated; `amount` settled into `depositor`'s withdrawable `feeCredit`.
    event TopListingSettled(uint256 indexed listingId, address indexed depositor, uint256 amount);

    /// @dev A successful acquisition earmarked `slice` ETH of the surcharge to buy FWAToken for `purchaser`.
    event AcquisitionTokenAccrued(address indexed purchaser, uint256 slice, uint256 tokenShareBps);
    /// @dev `purchaser`'s accrued ETH was swapped to `tokenOut` FWAToken and delivered.
    event AccruedTokensClaimed(address indexed purchaser, uint256 ethSpent, uint256 tokenOut);
    /// @dev Depositor FWAToken emission settled/paid for `listingId`.
    event DepositorTokensAccrued(address indexed depositor, uint256 indexed listingId, uint256 amount);
    event TokensWithdrawn(address indexed depositor, uint256 amount);
    /// @dev `purchaser` claimed their share of day `epoch`'s purchaser pot.
    event PurchaserTokensClaimed(address indexed purchaser, uint256 indexed epoch, uint256 amount);
    /// @dev Bought-back FWAToken (`amount`) was routed into day `epoch`'s purchaser pot via a buyback.
    event PurchaserTokensRouted(uint256 indexed epoch, uint256 amount);
    event TokenConfigured(address token, address poolManager, address hook);
    event EmissionConfigured(uint256 depositorRatePerSec, uint256 purchaserDailyPot);
    event EmissionStarted(uint256 timestamp);
    event ColdGapBandsUpdated(uint256 hotGap, uint256 coldGap);
    /// @dev The pot of zero-acquisition closed day `epoch` was reclaimed to `to`.
    event EmptyEpochSwept(uint256 indexed epoch, address indexed to, uint256 amount);

    /// @dev The owner swept this contract's entire FWAToken balance in withdraw-only mode (migration).
    event TokensRescued(address indexed to, uint256 amount);
    event ForcedTokenShareBpsUpdated(int256 bps);
    /// @dev `amount` ETH of protocol fees was routed to the FWAToken token's buyback reserve on payout.
    event ProtocolFeesToToken(uint256 amount);
    /// @dev Bought-back FWAToken (`amount`) was redistributed to depositors via the √value accumulator.
    event ProtocolTokensRedistributed(uint256 amount);

    /*//////////////////////////////////////////////////////////////
                                ERRORS
    //////////////////////////////////////////////////////////////*/

    error ZeroBacking();
    error BelowMinBacking();
    error BackingTooHigh();
    error InvalidCollection();
    error CollectionNotWhitelisted();
    error ListingNotActive();
    error ListingNotStaged();
    error ListingNotAllocated();
    error NotDepositor();
    error NotPurchaser();
    error NoActiveListings();
    error WithdrawLocked();
    error AcquisitionNotPending();
    error SelectionNotStale();
    error UnknownRequest();
    error InvalidTreeResult();
    error ActiveListingCapacityReached();
    error StagingQueueFull();
    error NFTTransferFailed();
    error InsufficientPayment();
    error AcquisitionFeeTooHigh();
    error InvalidAcquisitionCount();
    error PoolValueTooLow();
    error SettlementWindowNotElapsed();
    error InvalidConfig();
    error NoEarnings();
    error NotStuckRecipient();
    error WithdrawOnlyActive();
    error AcquisitionsNotEnabled();
    error NoOwnerFees();
    error TopNotBeaten();
    error TokenNotConfigured();
    error NoTokenReward();
    error EmissionAlreadyStarted();
    error EpochNotClosed();
    error AlreadyClaimed();
    error SlippageBuy();
    error NotPoolManager();
    error NotToken();
    error OnlyCoordinator();
    error NoVrfReserve();
    error EpochNotEmpty();
    error AcceptBidAsTokensDisabled();
    // `Unauthorized()` is inherited from Solady's Ownable.

    /*//////////////////////////////////////////////////////////////
                              CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    /// @param coordinator Chainlink VRF v2.5 coordinator for the target chain.
    /// @param subId       The VRF subscription that pays fulfillment gas (owned by an EOA/multisig; the
    ///                    owner must `addConsumer(subId, address(this))` before acquisitions can settle).
    /// @param keyHash     The VRF gas lane (price ceiling) for requests.
    constructor(address coordinator, uint256 subId, bytes32 keyHash) {
        if (coordinator == address(0)) revert InvalidConfig();
        s_vrfCoordinator = IVRFCoordinatorV2Plus(coordinator);
        vrfSubId = subId;
        vrfKeyHash = keyHash;

        _initializeOwner(msg.sender);
        payoutAddress = msg.sender; // default the fee destination to the deployer

        // Emit the initial config so an indexer can reconstruct full state from logs alone,
        // without a contract read at the deploy block. (Solady's _initializeOwner already
        // logged OwnershipTransferred for the owner.) Constructor code is initcode-only, so
        // these emits cost no runtime bytecode.
        emit ConfigSet(FWAConfigKeys.VRF_COORDINATOR, uint256(uint160(coordinator)));
        emit ConfigSet(FWAConfigKeys.VRF_SUB_ID, subId);
        emit ConfigSet(FWAConfigKeys.VRF_KEY_HASH, uint256(keyHash));
        emit ConfigSet(FWAConfigKeys.VRF_SERVICE_GAS_ESTIMATE, vrfServiceGasEstimate);
        emit ConfigSet(FWAConfigKeys.VRF_SERVICE_MARGIN_BPS, vrfServiceMarginBps);
        emit ConfigSet(FWAConfigKeys.VRF_SERVICE_FLAT_WEI, vrfServiceFlatWei);
        emit ConfigSet(FWAConfigKeys.SURCHARGE_BPS, surchargeBps);
        emit ConfigSet(FWAConfigKeys.SETTLEMENT_DISCOUNT_BPS, settlementDiscountBps);
        emit ConfigSet(FWAConfigKeys.OWNER_ACQUISITION_FEE_BPS, ownerAcquisitionFeeBps);
        emit ConfigSet(FWAConfigKeys.OWNER_SETTLEMENT_FEE_BPS, ownerSettlementFeeBps);
        emit ConfigSet(FWAConfigKeys.SETTLEMENT_WINDOW, settlementWindow);
        emit ConfigSet(FWAConfigKeys.FINALIZE_WINDOW, finalizeWindow);
        emit ConfigSet(FWAConfigKeys.MIN_BACKING, minBacking);
        emit ConfigSet(FWAConfigKeys.CALLBACK_GAS_LIMIT, callbackGasLimit);
        emit ConfigSet(FWAConfigKeys.REQUEST_CONFIRMATIONS, requestConfirmations);
        emit ConfigSet(FWAConfigKeys.ACTIVATION_DELAY_BLOCKS, activationDelayBlocks);
        emit ConfigSet(FWAConfigKeys.MAX_CALLBACK_DELAY_BLOCKS, maxCallbackDelayBlocks);
        emit ConfigSet(FWAConfigKeys.MAX_ACTIVATIONS_PER_CALLBACK, maxActivationsPerCallback);
        emit ConfigSet(FWAConfigKeys.SELECTION_TIMEOUT_BLOCKS, selectionTimeoutBlocks);
        emit ConfigSet(FWAConfigKeys.ACQUISITIONS_ENABLED, 0); // deploys in the loading phase
        emit ConfigSet(FWAConfigKeys.WHITELIST_ENABLED, 1); // only whitelisted collections may deposit
        emit ConfigSet(FWAConfigKeys.PAYOUT_ADDRESS, uint256(uint160(payoutAddress)));
        emit ConfigSet(FWAConfigKeys.TOP_LISTING_SHARE_BPS, topListingShareBps);
        emit ConfigSet(FWAConfigKeys.TOP_THRESHOLD_BPS, topThresholdBps);
        emit ConfigSet(FWAConfigKeys.RETAINED_TO_PROTOCOL, retainedToProtocol ? 1 : 0);
    }

    /*//////////////////////////////////////////////////////////////
                           DEPOSIT AN ERC721
    //////////////////////////////////////////////////////////////*/

    /// @notice Escrow an ERC721 plus backing ETH as a listing. `msg.value` is both the ETH a
    ///         purchaser may take instead of the NFT and the listing's acquisition weight, so selection weight are
    ///         proportional to the backing.
    /// @dev Payable: the backing is held until the listing is allocated or withdrawn. The
    ///      depositor must approve this contract for the token first.
    function listNFT(address collection, uint256 tokenId)
        external
        payable
        nonReentrant
        returns (uint256 listingId)
    {
        listingId = _createListing(collection, tokenId, msg.sender);
    }

    /// @dev Shared listing constructor for `listNFT` (`pullFrom = msg.sender`) and `relistNFT`
    ///      (`pullFrom = address(this)`: the NFT is already in custody from the won listing, so the
    ///      pull is skipped). Applies the full new-deposit gauntlet and the staging-queue
    ///      anti-steering branch identically for both entry points. `msg.sender` is the new
    ///      depositor and `msg.value` the backing. NOTE: `pullFrom` is deliberately a runtime
    ///      address (not a bool flag) so via-IR's function specializer doesn't clone this body
    ///      per call site — the bytecode budget can't afford two copies.
    function _createListing(address collection, uint256 tokenId, address pullFrom)
        internal
        returns (uint256 listingId)
    {
        if (withdrawOnly) revert WithdrawOnlyActive();
        // Deposits are otherwise always allowed, even with acquisitions in flight: pool growth never
        // invalidates an acquisition, which selects against the live pool weight when its callback lands.
        if (msg.value == 0) revert ZeroBacking();
        if (msg.value < minBacking) revert BelowMinBacking();
        if (collection.code.length == 0) revert InvalidCollection();
        if (whitelistEnabled && !collectionWhitelisted[collection]) revert CollectionNotWhitelisted();

        uint256 value = msg.value;
        // Acquisition selection weight are INVERSELY proportional to the backing: weight = NUM / value, so a
        // cheaper listing is more likely to be allocated and a richer one less likely.
        uint256 weight = INVERSE_WEIGHT_NUMERATOR / value;
        if (weight == 0) revert BackingTooHigh();

        if (pullFrom != address(this)) {
            /*
                Using transferFrom deliberately instead of safeTransferFrom:

                1. The destination is this known contract.
                2. We do not need an ERC721 receiver callback.
                3. Random safe transfers sent directly to this contract revert
                   instead of becoming untracked listings.

                User must approve this contract first.
            */
            ERC721(collection).transferFrom(pullFrom, address(this), tokenId);

            // Optional defensive check for unusual NFT implementations.
            if (ERC721(collection).ownerOf(tokenId) != address(this)) {
                revert NFTTransferFailed();
            }
        }

        listingId = nextListingId++;

        // Fee-distribution share key: a flat 1, so acquisition fees split equally per active listing. The
        // size incentive the old √value weighting carried now lives in the separate top-listing
        // topListingShare. Fixed here so it never has to be recomputed (a re-price keeps the same share).
        uint256 feeShare = 1;

        // FWAToken-emission share key: √value (re-introduces the size incentive, for FWAToken only).
        uint256 sqrtValue = FixedPointMathLib.sqrt(value);

        // Record the listing's immutable economic fields now. The accumulator checkpoints
        // (`feeDebt`/`listingTokenDebt`), tree slot, tree weight, pool totals and top-spot bookkeeping
        // are ALL taken at activation (`_activateListing`), so a staged listing only ever earns from
        // acquisitions that happen after it actually joins the pool. `slot`/`feeDebt` are placeholders
        // here and are written at activation.
        listings[listingId] = Listing({
            collection: collection,
            depositor: msg.sender,
            purchaser: address(0),
            tokenId: tokenId,
            weight: weight,
            value: value,
            feeShare: feeShare,
            feeDebt: 0,
            slot: 0,
            allocatedAt: 0,
            status: ListingStatus.Active // provisional — set precisely in the branch below
        });
        listingSqrtBacking[listingId] = sqrtValue;

        // Fast path: with no acquisition pending, no VRF word can exist, so this deposit cannot be
        // word-informed — activate it into the selection pool immediately, exactly as before. (Flush any
        // already-matured staged entries first so FIFO order holds: older listings go live before this
        // fresh one.) While an acquisition IS pending, park the deposit in the FIFO staging queue to
        // mature over `activationDelayBlocks` — a word-informed deposit then can't be selectable in time
        // for any honored callback.
        if (pendingAcquisitionCount == 0) {
            _drainStaging(maxActivationsPerCallback);
            _activateListing(listingId);
        } else {
            // Cap the staging backlog at the per-callback drain bound so the block-matured backlog can
            // NEVER exceed what one `fulfillRandomWords` drain clears. That is what makes the callback
            // always fully sweep and select (never the `AcquisitionRefundedBacklog` fork), which in turn
            // removes the word-informed select-vs-refund re-roll: after the VRF word is public a purchaser
            // can no longer flip an honored callback between select and refund by staging/withholding a
            // matured backlog beyond the drain bound (it also closes the backlog-stuffing DoS). The
            // effective cap is `maxActivationsPerCallback`, tightened to a smaller explicit
            // `maxStagedListings` when the owner sets one (`0` = just the drain bound). Enforcing it here,
            // at the only place the queue grows, keeps the invariant unconditional (no setter can widen it).
            uint256 cap = maxActivationsPerCallback;
            uint256 explicitCap = maxStagedListings;
            if (explicitCap != 0 && explicitCap < cap) cap = explicitCap;
            if (stagedCount >= cap) revert StagingQueueFull();
            listings[listingId].status = ListingStatus.Staged;
            listingStagedAtBlock[listingId] = block.number;
            _stagingPush(listingId);
            emit ListingStaged(listingId, msg.sender, collection, tokenId, value, block.number);
        }
    }

    /*//////////////////////////////////////////////////////////////
                          STAGING QUEUE
    //////////////////////////////////////////////////////////////*/

    /// @notice Cancel one of your still-staged listings before it activates: returns the NFT and its
    ///         backing ETH.
    /// @dev Gated by the SAME exit lock as `withdrawListing`/`updateBacking`. A staged listing that
    ///      matures inside a live request's honored window is force-drained INTO that request's draw by
    ///      the callback (`_drainStaging` runs before selection), so keeping it vs cancelling it right
    ///      before the coordinator's fulfillment changes `totalWeight` — and therefore
    ///      `randomWords[0] % totalWeight`, i.e. which listing wins. Because the cancel decision can be made
    ///      AFTER the word is observable in the mempool, an un-gated cancel is a word-informed steering
    ///      lever (a single staged entry suffices; the PR-#1 queue cap does not prevent it). Applying the
    ///      exit gate removes the post-word choice. In `withdrawOnly` no new acquisition refreshes
    ///      `lastSelectionBlock`, so the gate self-clears within `maxCallbackDelayBlocks` and the staged
    ///      deposit's escape hatch still works, just delayed by that window.
    function cancelStagedListing(uint256 listingId) external nonReentrant {
        // A staged listing maturing inside a live honored window is part of that draw; gating the cancel
        // stops it from being toggled in/out of the selection after the VRF word is observable.
        _requireExitUnlocked();

        Listing storage listing = listings[listingId];
        if (listing.status != ListingStatus.Staged) revert ListingNotStaged();
        if (listing.depositor != msg.sender) revert NotDepositor();

        uint256 value = listing.value;
        address collection = listing.collection;
        uint256 tokenId = listing.tokenId;

        // Effects before interaction: unlink (O(1)) and mark Withdrawn so it can never later activate.
        _stagingUnlink(listingId);
        delete listingStagedAtBlock[listingId];
        listing.status = ListingStatus.Withdrawn;

        SafeTransferLib.forceSafeTransferETH(msg.sender, value);
        ERC721(collection).safeTransferFrom(address(this), msg.sender, tokenId);

        emit StagedListingCancelled(listingId, msg.sender, value);
    }

    /// @notice Permissionlessly activate matured staged listings from the head of the FIFO queue, up to
    ///         `maxCount`. Prefix-only (no per-listing selection): no one can choose WHICH matured listing
    ///         goes live, so activation can never be used to steer a known VRF word. Anyone may call it to
    ///         keep the queue short — the depositor whose listing has matured, a keeper, or a purchaser.
    function activateListings(uint256 maxCount) external nonReentrant {
        _drainStaging(maxCount);
    }

    /// @dev Move a listing — fresh (fast path) or matured out of the staging queue — into the active
    ///      selection pool: advance the FWAToken accumulator, take its fee/token checkpoints against the
    ///      CURRENT indices (ceil, so it never over-credits), assign a tree slot, add its weight and pool
    ///      totals, and run the top-spot take/seize. Emits `NFTListed` at go-live (the point its `slot`
    ///      exists), mirroring the original single-step deposit.
    function _activateListing(uint256 listingId) internal {
        Listing storage listing = listings[listingId];

        uint256 value = listing.value;
        uint256 weight = listing.weight;
        uint256 feeShare = listing.feeShare;
        uint256 sqrtValue = listingSqrtBacking[listingId];

        // Advance the FWAToken emission accumulator before this listing joins the √value denominator so
        // its checkpoint is taken against an up-to-date index (mirrors the fee accumulator).
        _advanceToken();

        // Ceil checkpoints so the listing is never credited more than its true future share — paired
        // with the saturating subtraction in `_pendingFees`/`_pendingToken`, keeps `Σ credited ≤ Σ collected`.
        listing.feeDebt = (feeShare * accFeePerEV + SCALE - 1) / SCALE;
        listingTokenDebt[listingId] = (sqrtValue * accTokenPerSqrt + SCALE - 1) / SCALE;

        uint256 slot = _allocateSlot();
        listing.slot = slot;
        slotToListing[slot] = listingId;

        _addTreeWeight(slot, weight);
        totalWeight += weight;
        weightedBackingTotal += weight * value;
        feeShareTotal += feeShare;
        sqrtBackingTotal += sqrtValue;
        activeListingCount++;

        listing.status = ListingStatus.Active;

        // Take a vacant top with no threshold (so the pool always has a top listing once non-empty and
        // the topListingShare never strands); otherwise auto-seize when this listing clears the standing
        // top by `topThresholdBps`, settling the outgoing holder's pot. Same bar as `claimTopSpot`.
        uint256 currentTop = topListingId;
        if (currentTop == 0) {
            _setTop(listingId);
        } else if (currentTop != listingId && _beatsTop(value, currentTop)) {
            _vacateTop();
            _setTop(listingId);
        }

        emit NFTListed(listingId, slot, listing.depositor, listing.collection, listing.tokenId, weight, value);
    }

    /// @dev Activate matured staged listings from the head of the FIFO, up to `maxCount` and while a gas
    ///      reserve remains. Maturity is BLOCK-BASED ONLY (`block.number >= stagedAt + activationDelayBlocks`).
    ///      The `pendingAcquisitionCount == 0` fast path is deliberately NOT a maturity condition here: in
    ///      the VRF callback (which decrements the count, possibly to 0, before draining) that shortcut
    ///      would activate a still-immature, possibly word-informed listing and re-open steering. Returns
    ///      `false` if a block-matured entry remains undrained (bound or gas exhausted) — the callback
    ///      turns that into a backlog refund so selection is always against a fully-swept matured prefix.
    function _drainStaging(uint256 maxCount) internal returns (bool fullyDrained) {
        uint256 delay = activationDelayBlocks;
        uint256 drained = 0;
        while (true) {
            uint256 head = stagingHead;
            if (head == 0) return true; // queue empty
            // FIFO: entries are enqueued in block order, so if the head is not matured, none behind it are.
            if (block.number < listingStagedAtBlock[head] + delay) return true;
            if (drained >= maxCount) return false; // a matured entry remains, but we hit the count ceiling
            if (gasleft() < STAGING_DRAIN_GAS_RESERVE) return false; // ...or the gas reserve

            _stagingUnlink(head);
            delete listingStagedAtBlock[head];
            _activateListing(head);
            unchecked {
                drained++;
            }
        }
    }

    /// @dev Push a listing onto the tail of the staging FIFO (doubly-linked).
    function _stagingPush(uint256 listingId) internal {
        uint256 tail = stagingTail;
        stagingPrev[listingId] = tail;
        stagingNext[listingId] = 0;
        if (tail == 0) {
            stagingHead = listingId;
        } else {
            stagingNext[tail] = listingId;
        }
        stagingTail = listingId;
        unchecked {
            ++stagedCount;
        }
    }

    /// @dev Unlink a listing from the staging FIFO in O(1) (used by activation and cancellation), so a
    ///      cancelled entry leaves no tombstone for the callback drain to scan.
    function _stagingUnlink(uint256 listingId) internal {
        uint256 prev = stagingPrev[listingId];
        uint256 next = stagingNext[listingId];
        if (prev == 0) {
            stagingHead = next;
        } else {
            stagingNext[prev] = next;
        }
        if (next == 0) {
            stagingTail = prev;
        } else {
            stagingPrev[next] = prev;
        }
        delete stagingPrev[listingId];
        delete stagingNext[listingId];
        unchecked {
            --stagedCount;
        }
    }

    /*//////////////////////////////////////////////////////////////
                          WITHDRAW ACTIVE LISTING
    //////////////////////////////////////////////////////////////*/

    /// @dev The exit gate. Withdrawing an active listing or re-pricing one changes `totalWeight` and the
    ///      tree, so it can steer a live acquisition. It is blocked whenever an HONORABLE (still-payable)
    ///      VRF word could exist: an acquisition is pending AND we are within `maxCallbackDelayBlocks` of
    ///      the most recent request. Every pending request has `requestBlock <= lastSelectionBlock`, so
    ///      once `block.number > lastSelectionBlock + maxCallbackDelayBlocks` all of them are already
    ///      refund-only (the late-callback refund) and an exit can no longer affect any honored
    ///      selection — the gate reopens without waiting for callbacks to land. Applies even in
    ///      `withdrawOnly`: that mode halts new acquisitions, so nothing refreshes `lastSelectionBlock`
    ///      and the gate self-clears within `maxCallbackDelayBlocks` (staged deposits meanwhile always
    ///      have the instant `cancelStagedListing` exit).
    function _requireExitUnlocked() internal view {
        if (pendingAcquisitionCount != 0 && block.number <= lastSelectionBlock + maxCallbackDelayBlocks) {
            revert WithdrawLocked();
        }
    }

    /// @notice Withdraw an active listing you deposited: returns the NFT, its backing ETH, and
    ///         settles any acquisition-fee share it accrued into your withdrawable earnings.
    /// @dev Load `listingId` and require it Active and deposited by `msg.sender`. Shared guard
    ///      prologue of every depositor-facing action on a live listing.
    function _activeOwned(uint256 listingId) internal view returns (Listing storage listing) {
        listing = listings[listingId];
        if (listing.status != ListingStatus.Active) revert ListingNotActive();
        if (listing.depositor != msg.sender) revert NotDepositor();
    }

    function withdrawListing(uint256 listingId) external nonReentrant {
        // Exit gate: a withdrawal removes weight from the tree, which could steer a live acquisition, so
        // it is blocked while an honorable VRF word could still exist (see `_requireExitUnlocked`).
        _requireExitUnlocked();

        Listing storage listing = _activeOwned(listingId);

        uint256 value = listing.value;
        address collection = listing.collection;
        uint256 tokenId = listing.tokenId;

        /*
            Effects before interaction. Settle the listing's accrued fees to the depositor's
            credit, then remove its weight/EV from the pool and free its slot.
        */
        _settleAndRemove(listingId);

        // If this listing held the top, settle its top-listing pot to the depositor and vacate.
        // The depositor banks both their normal fee share (above) and the accrued pot.
        if (topListingId == listingId) _vacateTop();

        listing.status = ListingStatus.Withdrawn;

        SafeTransferLib.forceSafeTransferETH(msg.sender, value);
        ERC721(collection).safeTransferFrom(address(this), msg.sender, tokenId);

        emit ListingWithdrawn(listingId, msg.sender, value);
    }

    /*//////////////////////////////////////////////////////////////
                          UPDATE LISTING BACKING
    //////////////////////////////////////////////////////////////*/

    /// @notice Change the backing ETH on one of your active listings, which also re-prices its acquisition
    ///         selection weight (`weight = NUM / value`) and fee share (`√value`). Send the shortfall as
    ///         `msg.value` to increase; any overpayment and any freed backing on a decrease are
    ///         refunded in the same call.
    /// @dev A value change alters the selection weight and pool value a pending purchaser paid against —
    ///      exactly like a withdrawal — so it respects the same exit gate (`_requireExitUnlocked`), in
    ///      BOTH directions (an increase steers just as a decrease does). Increases add capital, so they
    ///      are additionally halted in `withdrawOnly`; decreases return capital and are allowed once the
    ///      gate clears. Accrued fees are settled at the OLD share before the share changes, then the fee
    ///      checkpoint is reset against the new share, so the dividend accounting stays exact.
    /// @param listingId The active listing to re-price.
    /// @param newBacking The new backing ETH for the listing.
    function updateBacking(uint256 listingId, uint256 newBacking) external payable nonReentrant {
        Listing storage listing = _activeOwned(listingId);

        if (newBacking < minBacking) revert BelowMinBacking();
        if (newBacking == 0) revert ZeroBacking();

        uint256 oldBacking = listing.value;
        // Increases add capital (deposit-like): halted in emergency withdraw-only mode.
        if (newBacking > oldBacking && withdrawOnly) revert WithdrawOnlyActive();
        // Exit gate: a re-price in EITHER direction moves this listing's weight and the pool value a
        // pending purchaser paid against, so — like a withdrawal — it is blocked while an honorable VRF
        // word could still exist.
        _requireExitUnlocked();

        uint256 newWeight = INVERSE_WEIGHT_NUMERATOR / newBacking;
        if (newWeight == 0) revert BackingTooHigh();

        // Net ETH the depositor must cover is `newBacking - oldBacking`; everything else returns.
        // refund = msg.value - (newBacking - oldBacking), kept non-negative by the check below.
        if (msg.value + oldBacking < newBacking) revert InsufficientPayment();
        uint256 refund = msg.value + oldBacking - newBacking;

        // Settle accrued fees at the OLD share before it changes, so the dividend math is exact;
        // mirrors `_settleAndRemove`. The depositor withdraws the credit via `withdrawEarnings`.
        uint256 pending = _pendingFees(listing);
        if (pending != 0) {
            feeCredit[msg.sender] += pending;
            emit EarningsAccrued(msg.sender, listingId, pending);
        }

        // Settle accrued FWAToken emission at the OLD √value before the share changes, same discipline.
        _advanceToken();
        uint256 pendingToken = _pendingToken(listingId);
        if (pendingToken != 0) {
            tokenCredit[msg.sender] += pendingToken;
            emit DepositorTokensAccrued(msg.sender, listingId, pendingToken);
        }
        uint256 newSqrtValue = FixedPointMathLib.sqrt(newBacking);
        sqrtBackingTotal = sqrtBackingTotal - listingSqrtBacking[listingId] + newSqrtValue;
        listingSqrtBacking[listingId] = newSqrtValue;
        listingTokenDebt[listingId] = (newSqrtValue * accTokenPerSqrt + SCALE - 1) / SCALE;

        // Re-weight the tree and pool totals by the deltas (exact: we use the stored old fields).
        uint256 oldWeight = listing.weight;
        uint256 slot = listing.slot;
        if (newWeight > oldWeight) {
            _addTreeWeight(slot, newWeight - oldWeight);
        } else if (newWeight < oldWeight) {
            _removeTreeWeight(slot, oldWeight - newWeight);
        }
        totalWeight = totalWeight - oldWeight + newWeight;
        weightedBackingTotal = weightedBackingTotal - oldWeight * oldBacking + newWeight * newBacking;

        // Equal weighting: a listing's share is a flat 1 regardless of value, so a re-price leaves the
        // share (and `feeShareTotal`) unchanged. Kept in delta form to stay robust if the share
        // basis ever changes again. (Top bookkeeping for the re-price runs after the writes below.)
        uint256 newFeeShare = 1;
        feeShareTotal = feeShareTotal - listing.feeShare + newFeeShare;

        // Write the new fields and re-checkpoint the fee debt against the new share (ceil, as in
        // `listNFT`, so the listing is never credited more than its true future share).
        listing.value = newBacking;
        listing.weight = newWeight;
        listing.feeShare = newFeeShare;
        listing.feeDebt = (newFeeShare * accFeePerEV + SCALE - 1) / SCALE;

        // Top bookkeeping on a re-price:
        //  - This listing already holds the top: a strict decrease forfeits it (vacate, settling the
        //    pot back to the holder) — reducing your committed backing gives up the title, mirroring
        //    a withdraw. A raise (or no change) keeps the top and its in-progress pot intact.
        //  - Someone else holds it: a raise clearing the bar by `topThresholdBps` auto-seizes it,
        //    settling the outgoing holder's pot — mirroring `listNFT`.
        //  - Vacant top: left for deposits / `claimTopSpot` to fill.
        uint256 currentTop = topListingId;
        if (currentTop == listingId) {
            if (newBacking < oldBacking) _vacateTop();
        } else if (currentTop != 0 && _beatsTop(newBacking, currentTop)) {
            _vacateTop();
            _setTop(listingId);
        }

        emit BackingUpdated(listingId, msg.sender, oldBacking, newBacking, newWeight);

        if (refund != 0) SafeTransferLib.forceSafeTransferETH(msg.sender, refund);
    }

    /*//////////////////////////////////////////////////////////////
                            CLAIM THE TOP
    //////////////////////////////////////////////////////////////*/

    /// @notice Claim the top-listing top for one of your active listings. If the top is vacant the
    ///         first active recipient takes it with no threshold; otherwise your listing's backing must be
    ///         at least the current top's value × (1 + `topThresholdBps`/BPS). On a takeover the
    ///         outgoing holder's accrued pot settles to their `feeCredit` and the pot resets for you.
    /// @dev This is how an already-active larger listing — or one that raised its value via
    ///      `updateBacking` — seizes the top. Effects-only (credits `feeCredit`, no ETH transfer),
    ///      but kept `nonReentrant` for consistency with the other state-changing externals.
    /// @param listingId The active listing of yours to top.
    function claimTopSpot(uint256 listingId) external nonReentrant {
        Listing storage listing = _activeOwned(listingId);

        uint256 currentId = topListingId;

        // Already holding the top: no-op. This guard is load-bearing — without it the vacate below
        // would settle (and zero) this listing's own in-progress pot and then re-top it, wiping the
        // holder's accrued topListingShare.
        if (currentId == listingId) return;

        if (currentId != 0) {
            if (!_beatsTop(listing.value, currentId)) revert TopNotBeaten();
            _vacateTop(); // settle the outgoing holder's pot, clear the top
        }

        _setTop(listingId);
    }

    /*//////////////////////////////////////////////////////////////
                             REQUEST A ACQUISITION
    //////////////////////////////////////////////////////////////*/

    /// @notice The VRF service fee, in wei, a purchaser pays per acquisition. Under the subscription
    ///         model the coordinator bills the owner's subscription for the fulfillment gas; this fee
    ///         recoups that (and self-funds the sub via `vrfReserve` → `topUpSubscription`). Priced on the
    ///         EXPECTED fulfillment gas (`vrfServiceGasEstimate`, ~700k) rather than the full
    ///         `callbackGasLimit`, plus a margin covering the coordinator's native premium + flat fee, so
    ///         it is cheaper than the old direct-funding price (which billed the whole limit) while still
    ///         over-collecting vs the actual per-request charge.
    /// @dev Relies on `tx.gasprice`, so an off-chain caller should query this via an `eth_call` that sets
    ///      the gas price it intends to use for the real request.
    function vrfServiceFee() public view returns (uint256) {
        return vrfServiceGasEstimate * tx.gasprice * (BPS + vrfServiceMarginBps) / BPS + vrfServiceFlatWei;
    }

    /// @notice The expected-value-based fee an acquisition costs the depositor pool right now. With
    ///         inverse selection weight the EV is the harmonic mean of the pool's values, so a pool of
    ///         richer listings prices cheaper — you're far more likely to acquisition a low-value listing.
    /// @return acquisitionFee The pool fee, `EV · (1 + surcharge)`, shared among depositors.
    function acquisitionFee() public view returns (uint256) {
        if (totalWeight == 0) return 0;
        uint256 ev = weightedBackingTotal / totalWeight;
        return ev * (BPS + surchargeBps) / BPS;
    }

    /// @notice Quote the full native cost of an acquisition: the depositor pool fee plus the VRF service fee.
    /// @return fee The depositor pool fee.
    /// @return vrf The VRF service fee (recoups the subscription's fulfillment gas).
    /// @return total `fee + vrf`, the minimum `msg.value` for `acquire`.
    function quoteAcquisitionPrice() external view returns (uint256 fee, uint256 vrf, uint256 total) {
        fee = acquisitionFee();
        vrf = vrfServiceFee();
        total = fee + vrf;
    }

    /// @notice Pay for and request a VRF acquisition against the current listing pool. Send at least
    ///         `quoteAcquisitionPrice().total`; any excess is refunded. Acquisitions are fully concurrent —
    ///         multiple may be in flight at once — and each opens a withdrawal-lock window so
    ///         the pool can't be drained before its callback lands.
    /// @dev The acquisition fee is escrowed in the acquisition, not distributed yet: it is distributed to
    ///      depositors (by EV contribution against the pool at fulfillment) only when the acquisition
    ///      settles, or refunded to the purchaser if the acquisition is cancelled or lands on an empty
    ///      pool. The VRF fee is paid through to the wrapper out of `msg.value`, so an acquisition
    ///      never dips into escrowed backing or fees.
    /// @param maxAcquisitionFee Slippage guard: revert if the pool fee exceeds this. `0` disables
    ///        the check. Protects the purchaser from a deposit front-running the request and
    ///        raising the price under them.
    /// @param minWeightedValue Slippage guard: revert if `weightedBackingTotal` is below this.
    ///        `0` disables the check. Protects the purchaser from a withdrawal front-running the
    ///        request and pulling listing value out of the pool they paid to acquisition against.
    function acquire(uint256 maxAcquisitionFee, uint256 minWeightedValue)
        external
        payable
        nonReentrant
        returns (uint256 requestId)
    {
        // Activate any matured staged listings first so this acquisition is priced against the
        // up-to-date pool and the callback's force-drain is normally a no-op.
        _drainStaging(maxActivationsPerCallback);

        uint256 fee = _validateAcquisition(maxAcquisitionFee, minWeightedValue);

        uint256 vrf = vrfServiceFee();
        uint256 cost = fee + vrf;
        if (msg.value < cost) revert InsufficientPayment();

        // Arm the exit gate (via `lastSelectionBlock`) and record the live word. Acquisitions are
        // otherwise fully concurrent — `pendingAcquisitionCount` tracks how many words are outstanding.
        lastSelectionBlock = block.number;
        pendingAcquisitionCount += 1;

        // Escrow the VRF service fee into the reserve that refills the subscription.
        vrfReserve += vrf;
        emit VrfServiceFeePaid(msg.sender, vrf);

        requestId = _openAcquisition(fee);

        _maybeAutoTopUp();

        // Refund any overpayment above the pool fee + VRF service fee.
        _refund(msg.value - cost);
    }

    /// @notice Acquisition `count` times in one call: fires `count` independent VRF requests (one callback
    ///         each), every one priced, escrowed, settled and slippage-checked exactly like a single
    ///         `acquire`. You pay `count * (acquisitionFee + vrfFee)`; overpayment is refunded. The pool
    ///         is static during this request, so the slippage guards are checked once for all `count`;
    ///         each acquisition re-checks drift at its own callback. Note: only the first acquisition of a batch
    ///         earns the cold-gap FWAToken surcharge slice — the rest are "hot" (gap 0), so batching can't farm
    ///         that bonus.
    function acquireBatch(uint256 count, uint256 maxAcquisitionFee, uint256 minWeightedValue)
        external
        payable
        nonReentrant
        returns (uint256[] memory requestIds)
    {
        if (count == 0 || count > maxAcquisitionsPerTx) revert InvalidAcquisitionCount();

        // Activate matured staged listings first (generously, proportional to the batch size) so the
        // batch is priced against the up-to-date pool.
        _drainStaging(count * maxActivationsPerCallback);

        uint256 fee = _validateAcquisition(maxAcquisitionFee, minWeightedValue);

        uint256 vrf = vrfServiceFee();
        uint256 cost = count * (fee + vrf);
        if (msg.value < cost) revert InsufficientPayment();

        lastSelectionBlock = block.number;
        pendingAcquisitionCount += count;

        uint256 vrfTotal = count * vrf;
        vrfReserve += vrfTotal;
        emit VrfServiceFeePaid(msg.sender, vrfTotal);

        requestIds = new uint256[](count);
        for (uint256 i = 0; i < count; i++) {
            requestIds[i] = _openAcquisition(fee);
        }

        _maybeAutoTopUp();

        _refund(msg.value - cost);
    }

    /// @dev Shared acquisition precondition + slippage checks. Returns the current `acquisitionFee()`. Reverts if
    ///      acquisitions are disabled, the pool is empty, the pool value drifted below `minWeightedValue`, or
    ///      the fee exceeds `maxAcquisitionFee`.
    function _validateAcquisition(uint256 maxAcquisitionFee, uint256 minWeightedValue) internal view returns (uint256 fee) {
        if (withdrawOnly) revert WithdrawOnlyActive();
        if (!acquisitionsEnabled) revert AcquisitionsNotEnabled(); // still in the loading phase
        if (totalWeight == 0) revert NoActiveListings();

        // Slippage guards: assert the pool the purchaser saw hasn't shifted under them before
        // this request is mined.
        if (minWeightedValue != 0 && weightedBackingTotal < minWeightedValue) revert PoolValueTooLow();

        fee = acquisitionFee();
        if (maxAcquisitionFee != 0 && fee > maxAcquisitionFee) revert AcquisitionFeeTooHigh();
    }

    /// @dev Open one VRF-backed acquisition escrowing `fee`: carve the cold-gap FWAToken surcharge slice, request
    ///      randomness, and record the pending acquisition. Used by both the single and batch entrypoints.
    function _openAcquisition(uint256 fee) internal returns (uint256 requestId) {
        // Dynamic surcharge split: carve the cold-gap-weighted slice of the EDGE (fee − EV) that, on a
        // successful acquisition, will buy FWAToken for this purchaser instead of going to depositors. Locked in
        // now from the gap since the previous acquisition, so the purchaser knows what they're getting; the
        // ETH stays inside the escrowed fee and is only re-routed at settlement. Dormant until FWAToken
        // is wired up — otherwise the diverted slice could never be claimed (it would strand ETH),
        // and the base game keeps its original full-surcharge distribution. In a batch only the first
        // acquisition sees a non-zero gap; the rest are "hot" (gap 0 -> 0% to FWAToken), so batching can't farm
        // the cold-gap bonus.
        uint256 surchargeSlice = 0;
        if (token != address(0)) {
            // A forced split (>= 0) pins the surcharge fraction; otherwise use the dynamic cold-gap curve.
            int256 forced = forcedTokenShareBps;
            uint256 tokenShareBps =
                forced >= 0 ? uint256(forced) : _tokenShareBps(lastAcquisitionTs == 0 ? coldGap : block.timestamp - lastAcquisitionTs);
            uint256 ev = fee * BPS / (BPS + surchargeBps);
            surchargeSlice = (fee - ev) * tokenShareBps / BPS;
            lastAcquisitionTs = block.timestamp;
        }

        // Escrow the acquisition fee (do NOT distribute yet): it is distributed to depositors only
        // when the acquisition settles, or refunded to the purchaser if the acquisition is cancelled.
        // Request randomness against the subscription; the coordinator bills the subscription (not this
        // call) for the eventual fulfillment gas. Native payment is selected via extraArgs. Reverts here
        // if the subscription can't cover the request (fail-closed) — see `topUpSubscription`.
        requestId = s_vrfCoordinator.requestRandomWords(
            VRFV2PlusClient.RandomWordsRequest({
                keyHash: vrfKeyHash,
                subId: vrfSubId,
                requestConfirmations: requestConfirmations,
                callbackGasLimit: callbackGasLimit,
                numWords: NUM_WORDS,
                extraArgs: VRFV2PlusClient._argsToBytes(VRFV2PlusClient.ExtraArgsV1({nativePayment: true}))
            })
        );

        acquisitions[requestId] = Acquisition({
            purchaser: msg.sender,
            requestBlock: block.number,
            priceEscrowed: fee,
            listingId: 0,
            status: AcquisitionStatus.Pending
        });
        acquisitionTokenSlice[requestId] = surchargeSlice;

        emit AcquisitionRequested(requestId, msg.sender, fee, totalWeight);
    }

    /// @dev Refund overpayment above the total acquisition cost, if any.
    function _refund(uint256 amount) internal {
        if (amount != 0) SafeTransferLib.forceSafeTransferETH(msg.sender, amount);
    }

    /*//////////////////////////////////////////////////////////////
                        VRF SUBSCRIPTION FUNDING
    //////////////////////////////////////////////////////////////*/

    /// @notice Push the accumulated VRF service-fee reserve into the subscription's native balance.
    ///         Permissionless — the funds only ever go to the configured subscription, so anyone may
    ///         trigger the top-up (a keeper, the owner, or a purchaser). This is the self-funding loop:
    ///         purchasers pay `vrfServiceFee` → `vrfReserve` → here → the sub that pays fulfillment gas.
    /// @return amount The wei forwarded to the subscription.
    function topUpSubscription() external nonReentrant returns (uint256 amount) {
        amount = vrfReserve;
        if (amount == 0) revert NoVrfReserve();
        _fundSubscription(amount);
    }

    /// @dev Auto-forward the reserve into the sub once it crosses the owner-set threshold, so the sub
    ///      self-funds inside `acquire`/`acquireBatch` without a separate keeper call. Disabled when
    ///      `vrfAutoTopUpThreshold == 0`.
    function _maybeAutoTopUp() internal {
        uint256 threshold = vrfAutoTopUpThreshold;
        if (threshold != 0 && vrfReserve >= threshold) _fundSubscription(vrfReserve);
    }

    /// @dev Move `amount` wei of reserve into the subscription. Effects before interaction; the
    ///      coordinator's `fundSubscriptionWithNative` just credits the sub balance (no callback here).
    function _fundSubscription(uint256 amount) internal {
        vrfReserve -= amount;
        s_vrfCoordinator.fundSubscriptionWithNative{value: amount}(vrfSubId);
        emit SubscriptionFunded(vrfSubId, amount);
    }

    /// @notice The subscription's current native balance, for off-chain monitoring / low-balance alerts.
    function subscriptionNativeBalance() external view returns (uint96 nativeBalance) {
        (, nativeBalance,,,) = s_vrfCoordinator.getSubscription(vrfSubId);
    }

    /*//////////////////////////////////////////////////////////////
                           CHAINLINK CALLBACK
    //////////////////////////////////////////////////////////////*/

    /// @notice VRF v2.5 fulfillment entrypoint. The coordinator is the ONLY authorized caller — this is
    ///         the hand-rolled equivalent of the Chainlink base's `rawFulfillRandomWords` (we don't
    ///         inherit the base; see the contract header). Dispatches to the internal selection logic.
    function rawFulfillRandomWords(uint256 requestId, uint256[] calldata randomWords) external {
        if (msg.sender != address(s_vrfCoordinator)) revert OnlyCoordinator();
        fulfillRandomWords(requestId, randomWords);
    }

    /// @dev Selects a listing by weight, settles its accrued fees, removes it from the active pool, and
    ///      parks it for the purchaser's NFT-or-ETH choice. No ERC721 or ETH transfer happens here.
    /// @dev Mark an acquisition Refunded and send its escrowed fee back to the purchaser
    ///      (non-reverting so a hostile purchaser contract can't brick the callback). Shared
    ///      tail of the callback's refund paths; each caller emits its own event.
    function _refundAcquisition(Acquisition storage acquisition) internal returns (uint256 refund) {
        refund = acquisition.priceEscrowed;
        acquisition.status = AcquisitionStatus.Refunded;
        if (refund != 0) SafeTransferLib.forceSafeTransferETH(acquisition.purchaser, refund);
    }

    function fulfillRandomWords(uint256 requestId, uint256[] calldata randomWords) internal {
        Acquisition storage acquisition = acquisitions[requestId];

        if (acquisition.status != AcquisitionStatus.Pending) revert UnknownRequest();

        // This callback resolves one live word: decrement the outstanding count exactly once. Guarded so
        // a callback can never revert on underflow (that would strand the request as Pending).
        if (pendingAcquisitionCount != 0) pendingAcquisitionCount -= 1;

        /*
            Late-callback refund. A word for request `r` cannot exist before `r + requestConfirmations`,
            so any word-informed deposit matures strictly after `r + maxCallbackDelayBlocks`. Refunding
            every callback that lands past that horizon guarantees no honored callback can observe a
            word-informed pool change — and a lingering (reorg-delayed or mempool-stuck) callback simply
            refunds instead of steering. Cheapest path, run BEFORE any drain so a late callback can never
            run out of gas. Non-reverting send so a hostile purchaser contract can't brick the callback.
        */
        if (block.number > acquisition.requestBlock + maxCallbackDelayBlocks) {
            uint256 refundLate = _refundAcquisition(acquisition);
            emit AcquisitionRefundedLate(
                requestId, acquisition.purchaser, refundLate, acquisition.requestBlock, block.number
            );
            return;
        }

        /*
            Force-drain the staging queue: activate every BLOCK-MATURED staged listing (FIFO, bounded by
            `maxActivationsPerCallback` and a gas reserve) BEFORE selecting. This makes the selection pool
            a pure function of pre-word state — any listing an attacker could reach by front-running the
            callback with `activateListings` has already been activated here, so that front-run is a
            no-op. `_activateListing` performs no external calls, so this cannot reenter. If a matured
            entry still remains after the bound/gas cap, refund rather than select against a half-swept
            pool (only reachable under deliberate queue stuffing).
        */
        if (!_drainStaging(maxActivationsPerCallback)) {
            uint256 refundBacklog = _refundAcquisition(acquisition);
            emit AcquisitionRefundedBacklog(requestId, acquisition.purchaser, refundBacklog);
            return;
        }

        /*
            Empty pool: every listing was allocated or withdrawn before this callback landed, so no
            listing can be selected. Refund the purchaser's escrowed acquisition fee instead of reverting,
            so the acquisition resolves cleanly. Effects before the interaction; the refund uses a
            non-reverting send so a hostile purchaser contract can't brick the callback.
        */
        if (totalWeight == 0) {
            uint256 refund = _refundAcquisition(acquisition);
            emit AcquisitionRefundedNoListing(requestId, acquisition.purchaser, refund);
            return;
        }

        /*
            Acquisition-time slippage guard: re-price the acquisition against the current pool. Acquisitions are fully
            concurrent, so an earlier callback can remove a listing and shift the price before this
            one lands. If the live fee has drifted past tolerance from what was escrowed, refund
            rather than pay out a stale, mispriced acquisition (defeats the thin-pool concurrent-drain
            exploit). Effects before the interaction; the refund uses a non-reverting send so a
            hostile purchaser contract can't brick the callback. The would-be listing stays in the pool.
        */
        {
            uint256 liveFee = acquisitionFee();
            uint256 escrowed = acquisition.priceEscrowed;
            uint256 tolerance = escrowed * selectionSlippageBps / BPS;
            if (liveFee > escrowed + tolerance || liveFee + tolerance < escrowed) {
                _refundAcquisition(acquisition);
                emit AcquisitionRefundedSlippage(requestId, acquisition.purchaser, escrowed, escrowed, liveFee);
                return;
            }
        }

        /*
            Selection resolves against the LIVE pool weight, so an acquisition always lands on a real
            active listing regardless of concurrent acquisitions, deposits, or post-window withdrawals.
            Finds the slot whose cumulative weight range contains target in TREE_DEPTH descents.
        */
        uint256 target = randomWords[0] % totalWeight;

        uint256 slot = _selectSlot(target);
        uint256 listingId = slotToListing[slot];

        if (listingId == 0) revert InvalidTreeResult();

        Listing storage listing = listings[listingId];

        if (listing.status != ListingStatus.Active) revert InvalidTreeResult();

        // Mechanism 1 (pull-credit): re-route the surcharge slice locked at request time to the purchaser's
        // FWAToken-buy allowance. PURE ACCOUNTING — no swap here — so the gas-bounded callback can never
        // revert; the purchaser pulls the swap later via `claimAccruedTokens`. The ETH simply stays in the
        // contract as a purchaser liability instead of being distributed.
        uint256 acquisitionFeePaid = acquisition.priceEscrowed;
        uint256 slice = acquisitionTokenSlice[requestId];
        if (slice != 0) {
            tokenBuyAllowance[acquisition.purchaser] += slice;
            tokenBuyAllowanceTotal += slice;
            emit AcquisitionTokenAccrued(acquisition.purchaser, slice, 0);
        }

        // Mechanism 3: credit this successful acquisition to the purchaser's tally for the day's purchaser pot.
        // Refunded/cancelled acquisitions never reach here, so they never earn. Acquisitions past the emission
        // window still tally so they can claim buyback-funded pots (`purchaserEpochPot`).
        // Tally to the FULFILLMENT epoch (always the current, still-open day) — never the request
        // epoch — so an async VRF callback that lands after the request-day closed cannot grow a
        // settled epoch's divisor (over-distributing) or revive a swept zero-acquisition epoch.
        uint64 e = _currentEpoch();
        acquisitionsInEpoch[e] += 1;
        userAcquisitionsInEpoch[e][acquisition.purchaser] += 1;

        // Skim the owner's protocol cut from the DEPOSITOR portion (post-slice), then route the rest
        // BEFORE removing the allocated listing, so the listing being allocated shares in the acquisition it bore selection weight for
        // (settled into its depositor's credit as it leaves the pool). The purchaser paid the same
        // fee either way.
        uint256 distributable = acquisitionFeePaid - slice;
        uint256 ownerCut = distributable * ownerAcquisitionFeeBps / BPS;
        _accrueOwnerFee(ownerCut);

        distributable -= ownerCut;

        // Cache whether the allocated listing is the top BEFORE any removal, so the ordering below is
        // robust even if `_settleAndRemove` ever changes.
        bool allocatedWasTop = topListingId == listingId;

        // Carve the top-listing topListingShare off the top and add it to the live pot (even when the top is
        // the listing being allocated — it earns this acquisition's topListingShare before being settled out). The rest is
        // split equally across active listings. With no top the topListingShare folds back into that split.
        if (topListingId != 0) {
            uint256 topListingShare = distributable * topListingShareBps / BPS;
            topListingPot += topListingShare;
            emit TopListingFunded(topListingId, topListingShare, topListingPot);
            _distribute(distributable - topListingShare);
        } else {
            _distribute(distributable);
        }

        // Settle the allocated listing's equal fee share to its depositor, then remove it from the
        // active pool (weight, EV, slot). Backing ETH stays escrowed for the claim choice.
        _settleAndRemove(listingId);

        // If the listing just allocated held the top, settle the full pot (incl. this acquisition's topListingShare) to
        // its depositor and vacate. A fresh top is taken on the next deposit / claimTopSpot.
        if (allocatedWasTop) _vacateTop();

        listing.purchaser = acquisition.purchaser;
        listing.allocatedAt = uint64(block.timestamp);
        listing.status = ListingStatus.Allocated;

        acquisition.listingId = listingId;
        acquisition.status = AcquisitionStatus.Fulfilled;

        emit NFTAllocated(requestId, listingId, acquisition.purchaser, listing.depositor, listing.value, randomWords[0]);
    }

    /*//////////////////////////////////////////////////////////////
                             CANCEL A ACQUISITION
    //////////////////////////////////////////////////////////////*/

    /// @notice Cancel a pending acquisition whose VRF callback has not landed within `selectionTimeoutBlocks`
    ///         of the request, refunding the purchaser's escrowed acquisition fee. Permissionless — the
    ///         refund always goes to the purchaser, so anyone may clear a stuck acquisition. The VRF fee
    ///         is not refundable (it was paid through to Chainlink).
    /// @dev Mutually exclusive with fulfillment via the `Pending` status check: whichever of
    ///      cancel/fulfill is mined first wins; a late callback after a cancel simply reverts,
    ///      so the escrowed fee is never both refunded and distributed. A cancellable request is
    ///      always past `selectionTimeoutBlocks > maxCallbackDelayBlocks`, i.e. already refund-only, so
    ///      decrementing the count here can never open an instant exit against a still-honorable word.
    function cancelAcquisition(uint256 requestId) external nonReentrant {
        Acquisition storage acquisition = acquisitions[requestId];

        if (acquisition.status != AcquisitionStatus.Pending) revert AcquisitionNotPending();
        if (block.number < acquisition.requestBlock + selectionTimeoutBlocks) revert SelectionNotStale();

        uint256 refund = acquisition.priceEscrowed;
        address purchaser = acquisition.purchaser;

        // Effects before interaction.
        acquisition.status = AcquisitionStatus.Cancelled;
        if (pendingAcquisitionCount != 0) pendingAcquisitionCount -= 1;

        if (refund != 0) SafeTransferLib.forceSafeTransferETH(purchaser, refund);

        emit AcquisitionCancelled(requestId, purchaser, refund);
    }

    /*//////////////////////////////////////////////////////////////
                          PURCHASER RESOLUTION
    //////////////////////////////////////////////////////////////*/

    /// @dev Load `listingId` and require it Allocated with `msg.sender` as its purchaser. Shared
    ///      guard prologue of the purchaser's resolution choices.
    function _allocatedByPurchaser(uint256 listingId) internal view returns (Listing storage listing) {
        listing = listings[listingId];
        if (listing.status != ListingStatus.Allocated) revert ListingNotAllocated();
        if (listing.purchaser != msg.sender) revert NotPurchaser();
    }

    /// @dev Load `listingId` and require it Allocated, deposited by `msg.sender`, and past the
    ///      purchaser's exclusive `settlementWindow`. Shared guard prologue of the depositor's
    ///      resolution choices.
    function _allocatedByDepositorAfterWindow(uint256 listingId) internal view returns (Listing storage listing) {
        listing = listings[listingId];
        if (listing.status != ListingStatus.Allocated) revert ListingNotAllocated();
        if (listing.depositor != msg.sender) revert NotDepositor();
        if (block.timestamp < uint256(listing.allocatedAt) + settlementWindow) revert SettlementWindowNotElapsed();
    }

    /// @notice Purchaser takes the NFT. The listing's backing ETH returns to its depositor, less the
    ///         owner's protocol cut. Available the whole time the listing is allocated.
    /// @dev Purchaser-initiated, so the NFT transfer is strict: if it fails, the whole call reverts
    ///      and the purchaser can fall back to `acceptDepositorBid` rather than be committed to an
    ///      undeliverable NFT.
    function keepNFT(uint256 listingId) external nonReentrant {
        Listing storage listing = _allocatedByPurchaser(listingId);

        (address depositor, address purchaser, uint256 toDepositor) = _settleNFTToPurchaser(listingId, listing, true);
        emit NFTKept(listingId, purchaser, depositor, toDepositor);
    }

    /// @notice Purchaser takes the NFT and sells into the ETH bid: receives `settlementDiscountBps`% of the backing. The retained
    ///         remainder is routed per `retainedToProtocol`, and the NFT is purchased by
    ///         the depositor. Available the whole time the listing is allocated.
    function acceptDepositorBid(uint256 listingId) external nonReentrant {
        Listing storage listing = _allocatedByPurchaser(listingId);

        (address depositor, address purchaser, uint256 payout, uint256 retained) = _settleBackingToPurchaser(listingId, listing);
        SafeTransferLib.forceSafeTransferETH(purchaser, payout);
        emit DepositorBidAccepted(listingId, purchaser, depositor, payout, retained);
    }

    /// @notice Purchaser accepts the bid, but takes the settlementDiscount as FWAToken instead of ETH: the `settlementDiscountBps` ETH
    ///         that would have been paid out is used to BUY FWAToken from the pool and delivered to the
    ///         purchaser. The NFT returns to the depositor and the retained penalty is routed as usual —
    ///         identical to `acceptDepositorBid` except the purchaser's payout arrives as FWAToken.
    /// @param minOut Slippage guard on the FWAToken received.
    function acceptBidAsTokens(uint256 listingId, uint256 minOut) external nonReentrant returns (uint256 tokenOut) {
        if (token == address(0)) revert TokenNotConfigured();
        if (!acceptBidAsTokensEnabled) revert AcceptBidAsTokensDisabled();
        Listing storage listing = _allocatedByPurchaser(listingId);

        (address depositor, address purchaser, uint256 payout, uint256 retained) = _settleBackingToPurchaser(listingId, listing);
        tokenOut = _buyTokens(payout, minOut); // FWA holds the escrowed backing; spend the payout slice
        if (tokenOut == 0) revert NoTokenReward(); // never strand the payout on an illiquid pool
        SafeTransferLib.safeTransfer(token, purchaser, tokenOut); // FWA is a distributor
        emit DepositorBidAcceptedAsTokens(listingId, purchaser, depositor, payout, retained, tokenOut);
    }

    /// @notice Purchaser keeps the NFT economically but immediately re-lists it as a NEW listing
    ///         with themselves as depositor at price = `msg.value` (fresh backing). The old
    ///         depositor is paid exactly as in `keepNFT` (backing less the owner cut) and the NFT
    ///         never leaves custody. The new listing runs the full deposit gauntlet and the same
    ///         staging branch as `listNFT`, so it cannot be word-informed into a live selection.
    function relistNFT(uint256 listingId) external payable nonReentrant {
        Listing storage listing = _allocatedByPurchaser(listingId);

        (,, uint256 toDepositor) = _payoutBackingToDepositor(listing);
        uint256 newListingId = _createListing(listing.collection, listing.tokenId, address(this));
        emit NFTRelisted(listingId, newListingId, toDepositor);
    }

    /// @notice Once the purchaser's `settlementWindow` lapses without a choice, the depositor may resolve
    ///         the listing themselves and KEEP THE ETH: they receive the backing (less the owner
    ///         cut) and the NFT goes to the purchaser — identical economics to `keepNFT`.
    function depositorReclaimBacking(uint256 listingId) external nonReentrant {
        Listing storage listing = _allocatedByDepositorAfterWindow(listingId);

        (address depositor, address purchaser, uint256 toDepositor) = _settleNFTToPurchaser(listingId, listing, false);
        emit NFTKept(listingId, purchaser, depositor, toDepositor);
    }

    /// @notice Once the purchaser's `settlementWindow` lapses without a choice, the depositor may resolve
    ///         the listing themselves and RECLAIM THE NFT: the purchaser gets the `settlementDiscountBps`% ETH
    ///         payout (retained remainder routed per `retainedToProtocol`) and the NFT returns to
    ///         the depositor — identical economics to `acceptDepositorBid`.
    function depositorReclaimNFT(uint256 listingId) external nonReentrant {
        Listing storage listing = _allocatedByDepositorAfterWindow(listingId);

        (address depositor, address purchaser, uint256 payout, uint256 retained) = _settleBackingToPurchaser(listingId, listing);
        SafeTransferLib.forceSafeTransferETH(purchaser, payout);
        emit DepositorBidAccepted(listingId, purchaser, depositor, payout, retained);
    }

    /// @notice After `finalizeWindow` lapses with neither the purchaser nor the depositor resolving,
    ///         anyone may finalize the default: the NFT goes to the purchaser and the backing ETH
    ///         returns to the depositor (less the owner's protocol cut), so neither asset locks.
    function finalizeUnsettled(uint256 listingId) external nonReentrant {
        Listing storage listing = listings[listingId];

        if (listing.status != ListingStatus.Allocated) revert ListingNotAllocated();
        if (block.timestamp < uint256(listing.allocatedAt) + finalizeWindow) revert SettlementWindowNotElapsed();

        (address depositor, address purchaser,) = _settleNFTToPurchaser(listingId, listing, false);
        emit UnsettledFinalized(listingId, purchaser, depositor);
    }

    /// @notice Pull an NFT whose delivery failed during resolution (e.g. a pausable, reverting, or
    ///         otherwise misbehaving collection). Only the recipient the NFT was owed to may
    ///         claim it; every ETH leg already settled when the listing resolved. Reverts if the
    ///         collection is still failing — the recipient can simply retry once it recovers.
    function recoverStuckNFT(uint256 listingId) external nonReentrant {
        if (stuckNFTRecipient[listingId] != msg.sender) revert NotStuckRecipient();

        // Cleared before the transfer; if the transfer reverts, the revert restores it and the
        // recipient stays entitled to retry.
        delete stuckNFTRecipient[listingId];

        Listing storage listing = listings[listingId];
        ERC721(listing.collection).transferFrom(address(this), msg.sender, listing.tokenId);

        emit StuckNFTRecovered(listingId, msg.sender);
    }

    /// @dev NFT-to-purchaser resolution shared by `keepNFT`, `depositorReclaimBacking`, and
    ///      `finalizeUnsettled`. Marks the listing Settled, returns the backing to the depositor
    ///      less the owner's protocol cut, and sends the NFT to the purchaser. `strict` makes the NFT
    ///      transfer revert on failure (purchaser-initiated `keepNFT`, which has a `acceptDepositorBid`
    ///      fallback); otherwise it is delivered best-effort so a misbehaving NFT can neither
    ///      block the depositor's ETH return nor lock the listing. The caller emits.
    function _settleNFTToPurchaser(uint256 listingId, Listing storage listing, bool strict)
        internal
        returns (address depositor, address purchaser, uint256 toDepositor)
    {
        (depositor, purchaser, toDepositor) = _payoutBackingToDepositor(listing);

        if (strict) {
            ERC721(listing.collection).safeTransferFrom(address(this), purchaser, listing.tokenId);
        } else {
            _deliverNFT(listingId, listing.collection, purchaser, listing.tokenId);
        }
    }

    /// @dev Settlement ETH leg shared by `_settleNFTToPurchaser` and `relistNFT`: marks the listing
    ///      Settled, accrues the owner cut, and returns the backing (less that cut) to the depositor.
    ///      No NFT movement.
    function _payoutBackingToDepositor(Listing storage listing)
        internal
        returns (address depositor, address purchaser, uint256 toDepositor)
    {
        listing.status = ListingStatus.Settled;

        depositor = listing.depositor;
        purchaser = listing.purchaser;
        uint256 value = listing.value;

        // The purchaser takes no ETH on this outcome, so the owner's cut comes out of the
        // depositor's backing return. `ownerSettlementFeeBps <= BPS` keeps the amount non-negative.
        uint256 ownerCut = value * ownerSettlementFeeBps / BPS;
        toDepositor = value - ownerCut;
        _accrueOwnerFee(ownerCut);

        SafeTransferLib.forceSafeTransferETH(depositor, toDepositor);
    }

    /// @dev ETH-settlement resolution shared by `acceptDepositorBid`, `depositorReclaimNFT`, and `acceptBidAsTokens`. Marks
    ///      the listing Settled, computes the purchaser's `settlementDiscountBps` payout, routes the retained settlement
    ///      penalty per `retainedToProtocol`, and returns the NFT to the depositor best-effort. It does
    ///      NOT deliver the `payout` — the caller delivers it as ETH or as FWAToken bought from the pool, so
    ///      the purchaser can accept the bid either way. Caller emits.
    function _settleBackingToPurchaser(uint256 listingId, Listing storage listing)
        internal
        returns (address depositor, address purchaser, uint256 payout, uint256 retained)
    {
        listing.status = ListingStatus.Settled;

        depositor = listing.depositor;
        purchaser = listing.purchaser;
        uint256 value = listing.value;

        payout = value * settlementDiscountBps / BPS; // purchaser's settlement, e.g. 85%
        retained = value - payout; // the settlement penalty, e.g. 15%

        // The retained penalty is the protocol's ONLY take on a settlement — no separate owner
        // resolution cut is charged here, so the purchaser receives the full settlementDiscount. By default
        // (`retainedToProtocol`) the penalty is protocol revenue; otherwise it is shared among
        // active depositors, falling back to the protocol when no active EV remains to receive it.
        if (retained != 0) {
            if (retainedToProtocol) _accrueOwnerFee(retained);
            else _distribute(retained);
        }

        _deliverNFT(listingId, listing.collection, depositor, listing.tokenId);
    }

    /// @dev Best-effort NFT delivery for a resolved listing. On any failure — a pausable, reverting,
    ///      or non-standard collection — the NFT is recorded as claimable by `to` via
    ///      `recoverStuckNFT`, so resolution's ETH legs always settle and the listing never locks.
    function _deliverNFT(uint256 listingId, address collection, address to, uint256 tokenId) internal {
        try ERC721(collection).transferFrom(address(this), to, tokenId) {
            // delivered
        } catch {
            stuckNFTRecipient[listingId] = to;
            emit NFTDeliveryFailed(listingId, to, collection, tokenId);
        }
    }

    /*//////////////////////////////////////////////////////////////
                          WITHDRAW EARNINGS
    //////////////////////////////////////////////////////////////*/

    /// @notice Withdraw your accrued share of acquisition earnings. No delay: these are
    ///         already-collected fees credited to you.
    function withdrawEarnings() external nonReentrant returns (uint256 amount) {
        amount = feeCredit[msg.sender];
        if (amount == 0) revert NoEarnings();

        feeCredit[msg.sender] = 0;
        SafeTransferLib.forceSafeTransferETH(msg.sender, amount);

        emit EarningsWithdrawn(msg.sender, amount);
    }

    /// @notice Claim the acquisition-fee share your still-active listings have collected so far, without
    ///         withdrawing them. The listings stay in the pool and keep earning — this just sweeps
    ///         their accrued fees to you and pays out in one call.
    /// @dev Harvest pattern: for each listing, credit its pending fees, then advance its dividend
    ///      checkpoint (`feeDebt`) to the current (floored) accumulator so the same fees can
    ///      never be claimed twice. Rounding down preserves `Σ credited ≤ Σ collected`, the same
    ///      solvency guarantee `_settleAndRemove` relies on. Touches neither `weight`/`value`
    ///      nor the pool totals, so a pending purchaser's pool is unaffected (no withdraw lock).
    /// @param listingIds Active listings to harvest. Every one must be yours and still active.
    /// @return total The ETH paid out across all the harvested listings.
    function claimListingFees(uint256[] calldata listingIds) external nonReentrant returns (uint256 total) {
        for (uint256 i = 0; i < listingIds.length; i++) {
            uint256 listingId = listingIds[i];
            Listing storage listing = _activeOwned(listingId);

            uint256 pending = _pendingFees(listing);
            if (pending == 0) continue;

            listing.feeDebt = listing.feeShare * accFeePerEV / SCALE;
            total += pending;

            emit EarningsAccrued(msg.sender, listingId, pending);
        }

        if (total == 0) revert NoEarnings();
        SafeTransferLib.forceSafeTransferETH(msg.sender, total);

        emit EarningsWithdrawn(msg.sender, total);
    }

    /// @notice Push accrued protocol fees out. A configurable `protocolFeeToTokenBps` slice is sent to
    ///         the FWAToken token's buyback reserve (where its TWAP `buyback` buys & burns/redistributes);
    ///         the remainder goes to the owner payout address. Permissionless. Returns the owner slice.
    function payoutFees() external nonReentrant returns (uint256 amount) {
        uint256 accrued = accruedOwnerFees;
        if (accrued == 0) revert NoOwnerFees();
        accruedOwnerFees = 0;

        uint256 tokenPortion = token == address(0) ? 0 : accrued * protocolFeeToTokenBps / BPS;
        amount = accrued - tokenPortion;

        address to = payoutAddress;
        if (amount != 0) SafeTransferLib.forceSafeTransferETH(to, amount);
        if (tokenPortion != 0) {
            SafeTransferLib.forceSafeTransferETH(token, tokenPortion); // FWAToken buyback reserve
            emit ProtocolFeesToToken(tokenPortion);
        }
        emit FeesPaidOut(to, amount);
    }

    /// @notice Unsettled acquisition-fee share an active listing has accrued but not yet credited.
    ///         Returns 0 for listings that are no longer active (their fees are already
    ///         settled into the depositor's `feeCredit`).
    function pendingFees(uint256 listingId) external view returns (uint256) {
        Listing storage listing = listings[listingId];
        if (listing.status != ListingStatus.Active) return 0;
        return _pendingFees(listing);
    }

    /*//////////////////////////////////////////////////////////////
                          FWAToken: EMISSIONS & REWARDS
    //////////////////////////////////////////////////////////////*/

    /// @notice Fraction of the acquisition EDGE (in bps) routed to a purchaser FWAToken buy for a given cold-gap.
    ///         `gap ≤ hotGap` → 0; `gap ≥ coldGap` → BPS; linear between.
    function _tokenShareBps(uint256 gap) internal view returns (uint256) {
        uint256 hot = hotGap;
        uint256 cold = coldGap;
        if (gap <= hot) return 0;
        if (gap >= cold) return BPS;
        return BPS * (gap - hot) / (cold - hot);
    }

    /// @notice The current emission day-index (0-based). 0 before emissions start.
    function _currentEpoch() internal view returns (uint64) {
        uint256 start = emissionStart;
        if (start == 0 || block.timestamp <= start) return 0;
        return uint64((block.timestamp - start) / 1 days);
    }

    /// @dev Lazily advance the √value FWAToken accumulator to now (capped at the emission end). The clock
    ///      is PAUSED whenever `sqrtBackingTotal == 0` (empty pool): that period's emission simply
    ///      isn't distributed and stays in the bucket, keeping the accounting solvent.
    function _advanceToken() internal {
        uint256 start = emissionStart;
        if (start == 0) return;
        uint256 end = start + EMISSION_DURATION;
        uint256 nowC = block.timestamp < end ? block.timestamp : end;
        uint256 last = lastTokenAccrual;
        if (nowC <= last) return;
        uint256 sv = sqrtBackingTotal;
        if (sv != 0 && depositorRatePerSec != 0) {
            accTokenPerSqrt += depositorRatePerSec * (nowC - last) * SCALE / sv;
        }
        lastTokenAccrual = nowC;
    }

    /// @dev A listing's unsettled FWAToken emission, by its √value share. Floored/saturating like
    ///      `_pendingFees`, so the contract never over-credits the bucket.
    function _pendingToken(uint256 listingId) internal view returns (uint256) {
        uint256 acc = listingSqrtBacking[listingId] * accTokenPerSqrt / SCALE;
        uint256 debt = listingTokenDebt[listingId];
        return acc > debt ? acc - debt : 0;
    }

    /// @notice View an active listing's claimable depositor FWAToken, simulating the accumulator advance.
    function pendingDepositorTokens(uint256 listingId) external view returns (uint256) {
        Listing storage listing = listings[listingId];
        if (listing.status != ListingStatus.Active) return 0;

        uint256 acc = accTokenPerSqrt;
        uint256 start = emissionStart;
        if (start != 0) {
            uint256 end = start + EMISSION_DURATION;
            uint256 nowC = block.timestamp < end ? block.timestamp : end;
            uint256 sv = sqrtBackingTotal;
            if (nowC > lastTokenAccrual && sv != 0 && depositorRatePerSec != 0) {
                acc += depositorRatePerSec * (nowC - lastTokenAccrual) * SCALE / sv;
            }
        }
        uint256 owed = listingSqrtBacking[listingId] * acc / SCALE;
        return owed > listingTokenDebt[listingId] ? owed - listingTokenDebt[listingId] : 0;
    }

    function _tokenPoolKey() internal view returns (PoolKey memory) {
        return PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(token),
            fee: POOL_LP_FEE,
            tickSpacing: POOL_TICK_SPACING,
            hooks: IHooks(tokenHook)
        });
    }

    /// @notice Spend your own accrued surcharge ETH (Mechanism 1) buying FWAToken off the pool and receive it.
    ///         Caller claims for themselves only — so a third party can never force a bad-price
    ///         (`minOut`-griefed) swap of your allowance. The swap lives here, OUTSIDE the VRF
    ///         callback, so the callback stays gas-bounded and revert-free.
    /// @param minOut Slippage guard on the FWAToken received; `0` accepts any.
    function claimAccruedTokens(uint256 minOut) external nonReentrant returns (uint256 tokenOut) {
        if (token == address(0)) revert TokenNotConfigured();
        uint256 amount = tokenBuyAllowance[msg.sender];
        if (amount == 0) revert NoTokenReward();

        tokenBuyAllowance[msg.sender] = 0;
        tokenBuyAllowanceTotal -= amount;

        tokenOut = _buyTokens(amount, minOut);
        // Never let an empty/illiquid-pool swap (which can consume 0 ETH) strand the allowance — the
        // revert acquisitions back the two writes above, leaving the caller's allowance intact to retry.
        if (tokenOut == 0) revert NoTokenReward();
        SafeTransferLib.safeTransfer(token, msg.sender, tokenOut); // FWA is a distributor

        emit AccruedTokensClaimed(msg.sender, amount, tokenOut);
    }

    /// @dev Buy FWAToken off the pool with `ethIn` of contract ETH, landing it on THIS contract. Shared by
    ///      the purchaser-incentive and protocol-fee-buyback paths; the caller decides delivery/burn/redist.
    function _buyTokens(uint256 ethIn, uint256 minOut) internal returns (uint256 tokenOut) {
        tokenOut = abi.decode(tokenPoolManager.unlock(abi.encode(ethIn, minOut)), (uint256));
    }

    /// @dev Unlock callback for a FWAToken buy: swap ETH→FWAToken to THIS contract and return the amount. FWA
    ///      is an FWAToken distributor, so the pool→FWA take passes the token's transfer lock.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(tokenPoolManager)) revert NotPoolManager();
        (uint256 amountIn, uint256 minOut) = abi.decode(data, (uint256, uint256));

        PoolKey memory key = _tokenPoolKey();
        // Flag the buy for the hook's external-buy gate, only across the swap call itself.
        isBuying = true;
        BalanceDelta d = tokenPoolManager.swap(
            key,
            SwapParams({zeroForOne: true, amountSpecified: -int256(amountIn), sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            ""
        );
        isBuying = false;

        key.currency0.settle(tokenPoolManager, address(this), uint256(int256(-d.amount0())), false);

        uint256 amountOut = uint256(int256(d.amount1()));
        if (amountOut < minOut) revert SlippageBuy();
        if (amountOut > 0) key.currency1.take(tokenPoolManager, address(this), amountOut, false);

        return abi.encode(amountOut);
    }

    /// @notice Callback from the FWAToken token's `buyback`: route the just-received bought-back FWAToken to
    ///         depositors (by √value, Mechanism 2 accumulator) and purchasers (into the current day's
    ///         pot, Mechanism 3). FWAToken-token-only. The depositor slice falls back to burning if no
    ///         active pool exists to receive it. The FWAToken was transferred here immediately before
    ///         this call (`depositorAmt + purchaserAmt`).
    function onTokenReceived(uint256 depositorAmt, uint256 purchaserAmt) external {
        if (msg.sender != token) revert NotToken();

        if (depositorAmt != 0) {
            if (sqrtBackingTotal == 0) {
                ITokenBurnable(token).burn(depositorAmt); // no active listings to receive it -> burn instead
            } else {
                _advanceToken();
                accTokenPerSqrt += depositorAmt * SCALE / sqrtBackingTotal; // inject into Mechanism 2
                emit ProtocolTokensRedistributed(depositorAmt);
            }
        }

        if (purchaserAmt != 0) {
            uint64 epoch = _currentEpoch();
            purchaserEpochPot[epoch] += purchaserAmt; // fund the current day's purchaser pot
            emit PurchaserTokensRouted(epoch, purchaserAmt);
        }
    }

    /// @notice Harvest the FWAToken emission your still-active listings have accrued (Mechanism 2), without
    ///         withdrawing them. Mirrors `claimListingFees`.
    function claimDepositorTokens(uint256[] calldata listingIds) external nonReentrant returns (uint256 total) {
        if (token == address(0)) revert TokenNotConfigured();
        _advanceToken();

        for (uint256 i = 0; i < listingIds.length; i++) {
            uint256 listingId = listingIds[i];
            _activeOwned(listingId);

            uint256 pending = _pendingToken(listingId);
            if (pending == 0) continue;

            // Advance the checkpoint (floor) so the same emission can't be claimed twice.
            listingTokenDebt[listingId] = listingSqrtBacking[listingId] * accTokenPerSqrt / SCALE;
            total += pending;
            emit DepositorTokensAccrued(msg.sender, listingId, pending);
        }

        if (total == 0) revert NoTokenReward();
        SafeTransferLib.safeTransfer(token, msg.sender, total);
    }

    /// @notice Withdraw the depositor FWAToken settled on exits / re-prices into your `tokenCredit`.
    function withdrawTokens() external nonReentrant returns (uint256 amount) {
        amount = tokenCredit[msg.sender];
        if (amount == 0) revert NoTokenReward();
        tokenCredit[msg.sender] = 0;
        SafeTransferLib.safeTransfer(token, msg.sender, amount);
        emit TokensWithdrawn(msg.sender, amount);
    }

    /// @notice Total FWAToken in a day's purchaser pot: the fixed `purchaserDailyPot` during emission days,
    ///         plus any FWAToken routed into the day by buybacks (`purchaserEpochPot`).
    function _purchaserEpochAmount(uint256 e) internal view returns (uint256) {
        return purchaserEpochPot[e] + (e < EMISSION_DAYS ? purchaserDailyPot : 0);
    }

    /// @notice Claim your share of one or more CLOSED days' purchaser pots (Mechanism 3). Your share
    ///         of a day is `dayPot · yourSuccessfulAcquisitions / totalAcquisitions`.
    function claimEpochTokens(uint256[] calldata epochs) external nonReentrant returns (uint256 total) {
        if (token == address(0)) revert TokenNotConfigured();
        uint256 cur = _currentEpoch();

        for (uint256 i = 0; i < epochs.length; i++) {
            uint256 e = epochs[i];
            // Must be a day that has fully closed (emission days or buyback-funded days afterward).
            if (e >= cur) revert EpochNotClosed();
            // Defense in depth: a day the owner already swept as zero-acquisition can never also be claimed
            // (the fulfillment-epoch tally above makes this unreachable, but guard it regardless).
            if (purchaserEpochSwept[e]) revert AlreadyClaimed();
            if (purchaserClaimed[e][msg.sender]) revert AlreadyClaimed();

            uint256 mine = userAcquisitionsInEpoch[e][msg.sender];
            if (mine == 0) continue;

            purchaserClaimed[e][msg.sender] = true;
            uint256 amount = _purchaserEpochAmount(e) * mine / acquisitionsInEpoch[e];
            total += amount;
            emit PurchaserTokensClaimed(msg.sender, e, amount);
        }

        if (total == 0) revert NoTokenReward();
        SafeTransferLib.safeTransfer(token, msg.sender, total);
    }

    /// @notice Reclaim the purchaser pot of a CLOSED day that had ZERO acquisitions (otherwise stranded — no
    ///         one can ever claim it). Owner-only. Bounded by that day's pot (fixed `purchaserDailyPot`
    ///         plus any buyback-routed `purchaserEpochPot`), so it can never reach into depositor
    ///         emissions or owed pots.
    function sweepEmptyEpoch(uint256 epoch, address to) external onlyOwner returns (uint256 amount) {
        if (token == address(0)) revert TokenNotConfigured();
        if (to == address(0)) revert InvalidConfig();
        if (epoch >= _currentEpoch()) revert EpochNotClosed();
        if (acquisitionsInEpoch[epoch] != 0) revert EpochNotEmpty();
        if (purchaserEpochSwept[epoch]) revert AlreadyClaimed();

        purchaserEpochSwept[epoch] = true;
        amount = _purchaserEpochAmount(epoch);
        if (amount != 0) SafeTransferLib.safeTransfer(token, to, amount);
        emit EmptyEpochSwept(epoch, to, amount);
    }

    /// @notice Migration escape hatch: sweep this contract's ENTIRE FWAToken balance (emission buckets
    ///         plus any unclaimed credits/pots) so a replacement FWA can be funded without redeploying
    ///         the token or hook. Only usable in withdraw-only mode; announce a claim window first —
    ///         after the sweep, straggler token claims revert until/unless the owner re-funds this
    ///         contract. Also permanently ENDS the emission schedule (rates zeroed, unrestartable), so
    ///         a later resume of operations stays solvent: post-rescue joiners accrue no unbacked
    ///         emission, while buyback-routed rewards keep working. ETH is deliberately NOT rescuable:
    ///         listing backing, fee credits, and token-buy allowances are user-owned pull paths, and
    ///         `vrfReserve` exits via `topUpSubscription`.
    function rescueTokens(address to) external onlyOwner returns (uint256 amount) {
        if (token == address(0)) revert TokenNotConfigured();
        if (to == address(0) || !withdrawOnly) revert InvalidConfig();
        // The emission bucket leaves with this sweep, so END the schedule with it — otherwise a
        // post-rescue resume (withdrawOnly back off) would keep minting depositor-stream and daily-pot
        // promises against tokens the contract no longer holds. `setEmission` is one-shot
        // (EmissionAlreadyStarted), so the schedule cannot be restarted. Deliberately NO
        // `_advanceToken()` first: un-checkpointed accrual is dropped, not credited, since crediting
        // it would only add unbacked claims. Buyback-routed rewards remain live and backed (the
        // tokens arrive with the credit). Pre-rescue credits stay claimable only if re-funded.
        depositorRatePerSec = 0;
        purchaserDailyPot = 0;
        amount = SafeTransferLib.balanceOf(token, address(this));
        if (amount != 0) SafeTransferLib.safeTransfer(token, to, amount);
        emit TokensRescued(to, amount);
    }

    /*//////////////////////////////////////////////////////////////
                          FEE / EV ACCOUNTING
    //////////////////////////////////////////////////////////////*/

    /// @dev A listing's EV contribution (weight · value). Sums into `weightedBackingTotal`, which
    ///      drives only the acquisition price — NOT fee distribution (that uses `feeShare`, √value).
    ///      With inverse weights this is ≈ NUM for every listing.
    function _evOf(Listing storage listing) internal view returns (uint256) {
        return listing.weight * listing.value;
    }

    /// @dev Fees accrued to a listing since its last checkpoint, by its √value share. The current
    ///      (floored) value can sit just below the (ceiled) `feeDebt` when no fees have accrued,
    ///      so the subtraction saturates at zero instead of underflowing — and rounds the listing's
    ///      credit down, so the contract never over-credits.
    function _pendingFees(Listing storage listing) internal view returns (uint256) {
        uint256 acc = listing.feeShare * accFeePerEV / SCALE;
        uint256 debt = listing.feeDebt;
        return acc > debt ? acc - debt : 0;
    }

    /// @dev Accrue a protocol fee to the owner's withdrawable balance.
    function _accrueOwnerFee(uint256 amount) internal {
        if (amount == 0) return;
        accruedOwnerFees += amount;
        emit OwnerFeesAccrued(amount);
    }

    /// @dev Distribute `amount` wei to active depositors equally per listing (flat fee share). If no
    ///      active share remains to receive it, the amount accrues to protocol fees so it is
    ///      never stranded.
    function _distribute(uint256 amount) internal {
        if (feeShareTotal > 0) {
            accFeePerEV += amount * SCALE / feeShareTotal;
        } else {
            _accrueOwnerFee(amount);
        }
    }

    /// @dev Settle the current top's accrued pot into its holder's `feeCredit` and vacate the
    ///      top. Idempotent (no-op when vacant) and resets `topListingPot` to 0 in the same write
    ///      as clearing `topListingId`, so the pot — additive ETH that was already collected via the
    ///      acquisition topListingShare — can be settled at most once per tenure and is never double-paid or stranded.
    ///      Effect-only (credits `feeCredit`, no ETH transfer), so it is reentrancy-safe to call
    ///      before interactions, mirroring `_settleAndRemove`.
    function _vacateTop() internal {
        uint256 id = topListingId;
        if (id == 0) return;

        uint256 pot = topListingPot;
        topListingId = 0;
        topListingPot = 0;

        if (pot != 0) {
            address depositor = listings[id].depositor;
            feeCredit[depositor] += pot;
            emit TopListingSettled(id, depositor, pot);
        }

        emit TopListingSet(0, address(0));
    }

    /// @dev Top an active listing. The caller must have vacated any prior top first, so the pot
    ///      starts fresh at 0 for the new holder.
    function _setTop(uint256 listingId) internal {
        topListingId = listingId;
        emit TopListingSet(listingId, listings[listingId].depositor);
    }

    /// @dev True when `value` clears the standing top (`currentId`, must be non-zero) by
    ///      `topThresholdBps`. Cross-multiplied so no intermediate division rounds the bar down in
    ///      the challenger's favor; safe from overflow since value <= 1e36 (weight != 0) and the bps
    ///      factor <= 2e4, so the products stay far inside uint256.
    function _beatsTop(uint256 value, uint256 currentId) internal view returns (bool) {
        return value * BPS >= listings[currentId].value * (BPS + topThresholdBps);
    }

    /// @dev Settle a listing's accrued fees into its depositor's credit, then remove it from
    ///      the active pool (weight, EV, fee share, slot, mapping). Settlement MUST precede the
    ///      share removal so the pending amount is computed against the listing's live share.
    function _settleAndRemove(uint256 listingId) internal {
        Listing storage listing = listings[listingId];

        uint256 pending = _pendingFees(listing);
        if (pending != 0) {
            feeCredit[listing.depositor] += pending;
            emit EarningsAccrued(listing.depositor, listingId, pending);
        }

        // Settle the listing's accrued FWAToken emission (against the up-to-date √value accumulator) into
        // the depositor's withdrawable `tokenCredit`, mirroring the fee settle above.
        _advanceToken();
        uint256 pendingToken = _pendingToken(listingId);
        if (pendingToken != 0) {
            tokenCredit[listing.depositor] += pendingToken;
            emit DepositorTokensAccrued(listing.depositor, listingId, pendingToken);
        }

        uint256 slot = listing.slot;

        _removeTreeWeight(slot, listing.weight);
        totalWeight -= listing.weight;
        weightedBackingTotal -= _evOf(listing);
        feeShareTotal -= listing.feeShare;
        sqrtBackingTotal -= listingSqrtBacking[listingId];
        activeListingCount--;

        delete slotToListing[slot];
        _releaseSlot(slot);

        listing.slot = 0;
    }

    /*//////////////////////////////////////////////////////////////
                      SEGMENT TREE: ADD WEIGHT
    //////////////////////////////////////////////////////////////*/

    function _addTreeWeight(uint256 slot, uint256 amount) internal {
        uint256 node = LEAF_BASE + slot - 1;

        /*
            Update leaf, then every ancestor through the root.
        */
        while (true) {
            tree[node] += amount;

            if (node == 1) break;

            node >>= 1;
        }
    }

    /*//////////////////////////////////////////////////////////////
                     SEGMENT TREE: REMOVE WEIGHT
    //////////////////////////////////////////////////////////////*/

    function _removeTreeWeight(uint256 slot, uint256 amount) internal {
        uint256 node = LEAF_BASE + slot - 1;

        while (true) {
            tree[node] -= amount;

            if (node == 1) break;

            node >>= 1;
        }
    }

    /*//////////////////////////////////////////////////////////////
                    SEGMENT TREE: SELECT LISTING
    //////////////////////////////////////////////////////////////*/

    function _selectSlot(uint256 target) internal view returns (uint256 slot) {
        /*
            target must be in:

                0 <= target < tree[1]

            At each branch:

            - If target is inside the left subtree, descend left.
            - Otherwise subtract the left subtree's range and descend right.
        */
        uint256 node = 1;

        while (node < LEAF_BASE) {
            uint256 leftChild = node << 1;
            uint256 leftWeight = tree[leftChild];

            if (target < leftWeight) {
                node = leftChild;
            } else {
                target -= leftWeight;
                node = leftChild | 1;
            }
        }

        slot = node - LEAF_BASE + 1;
    }

    /*//////////////////////////////////////////////////////////////
                           SLOT ALLOCATION
    //////////////////////////////////////////////////////////////*/

    function _allocateSlot() internal returns (uint256 slot) {
        /*
            Reuse a previously released slot when possible.
        */
        if (freeSlotHead != 0) {
            slot = freeSlotHead;
            freeSlotHead = nextFreeSlot[slot];

            delete nextFreeSlot[slot];

            return slot;
        }

        /*
            Otherwise expand into the next unused logical slot.

            No array is expanded and no storage is preallocated.
        */
        slot = nextUnusedSlot++;

        if (slot > CAPACITY) revert ActiveListingCapacityReached();
    }

    function _releaseSlot(uint256 slot) internal {
        nextFreeSlot[slot] = freeSlotHead;
        freeSlotHead = slot;
    }

    /*//////////////////////////////////////////////////////////////
                              OWNER CONFIG
    //////////////////////////////////////////////////////////////*/

    /// @dev Revert unless `v` is a valid bps fraction (<= BPS).
    function _bpsCapped(uint256 v) internal pure returns (uint256) {
        if (v > BPS) revert InvalidConfig();
        return v;
    }

    /// @notice Set a uint-valued config knob, keyed by a `FWAConfigKeys` constant. Consolidates the
    ///         former per-knob setters into one dispatcher to keep the runtime bytecode under the
    ///         EIP-170 limit; each branch preserves its old setter's validation exactly (bounds,
    ///         window cross-invariants, narrow-type ranges). The VRF key hash is passed as
    ///         `uint256(keyHash)`. Unknown keys revert `InvalidConfig`.
    function setUint(uint256 key, uint256 value) external onlyOwner {
        if (key == FWAConfigKeys.CALLBACK_GAS_LIMIT) {
            // Floored so a full maxActivationsPerCallback drain always fits before the gasleft() reserve —
            // otherwise the AcquisitionRefundedBacklog fork (and the word-informed steering re-roll) would
            // be reachable via the gas path.
            if (value < MIN_CALLBACK_GAS_LIMIT || value > type(uint32).max) revert InvalidConfig();
            callbackGasLimit = uint32(value);
        } else if (key == FWAConfigKeys.VRF_SUB_ID) {
            vrfSubId = value;
        } else if (key == FWAConfigKeys.VRF_SERVICE_GAS_ESTIMATE) {
            if (value == 0) revert InvalidConfig();
            vrfServiceGasEstimate = value;
        } else if (key == FWAConfigKeys.VRF_SERVICE_MARGIN_BPS) {
            vrfServiceMarginBps = value; // deliberately uncapped: owner may run a larger buffer
        } else if (key == FWAConfigKeys.VRF_SERVICE_FLAT_WEI) {
            vrfServiceFlatWei = value;
        } else if (key == FWAConfigKeys.VRF_AUTO_TOPUP_THRESHOLD) {
            vrfAutoTopUpThreshold = value;
        } else if (key == FWAConfigKeys.REQUEST_CONFIRMATIONS) {
            if (value > type(uint16).max) revert InvalidConfig();
            _checkWindowInvariants(value, activationDelayBlocks, maxCallbackDelayBlocks, selectionTimeoutBlocks);
            requestConfirmations = uint16(value);
        } else if (key == FWAConfigKeys.ACTIVATION_DELAY_BLOCKS) {
            _checkWindowInvariants(requestConfirmations, value, maxCallbackDelayBlocks, selectionTimeoutBlocks);
            activationDelayBlocks = value;
        } else if (key == FWAConfigKeys.MAX_CALLBACK_DELAY_BLOCKS) {
            _checkWindowInvariants(requestConfirmations, activationDelayBlocks, value, selectionTimeoutBlocks);
            maxCallbackDelayBlocks = value;
        }
        // MAX_ACTIVATIONS_PER_CALLBACK is intentionally not settable — it has no branch, so it is immutable
        // in practice (set once at deployment). It is the cap used at BOTH the push-time staging gate and
        // the callback drain bound, so allowing it to change at runtime could desync those two and re-open
        // the word-informed select-vs-refund steering re-roll (lower it against a live backlog, or raise it
        // past what callbackGasLimit covers). setUint on its key falls through to `revert InvalidConfig()`.
        else if (key == FWAConfigKeys.SELECTION_TIMEOUT_BLOCKS) {
            _checkWindowInvariants(requestConfirmations, activationDelayBlocks, maxCallbackDelayBlocks, value);
            selectionTimeoutBlocks = value;
        } else if (key == FWAConfigKeys.MAX_ACQUISITIONS_PER_TX) {
            if (value == 0) revert InvalidConfig();
            maxAcquisitionsPerTx = value;
        } else if (key == FWAConfigKeys.SURCHARGE_BPS) {
            surchargeBps = value; // deliberately uncapped: an EV surcharge above 100% is meaningful
        } else if (key == FWAConfigKeys.SELECTION_SLIPPAGE_BPS) {
            selectionSlippageBps = _bpsCapped(value);
        } else if (key == FWAConfigKeys.TOP_LISTING_SHARE_BPS) {
            topListingShareBps = _bpsCapped(value);
        } else if (key == FWAConfigKeys.TOP_THRESHOLD_BPS) {
            topThresholdBps = _bpsCapped(value);
        } else if (key == FWAConfigKeys.SETTLEMENT_DISCOUNT_BPS) {
            if (value < MIN_SETTLEMENT_DISCOUNT_BPS || value > BPS) revert InvalidConfig();
            // Keep the purchaser's payout non-negative: the owner's cut can't exceed the discount.
            if (value < ownerSettlementFeeBps) revert InvalidConfig();
            settlementDiscountBps = value;
        } else if (key == FWAConfigKeys.OWNER_ACQUISITION_FEE_BPS) {
            ownerAcquisitionFeeBps = _bpsCapped(value);
        } else if (key == FWAConfigKeys.OWNER_SETTLEMENT_FEE_BPS) {
            if (value > settlementDiscountBps) revert InvalidConfig();
            ownerSettlementFeeBps = value;
        } else if (key == FWAConfigKeys.SETTLEMENT_WINDOW) {
            if (value > finalizeWindow) revert InvalidConfig();
            settlementWindow = value;
        } else if (key == FWAConfigKeys.FINALIZE_WINDOW) {
            if (value < settlementWindow) revert InvalidConfig();
            finalizeWindow = value;
        } else if (key == FWAConfigKeys.MIN_BACKING) {
            minBacking = value;
        } else if (key == FWAConfigKeys.PROTOCOL_FEE_TO_TOKEN_BPS) {
            protocolFeeToTokenBps = _bpsCapped(value);
        } else if (key == FWAConfigKeys.VRF_KEY_HASH) {
            vrfKeyHash = bytes32(value);
        } else if (key == FWAConfigKeys.MAX_STAGED_LISTINGS) {
            maxStagedListings = value; // 0 = unlimited
        } else {
            revert InvalidConfig();
        }
        emit ConfigSet(key, value);
    }

    /// @notice Set a bool-valued config knob, keyed by a `FWAConfigKeys` constant. The first
    ///         `ACQUISITIONS_ENABLED = true` also starts the 15-day FWAToken emission clock
    ///         (formerly `setAcquisitionsEnabled`'s side effect). Unknown keys revert `InvalidConfig`.
    function setBool(uint256 key, bool value) external onlyOwner {
        if (key == FWAConfigKeys.RETAINED_TO_PROTOCOL) {
            retainedToProtocol = value;
        } else if (key == FWAConfigKeys.ACQUISITIONS_ENABLED) {
            acquisitionsEnabled = value;
            // The 15-day FWAToken emission clock starts the first time the game opens.
            if (value && emissionStart == 0) {
                emissionStart = block.timestamp;
                lastTokenAccrual = block.timestamp;
                emit EmissionStarted(block.timestamp);
            }
        } else if (key == FWAConfigKeys.WITHDRAW_ONLY) {
            withdrawOnly = value;
        } else if (key == FWAConfigKeys.WHITELIST_ENABLED) {
            whitelistEnabled = value;
        } else if (key == FWAConfigKeys.ACCEPT_BID_AS_TOKENS_ENABLED) {
            acceptBidAsTokensEnabled = value;
        } else {
            revert InvalidConfig();
        }
        emit ConfigSet(key, value ? 1 : 0);
    }

    /// @notice Set an address-valued config knob, keyed by a `FWAConfigKeys` constant. Zero address
    ///         rejected for every key except `WHITELIST_MANAGER` (zero revokes the manager). A new
    ///         VRF coordinator's subscription must already list this contract as a consumer. Unknown
    ///         keys revert `InvalidConfig`.
    function setAddr(uint256 key, address value) external onlyOwner {
        if (key == FWAConfigKeys.WHITELIST_MANAGER) {
            whitelistManager = value; // zero allowed: revokes the manager (msg.sender is never zero)
        } else if (value == address(0)) {
            revert InvalidConfig();
        } else if (key == FWAConfigKeys.VRF_COORDINATOR) {
            // Only swap the coordinator when no requests are in flight. Otherwise the old coordinator's
            // callbacks are orphaned (they revert OnlyCoordinator), and — worse — the new coordinator
            // re-derives requestIds from a per-consumer nonce that resets on each coordinator, so if the
            // subId/keyHash are reused its first requests can COLLIDE with the still-Pending old requestIds
            // and overwrite them (stranding the old purchaser's escrow and permanently inflating
            // pendingAcquisitionCount). Requiring an empty in-flight set makes the collision unreachable.
            if (pendingAcquisitionCount != 0) revert InvalidConfig();
            s_vrfCoordinator = IVRFCoordinatorV2Plus(value);
        } else if (key == FWAConfigKeys.PAYOUT_ADDRESS) {
            payoutAddress = value;
        } else {
            revert InvalidConfig();
        }
        emit ConfigSet(key, uint256(uint160(value)));
    }

    /// @dev Cross-validate the four interacting block windows as a single tuple, so no setter can leave
    ///      the anti-steering invariant broken by only checking its own bound. Enforces, with C =
    ///      requestConfirmations, D = activationDelayBlocks, R = maxCallbackDelayBlocks, T =
    ///      selectionTimeoutBlocks:
    ///        - C >= MIN_REQUEST_CONFIRMATIONS  (the "no word before C blocks" security axiom)
    ///        - D >= 1                          (staging must actually delay)
    ///        - C <= R < C + D                  (R tolerates honest callbacks near C, yet is strictly
    ///                                           below the earliest word-informed maturity C + D)
    ///        - T > R                           (a cancellable request is always already refund-only)
    ///        - D, R, T <= MAX_WINDOW_BLOCKS    (no unreasonable spans)
    function _checkWindowInvariants(uint256 c, uint256 d, uint256 r, uint256 t) internal pure {
        if (c < MIN_REQUEST_CONFIRMATIONS) revert InvalidConfig();
        if (d == 0) revert InvalidConfig();
        if (r < c || r >= c + d) revert InvalidConfig();
        if (t <= r) revert InvalidConfig();
        if (d > MAX_WINDOW_BLOCKS || r > MAX_WINDOW_BLOCKS || t > MAX_WINDOW_BLOCKS) revert InvalidConfig();
    }

    /// @notice Add (`allowed = true`) or remove (`false`) collections from the deposit whitelist.
    ///         All entries get the same `allowed` value. Only gates NEW deposits while
    ///         `whitelistEnabled` is true; listings already in the pool are unaffected. Callable by
    ///         the owner or the owner-appointed `whitelistManager` (a curation contract, say).
    function setCollectionsWhitelisted(address[] calldata collections, bool allowed) external {
        if (msg.sender != owner() && msg.sender != whitelistManager) revert Unauthorized();
        for (uint256 i = 0; i < collections.length; i++) {
            collectionWhitelisted[collections[i]] = allowed;
            emit CollectionWhitelistSet(collections[i], allowed);
        }
    }

    /*//////////////////////////////////////////////////////////////
                            FWAToken OWNER CONFIG
    //////////////////////////////////////////////////////////////*/

    /// @notice Wire the FWAToken token, its v4 PoolManager, and pool hook. FWA must also be registered
    ///         as a distributor on the FWAToken token (done on the token side) and funded with the
    ///         emission bucket. Set before enabling acquisitions.
    function setToken(address _token, address _poolManager, address _hook) external onlyOwner {
        if (_token == address(0) || _poolManager == address(0) || _hook == address(0)) revert InvalidConfig();
        token = _token;
        tokenPoolManager = IPoolManager(_poolManager);
        tokenHook = _hook;
        emit TokenConfigured(_token, _poolManager, _hook);
    }

    /// @notice Set the emission bucket sizes: `depositorTotal` streams continuously over the 15-day
    ///         window (√value-weighted) and `purchaserTotal` is split into 15 equal daily pots. Must
    ///         be called before emissions start (the first `setBool(ACQUISITIONS_ENABLED, true)`).
    function setEmission(uint256 depositorTotal, uint256 purchaserTotal) external onlyOwner {
        if (emissionStart != 0) revert EmissionAlreadyStarted();
        depositorRatePerSec = depositorTotal / EMISSION_DURATION;
        purchaserDailyPot = purchaserTotal / EMISSION_DAYS;
        emit EmissionConfigured(depositorRatePerSec, purchaserDailyPot);
    }

    /// @notice Set the cold-gap band (seconds) for the dynamic surcharge split. `hot < cold`.
    function setColdGapBands(uint256 hot, uint256 cold) external onlyOwner {
        if (hot >= cold) revert InvalidConfig();
        hotGap = hot;
        coldGap = cold;
        emit ColdGapBandsUpdated(hot, cold);
    }

    /// @notice Pin the surcharge split to a fixed fraction, or `-1` to restore the dynamic cold-gap curve.
    ///         `0` sends all surcharge to depositors; `BPS` sends all surcharge to the purchaser's FWAToken buy.
    function setForcedTokenShareBps(int256 bps) external onlyOwner {
        if (bps < -1 || bps > int256(BPS)) revert InvalidConfig();
        forcedTokenShareBps = bps;
        emit ForcedTokenShareBpsUpdated(bps);
    }

    /*//////////////////////////////////////////////////////////////
                              TREE VIEWS
    //////////////////////////////////////////////////////////////*/

    function treeRootWeight() external view returns (uint256) {
        return tree[1];
    }
}
