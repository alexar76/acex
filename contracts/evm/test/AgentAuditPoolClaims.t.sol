// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AgentCollateralVault} from "../src/AgentCollateralVault.sol";
import {AgentListingRegistry} from "../src/AgentListingRegistry.sol";
import {AgentAuditPool} from "../src/AgentAuditPool.sol";
import {AgentNoteToken} from "../src/AgentNoteToken.sol";
import {PulseAMM} from "../src/PulseAMM.sol";
import {MockUSDC} from "./AgentAuditPool.t.sol";

/// Default compensation: does a note holder's payout depend only on the notes held at the default, never on who
/// claims first? Outline suggested by Carlos (Zealynx) in alexar76/acex Discussion #3, 2026-12-13: permute the
/// claim order, split claims, check that what was paid plus what is left equals the slashed stake, that each payout
/// is balance * total / supply rounded down, that the dust stays bounded and that whoever claims last cannot take
/// it; then dust holders, claiming twice and a second deposit.
abstract contract ClaimsFixture is Test {
    MockUSDC usdc;
    AgentCollateralVault vault;
    AgentListingRegistry registry;
    AgentAuditPool pool;

    address agent = address(0xA1);
    address auditor = address(0xA2);
    address auditor2 = address(0xA3);
    bytes32 listingId = keccak256("claims");
    AgentNoteToken note;

    uint256 constant HOLDERS = 6; // holders[0] is the agent, which keeps whatever it did not hand out
    address[HOLDERS] holders;

    function _deploy() internal {
        usdc = new MockUSDC();
        vault = new AgentCollateralVault(address(usdc));
        registry = new AgentListingRegistry(address(vault), address(usdc));
        vault.setRegistry(address(registry));
        PulseAMM amm = new PulseAMM();
        amm.setQuoteToken(address(usdc));
        pool = new AgentAuditPool(address(registry), address(vault), address(usdc), address(amm));
        registry.setAuditPool(address(pool));
        holders[0] = agent;
        for (uint256 i = 1; i < HOLDERS; i++) holders[i] = address(uint160(0xB000 + i));
    }

    function _cover(address who, uint256 amount) internal {
        uint256 stakeAmount = amount < 10_000e6 ? 10_000e6 : amount;
        usdc.mint(who, stakeAmount);
        vm.startPrank(who);
        usdc.approve(address(pool), stakeAmount);
        pool.stake(stakeAmount);
        pool.coverListing(listingId, amount, 9_000);
        vm.stopPrank();
    }

    /// Lists, covers with one or two auditors, issues `supply` notes, hands `shares[i]` of them to holder i
    /// (the agent keeps the rest) and defaults. Returns the slashed total.
    function _defaultWith(uint256 supply, uint256 cover1, uint256 cover2, uint256[HOLDERS] memory shares)
        internal
        returns (uint256 slash)
    {
        vm.prank(agent);
        registry.applyForListing(listingId, keccak256("meta"));
        _cover(auditor, cover1);
        if (cover2 > 0) _cover(auditor2, cover2);
        registry.approveListing(listingId, "Agent", "AGT", 1_000_000e18);

        // Face value of 1 USDC unit per whole note keeps the collateral small; only the supply matters here.
        uint256 collateral = supply / 1e18 + 1;
        usdc.mint(agent, collateral);
        vm.startPrank(agent);
        usdc.approve(address(registry), collateral);
        registry.issueAgentNotes(
            listingId, "Agent Note", "AN", supply, uint64(block.timestamp + 90 days), 1, collateral
        );
        note = AgentNoteToken(vault.listingNote(listingId));
        for (uint256 i = 1; i < HOLDERS; i++) {
            if (shares[i] > 0) assertTrue(note.transfer(holders[i], shares[i]));
        }
        vm.stopPrank();

        pool.triggerNoteDefault(listingId);
        slash = pool.defaultSlashTotal(listingId);
        assertEq(slash, cover1 + cover2);
        assertEq(pool.defaultNoteSupply(listingId), supply);
    }

    /// Splits `supply` among the holders from a seed; some holders get dust, some nothing.
    function _shares(uint256 supply, uint256 seed) internal pure returns (uint256[HOLDERS] memory s) {
        uint256 left = supply;
        for (uint256 i = 1; i < HOLDERS; i++) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint256 mode = r % 4;
            uint256 amt;
            if (mode == 0) amt = 0;
            else if (mode == 1) amt = (r >> 8) % 1000; // dust: a few wei of notes
            else amt = (r >> 8) % (left / 2 + 1);
            if (amt > left) amt = left;
            s[i] = amt;
            left -= amt;
        }
    }

    function _order(uint256 seed) internal pure returns (uint256[HOLDERS] memory o) {
        for (uint256 i = 0; i < HOLDERS; i++) o[i] = i;
        for (uint256 i = HOLDERS - 1; i > 0; i--) {
            uint256 j = uint256(keccak256(abi.encode(seed, "order", i))) % (i + 1);
            (o[i], o[j]) = (o[j], o[i]);
        }
    }

    /// Claims a holder's whole balance and checks the payout; returns the USDC paid (0 when the share rounds to
    /// zero and the claim is refused).
    function _claimAll(address who) internal returns (uint256 paid) {
        uint256 bal = note.balanceOf(who);
        if (bal == 0) return 0;
        uint256 expected = (bal * pool.defaultSlashTotal(listingId)) / pool.defaultNoteSupply(listingId);
        uint256 before = usdc.balanceOf(who);
        if (expected == 0) {
            vm.prank(who);
            vm.expectRevert(AgentAuditPool.NothingToClaim.selector);
            pool.claimDefaultCompensation(listingId, bal);
            return 0;
        }
        vm.prank(who);
        pool.claimDefaultCompensation(listingId, bal);
        paid = usdc.balanceOf(who) - before;
        assertEq(paid, expected, "payout is balance * total / supply, rounded down");
    }
}

