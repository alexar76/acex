// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AgentCollateralVault} from "../src/AgentCollateralVault.sol";
import {AgentListingRegistry} from "../src/AgentListingRegistry.sol";
import {AgentAuditPool} from "../src/AgentAuditPool.sol";
import {PulseAMM} from "../src/PulseAMM.sol";
import {MockUSDC} from "./AgentAuditPool.t.sol";

/// Reported on 2026-12-14: once a listing is approved, its auditors' cover is locked with no way out
/// unless the listing defaults. Rejection, the only other release, is refused after approval, so
/// unstake() of that stake reverted forever. Cover now insures for a term (COVER_TERM after approval,
/// and until the listing's notes have matured), never longer than MAX_COVER_TERM.
contract AgentAuditPoolCoverTermTest is Test {
    MockUSDC usdc;
    AgentCollateralVault vault;
    AgentListingRegistry registry;
    AgentAuditPool auditPool;
    PulseAMM amm;

    address agent = address(0xA1);
    address auditor = address(0xA2);
    bytes32 listingId = keccak256("cover-term-agent");

    function setUp() public {
        usdc = new MockUSDC();
        vault = new AgentCollateralVault(address(usdc));
        registry = new AgentListingRegistry(address(vault), address(usdc));
        vault.setRegistry(address(registry));
        amm = new PulseAMM();
        amm.setQuoteToken(address(usdc));
        auditPool = new AgentAuditPool(address(registry), address(vault), address(usdc), address(amm));
        registry.setAuditPool(address(auditPool));
        usdc.mint(auditor, 100_000e6);
        usdc.mint(agent, 500_000e6);
    }

    function _approveCovered() internal {
        vm.startPrank(auditor);
        usdc.approve(address(auditPool), 50_000e6);
        auditPool.stake(50_000e6);
        vm.stopPrank();
        vm.prank(agent);
        registry.applyForListing(listingId, keccak256("meta"));
        vm.prank(auditor);
        auditPool.coverListing(listingId, 20_000e6, 9000);
        registry.approveListing(listingId, "Agent", "AGT", 1_000_000e18);
    }

    function _issueNotes(uint256 maturityIn) internal {
        vm.startPrank(agent);
        usdc.approve(address(registry), 100_000e6);
        registry.issueAgentNotes(listingId, "Agent Note", "AN", 100e18, uint64(block.timestamp + maturityIn), 1e6, 100_000e6);
        vm.stopPrank();
    }

    function test_report_cover_stays_locked_until_the_term_ends() public {
        _approveCovered();
        assertEq(auditPool.lockedStake(auditor), 20_000e6);
        // The reported state: a year after approval, no default, no way to free the cover.
        vm.warp(block.timestamp + 30 days);
        vm.prank(auditor);
        vm.expectRevert(AgentAuditPool.InsufficientFreeStake.selector);
        auditPool.unstake(50_000e6);
        vm.expectRevert(AgentAuditPool.CoverTermNotOver.selector);
        auditPool.releaseExpiredCover(listingId);
    }

    function test_cover_is_released_after_the_term_and_the_stake_withdrawn() public {
        _approveCovered();
        vm.warp(block.timestamp + auditPool.COVER_TERM());
        vm.prank(address(0xBEEF)); // anyone may end an expired cover
        auditPool.releaseExpiredCover(listingId);
        assertEq(auditPool.lockedStake(auditor), 0);
        assertEq(auditPool.totalCoverForListing(listingId), 0);
        uint256 before = usdc.balanceOf(auditor);
        vm.prank(auditor);
        auditPool.unstake(50_000e6);
        assertEq(usdc.balanceOf(auditor) - before, 50_000e6);
        vm.expectRevert(AgentAuditPool.NoActiveCover.selector);
        auditPool.releaseExpiredCover(listingId);
    }

    function test_cover_keeps_insuring_unmatured_notes() public {
        _approveCovered();
        _issueNotes(200 days);
        vm.warp(block.timestamp + auditPool.COVER_TERM());
        vm.expectRevert(AgentAuditPool.CoverTermNotOver.selector);
        auditPool.releaseExpiredCover(listingId);
        vm.warp(block.timestamp + 200 days);
        auditPool.releaseExpiredCover(listingId);
        assertEq(auditPool.lockedStake(auditor), 0);
    }

    function test_cover_never_outlasts_the_maximum_term() public {
        _approveCovered();
        _issueNotes(10 * 365 days);
        vm.warp(block.timestamp + auditPool.MAX_COVER_TERM() - 1);
        vm.expectRevert(AgentAuditPool.CoverTermNotOver.selector);
        auditPool.releaseExpiredCover(listingId);
        vm.warp(block.timestamp + 1);
        auditPool.releaseExpiredCover(listingId);
        assertEq(auditPool.lockedStake(auditor), 0);
    }

    function test_a_defaulted_or_unapproved_listing_has_nothing_to_release() public {
        vm.expectRevert(AgentAuditPool.InvalidListing.selector);
        auditPool.releaseExpiredCover(listingId);
        _approveCovered();
        auditPool.triggerNoteDefault(listingId); // no notes: cover goes back to the auditor
        vm.warp(block.timestamp + auditPool.MAX_COVER_TERM());
        vm.expectRevert(AgentAuditPool.AlreadyDefaulted.selector);
        auditPool.releaseExpiredCover(listingId);
    }
}
