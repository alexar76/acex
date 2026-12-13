// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

// Liquidity in PulseAMM is no longer locked (2026-12-12): anyone adds in proportion and gets pool shares; a provider
// takes its share back at any time, paused or not, down to the oracle floor the audit pool relies on.

import {PulseAMM} from "../src/PulseAMM.sol";
import {PulseAMMFixture} from "./PulseAMMProperties.t.sol";

contract PulseAMMLiquidityTest is PulseAMMFixture {
    address lp = address(0x11CE);

    function setUp() public {
        _deploy();   // pool 500,000 shares / 100,000 USDC, created by this contract
        share.transfer(lp, 1_000_000e18);
        usdc.mint(lp, 1_000_000e6);
        vm.startPrank(lp);
        share.approve(address(amm), type(uint256).max);
        usdc.approve(address(amm), type(uint256).max);
        vm.stopPrank();
    }

    function _price() internal view returns (uint256) {
        (uint256 rs, uint256 ru) = _reserves();
        return ru * 1e30 / rs;
    }

    function test_the_creator_holds_the_first_pool_shares() public view {
        uint256 total = amm.totalLiquidity(address(share));
        assertGt(total, 0);
        assertEq(amm.liquidityOf(address(share), address(this)), total);
    }

    function test_add_then_remove_returns_the_deposit_and_leaves_the_price() public {
        uint256 p0 = _price();
        uint256 s0 = share.balanceOf(lp);
        uint256 u0 = usdc.balanceOf(lp);
        vm.prank(lp);
        (uint256 sIn, uint256 uIn, uint256 liq) = amm.addLiquidity(address(share), 50_000e18, 1_000_000e6, 0);
        assertEq(sIn, 50_000e18);
        assertEq(uIn, 10_000e6);                      // reduced to the reserve ratio
        assertEq(_price(), p0);

        vm.prank(lp);
        (uint256 sOut, uint256 uOut) = amm.removeLiquidity(address(share), liq, 0, 0);
        assertApproxEqRel(_price(), p0, 1e7);         // within 1e-11: rounding stays in the pool
        assertApproxEqAbs(sOut, sIn, 1e7);            // rounding (wei) goes to the pool, never to the provider
        assertApproxEqAbs(uOut, uIn, 1);
        assertLe(share.balanceOf(lp), s0);
        assertLe(usdc.balanceOf(lp), u0);
        assertEq(amm.liquidityOf(address(share), lp), 0);
    }

    function test_the_creator_can_take_back_everything_above_the_floor() public {
        uint256 max = amm.maxRemovableLiquidity(address(share), address(this));
        uint256 u0 = usdc.balanceOf(address(this));
        amm.removeLiquidity(address(share), max, 0, 0);
        (uint256 rs, uint256 ru) = _reserves();
        assertGe(ru, amm.MIN_INITIAL_USDC());
        assertLt(ru, amm.MIN_INITIAL_USDC() + 2);    // down to the floor
        assertGe(rs, amm.MIN_RESERVE());
        assertApproxEqAbs(usdc.balanceOf(address(this)) - u0, 99_000e6, 2);
    }

    function test_nobody_can_go_below_the_floor() public {
        uint256 all = amm.liquidityOf(address(share), address(this));
        vm.expectRevert(PulseAMM.BelowMinimumLiquidity.selector);
        amm.removeLiquidity(address(share), all, 0, 0);
    }

    function test_a_provider_can_only_take_its_own_share() public {
        vm.prank(lp);
        vm.expectRevert(PulseAMM.InsufficientLiquidityShares.selector);
        amm.removeLiquidity(address(share), 1, 0, 0);
    }

    function test_removal_works_while_paused_and_adding_does_not() public {
        vm.prank(lp);
        (,, uint256 liq) = amm.addLiquidity(address(share), 50_000e18, 1_000_000e6, 0);
        amm.pause();
        vm.prank(lp);
        vm.expectRevert();
        amm.addLiquidity(address(share), 1_000e18, 1_000_000e6, 0);
        vm.prank(lp);
        amm.removeLiquidity(address(share), liq, 0, 0);   // pausing stops trading, it does not hold the money
        assertEq(amm.liquidityOf(address(share), lp), 0);
    }

    function test_minimums_protect_the_provider() public {
        vm.prank(lp);
        (,, uint256 liq) = amm.addLiquidity(address(share), 50_000e18, 1_000_000e6, 0);
        vm.prank(lp);
        vm.expectRevert(PulseAMM.InsufficientOutput.selector);
        amm.removeLiquidity(address(share), liq, 0, 20_000e6);
        vm.prank(lp);
        vm.expectRevert(PulseAMM.InsufficientLiquidityShares.selector);
        amm.addLiquidity(address(share), 1_000e18, 1_000_000e6, type(uint256).max);
    }

    function test_adding_in_the_same_block_does_not_move_the_oracle_price() public {
        vm.warp(block.timestamp + 1 hours);
        amm.swapShareForUsdc(address(share), 1e18, 0);
        uint256 blockStart = amm.blockStartPriceE18(address(share));
        vm.prank(lp);
        (,, uint256 liq) = amm.addLiquidity(address(share), 100_000e18, 1_000_000e6, 0);
        assertEq(amm.blockStartPriceE18(address(share)), blockStart);
        vm.prank(lp);
        amm.removeLiquidity(address(share), liq, 0, 0);
        assertEq(amm.blockStartPriceE18(address(share)), blockStart);
    }
}