contract AgentAuditPoolClaimsTest is ClaimsFixture {
    function setUp() public {
        _deploy();
    }

    /// Any claim order: every payout is exactly balance * total / supply; paid + left == slashed after every claim;
    /// the dust left at the end is below one unit per holder.
    function testFuzz_payout_does_not_depend_on_claim_order(
        uint256 supplySeed,
        uint256 coverSeed,
        uint256 shareSeed,
        uint256 orderSeed
    ) public {
        uint256 supply = bound(supplySeed, 1, 1e30);
        uint256 cover1 = bound(coverSeed, 1_000e6, 400_000e6);
        uint256 cover2 = coverSeed % 3 == 0 ? 0 : bound(coverSeed >> 64, 1_000e6, 400_000e6);
        uint256 slash = _defaultWith(supply, cover1, cover2, _shares(supply, shareSeed));

        uint256[HOLDERS] memory o = _order(orderSeed);
        uint256 paidTotal;
        for (uint256 k = 0; k < HOLDERS; k++) {
            paidTotal += _claimAll(holders[o[k]]);
            assertEq(paidTotal + pool.defaultCompensationPool(listingId), slash, "paid + left == slashed");
        }
        uint256 dust = pool.defaultCompensationPool(listingId);
        assertLt(dust, HOLDERS, "dust is below one unit per holder");
        assertGe(usdc.balanceOf(address(pool)), dust, "the dust is still on the contract");
    }

    /// The same holders in two different orders get identical payouts, holder by holder.
    function testFuzz_two_orders_pay_identically(
        uint256 supplySeed,
        uint256 coverSeed,
        uint256 shareSeed,
        uint256 a,
        uint256 b
    ) public {
        uint256 supply = bound(supplySeed, 1, 1e30);
        uint256 cover1 = bound(coverSeed, 1_000e6, 400_000e6);
        _defaultWith(supply, cover1, 0, _shares(supply, shareSeed));

        uint256 snap = vm.snapshotState();
        uint256[HOLDERS] memory first = _payouts(_order(a));
        vm.revertToState(snap);
        uint256[HOLDERS] memory second = _payouts(_order(b));
        for (uint256 i = 0; i < HOLDERS; i++) assertEq(first[i], second[i], "same holder, same payout");
    }

    function _payouts(uint256[HOLDERS] memory o) internal returns (uint256[HOLDERS] memory p) {
        for (uint256 k = 0; k < HOLDERS; k++) p[o[k]] = _claimAll(holders[o[k]]);
    }

    /// Splitting a claim can only cost the claimant (one rounding per piece), never gain; another holder with the
    /// same balance is unaffected.
    function testFuzz_split_claims_cost_only_the_splitter(uint256 supplySeed, uint256 coverSeed, uint8 piecesSeed)
        public
    {
        uint256 supply = bound(supplySeed, 1e6, 1e30);
        uint256 cover1 = bound(coverSeed, 1_000e6, 400_000e6);
        uint256[HOLDERS] memory s;
        s[1] = supply / 3;
        s[2] = supply / 3;
        uint256 slash = _defaultWith(supply, cover1, 0, s);
        uint256 whole = (s[1] * slash) / supply;

        uint256 pieces = bound(piecesSeed, 2, 12);
        uint256 got;
        uint256 made;
        uint256 left = s[1];
        for (uint256 k = 0; k < pieces && left > 0; k++) {
            uint256 amt = k == pieces - 1 ? left : left / (pieces - k);
            if (amt == 0) amt = left;
            if ((amt * slash) / supply == 0) break; // a piece worth nothing is refused
            uint256 before = usdc.balanceOf(holders[1]);
            vm.prank(holders[1]);
            pool.claimDefaultCompensation(listingId, amt);
            got += usdc.balanceOf(holders[1]) - before;
            left -= amt;
            made++;
        }
        uint256 fairForBurned = ((s[1] - left) * slash) / supply;
        assertLe(got, fairForBurned, "splitting never pays more");
        assertGe(got + made, fairForBurned, "and costs at most one unit per piece");
        assertLe(got, whole);
        // The other holder with the same balance still gets the exact pro-rata amount.
        assertEq(_claimAll(holders[2]), (s[2] * slash) / supply);
    }

    function test_dust_holder_is_refused_and_cannot_hand_notes_on() public {
        uint256[HOLDERS] memory s;
        s[1] = 1; // 1 wei of notes out of 100e18: worth far below one USDC unit
        uint256 slash = _defaultWith(100e18, 20_000e6, 0, s);
        assertEq((1 * slash) / 100e18, 0);

        vm.prank(holders[1]);
        vm.expectRevert(AgentAuditPool.NothingToClaim.selector);
        pool.claimDefaultCompensation(listingId, 1);

        vm.prank(holders[1]);
        vm.expectRevert(AgentNoteToken.TransfersFrozen.selector);
        note.transfer(agent, 1);

        // Nobody can claim the dust holder's share: the agent's notes pay exactly their own pro-rata amount.
        assertEq(_claimAll(agent), ((100e18 - 1) * slash) / 100e18);
        assertLt(pool.defaultCompensationPool(listingId), 2);
    }

    function test_claiming_twice_is_refused() public {
        uint256[HOLDERS] memory s;
        s[1] = 40e18;
        _defaultWith(100e18, 20_000e6, 0, s);
        _claimAll(holders[1]);
        vm.prank(holders[1]);
        vm.expectRevert(AgentAuditPool.ExceedsClaimableNotes.selector);
        pool.claimDefaultCompensation(listingId, 1);
    }

    function test_no_second_deposit_after_a_default() public {
        uint256[HOLDERS] memory s;
        s[1] = 40e18;
        _defaultWith(100e18, 20_000e6, 0, s);

        // Rewards cannot be paid into a defaulted listing: no cover is insuring any more.
        usdc.mint(address(this), 1_000e6);
        usdc.approve(address(pool), 1_000e6);
        vm.expectRevert(AgentAuditPool.NoActiveCover.selector);
        pool.fundAuditRewards(listingId, 1_000e6);

        // A second default cannot add a second slash.
        vm.expectRevert(AgentAuditPool.AlreadyDefaulted.selector);
        pool.triggerNoteDefault(listingId);

        // New cover cannot be written on an approved (and defaulted) listing.
        usdc.mint(auditor2, 10_000e6);
        vm.startPrank(auditor2);
        usdc.approve(address(pool), 10_000e6);
        pool.stake(10_000e6);
        vm.expectRevert(AgentAuditPool.InvalidListing.selector);
        pool.coverListing(listingId, 1_000e6, 9_000);
        vm.stopPrank();

        assertEq(pool.defaultCompensationPool(listingId), 20_000e6);
    }

    function test_notes_cannot_move_after_a_default() public {
        uint256[HOLDERS] memory s;
        s[1] = 40e18;
        _defaultWith(100e18, 20_000e6, 0, s);
        vm.prank(holders[1]);
        vm.expectRevert(AgentNoteToken.TransfersFrozen.selector);
        note.transfer(holders[2], 1e18);
        assertEq(note.totalSupply(), 100e18);
    }
}

/// Random claims, partial claims and attempted transfers in any order after a default.
contract ClaimsHandler is Test {
    AgentAuditPool public pool;
    AgentNoteToken public note;
    IERC20 public usdc;
    bytes32 public listingId;
    address[] public holders;
    mapping(address => uint256) public paidTo;
    mapping(address => uint256) public claims;
    uint256 public paidTotal;

    constructor(AgentAuditPool p, AgentNoteToken n, IERC20 u, bytes32 id, address[] memory hs) {
        pool = p;
        note = n;
        usdc = u;
        listingId = id;
        holders = hs;
    }

    function claim(uint256 who, uint256 amountSeed) external {
        address h = holders[who % holders.length];
        uint256 bal = note.balanceOf(h);
        if (bal == 0) return;
        uint256 amt = bound(amountSeed, 1, bal);
        uint256 payout = (amt * pool.defaultSlashTotal(listingId)) / pool.defaultNoteSupply(listingId);
        if (payout == 0) return;
        uint256 before = usdc.balanceOf(h);
        vm.prank(h);
        pool.claimDefaultCompensation(listingId, amt);
        uint256 got = usdc.balanceOf(h) - before;
        paidTo[h] += got;
        paidTotal += got;
        claims[h] += 1;
    }

    /// The whole balance in one claim, so that the last notes outstanding do get claimed.
    function claimAll(uint256 who) external {
        address h = holders[who % holders.length];
        uint256 bal = note.balanceOf(h);
        if (bal == 0) return;
        if ((bal * pool.defaultSlashTotal(listingId)) / pool.defaultNoteSupply(listingId) == 0) return;
        uint256 before = usdc.balanceOf(h);
        vm.prank(h);
        pool.claimDefaultCompensation(listingId, bal);
        uint256 got = usdc.balanceOf(h) - before;
        paidTo[h] += got;
        paidTotal += got;
        claims[h] += 1;
    }

    function tryTransfer(uint256 from, uint256 to, uint256 amountSeed) external {
        address f = holders[from % holders.length];
        address t = holders[to % holders.length];
        uint256 bal = note.balanceOf(f);
        if (bal == 0) return;
        vm.prank(f);
        try note.transfer(t, bound(amountSeed, 1, bal)) {
            revert("notes moved after a default");
        } catch {}
    }
}

contract AgentAuditPoolClaimsInvariants is ClaimsFixture {
    ClaimsHandler handler;
    uint256 slash;
    uint256 supply = 1_000e18 + 7; // an awkward supply so that most payouts round; every holder can claim
    mapping(address => uint256) start;

    function setUp() public {
        _deploy();
        uint256[HOLDERS] memory s;
        s[1] = 333e18 + 1;
        s[2] = 250e18;
        s[3] = 3e15 + 3;
        s[4] = 100e18 + 99;
        s[5] = 1e15;
        slash = _defaultWith(supply, 20_000e6 + 1, 7_777e6 + 3, s);
        address[] memory hs = new address[](HOLDERS);
        for (uint256 i = 0; i < HOLDERS; i++) {
            hs[i] = holders[i];
            start[holders[i]] = note.balanceOf(holders[i]);
        }
        handler = new ClaimsHandler(pool, note, IERC20(address(usdc)), listingId, hs);
        targetContract(address(handler));
    }

    function invariant_paid_plus_left_equals_slashed() public view {
        assertEq(handler.paidTotal() + pool.defaultCompensationPool(listingId), slash);
        assertGe(usdc.balanceOf(address(pool)), pool.defaultCompensationPool(listingId));
    }

    /// Nobody is ever paid more than the pro-rata value of the notes they burned, and at most one unit less per
    /// claim they made, so what one holder gets never comes out of another holder's share.
    function invariant_each_holder_gets_their_pro_rata_share() public view {
        for (uint256 i = 0; i < HOLDERS; i++) {
            address h = holders[i];
            uint256 burned = start[h] - note.balanceOf(h);
            assertEq(burned, pool.notesClaimedByHolder(listingId, h));
            uint256 fair = (burned * slash) / supply;
            assertLe(handler.paidTo(h), fair);
            assertGe(handler.paidTo(h) + handler.claims(h), fair);
        }
    }

    /// Notes leave only by claims; the supply recorded at the default never changes.
    function invariant_notes_add_up() public view {
        assertEq(note.totalSupply() + pool.totalNotesClaimed(listingId), supply);
        assertEq(pool.defaultNoteSupply(listingId), supply);
    }
}
