// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

// Properties of PulseAMM under random swaps and time (2026-12 review: the AMM that feeds the audit pool's
// oracle had 3.9 KB of example tests and no fuzz or invariant tests).
//   - fuzz: inside one block the block-start price does not move, whatever is swapped;
//   - fuzz: a swap never lowers reserveShare * reserveUsdc (the 0.3 % fee only raises it);
//   - invariant (swaps, waits, adding and removing liquidity): the pool's token balances equal its recorded reserves,
//     both stay at or above MIN_RESERVE, the reserve product per pool share squared never falls (fees and rounding
//     only add to what each share is worth), pool shares add up, and the price accumulator never decreases.

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {AgentShareToken} from "../src/AgentShareToken.sol";
import {PulseAMM} from "../src/PulseAMM.sol";

contract PropUSDC is ERC20 {
    constructor() ERC20("USDC", "USDC") {}
    function decimals() public pure override returns (uint8) { return 6; }
    function mint(address to, uint256 amt) external { _mint(to, amt); }
}

abstract contract PulseAMMFixture is Test {
    PropUSDC usdc;
    PulseAMM amm;
    AgentShareToken share;

    function _deploy() internal {
        usdc = new PropUSDC();
        amm = new PulseAMM();
        amm.setQuoteToken(address(usdc));
        share = new AgentShareToken(address(this), keccak256("prop-agent"), "Cap", "CAP", 10_000_000e18);
        share.mintTo(address(this), 5_000_000e18);
        share.enableTrading();
        usdc.mint(address(this), 10_000_000e6);
        share.approve(address(amm), type(uint256).max);
        usdc.approve(address(amm), type(uint256).max);
        amm.createPool(address(share), address(usdc), 500_000e18, 100_000e6);
    }

    function _reserves() internal view returns (uint256 rs, uint256 ru) {
        (,, rs, ru,) = amm.pools(address(share));
    }
}

contract PulseAMMFuzzTest is PulseAMMFixture {
    function setUp() public {
        _deploy();
        vm.warp(block.timestamp + 1 hours);
        amm.swapShareForUsdc(address(share), 1e18, 0);   // fold an earlier block into the accumulator
        vm.warp(block.timestamp + 1 hours);
    }

    /// Any sequence of swaps inside one block leaves the block-start price where it was.
    function testFuzz_block_start_price_holds_within_a_block(uint96[6] memory amounts, bool[6] memory directions)
        public
    {
        uint256 before = amm.blockStartPriceE18(address(share));
        for (uint256 i = 0; i < 6; i++) {
            _trySwap(amounts[i], directions[i]);
            assertEq(amm.blockStartPriceE18(address(share)), before);
        }
    }

    /// A single swap of any size never lowers the reserve product.
    function testFuzz_a_swap_never_lowers_the_product(uint96 amount, bool shareToUsdc) public {
        (uint256 rs0, uint256 ru0) = _reserves();
        _trySwap(amount, shareToUsdc);
        (uint256 rs1, uint256 ru1) = _reserves();
        assertGe(rs1 * ru1, rs0 * ru0);
    }

    function _trySwap(uint96 amount, bool shareToUsdc) internal {
        if (shareToUsdc) {
            uint256 a = bound(amount, 1, 2_000_000e18);
            try amm.swapShareForUsdc(address(share), a, 0) {} catch {}
        } else {
            uint256 a = bound(amount, 1, 2_000_000e6);
            try amm.swapUsdcForShare(address(share), a, 0) {} catch {}
        }
    }
}

/// Drives the pool for the invariant run: random swaps in either direction, random waits.
contract PulseAMMHandler is Test {
    PulseAMM amm;
    AgentShareToken share;
    PropUSDC usdc;
    uint256 public lastCumulative;
    bool public cumulativeDecreased;

    constructor(PulseAMM amm_, AgentShareToken share_, PropUSDC usdc_) {
        amm = amm_;
        share = share_;
        usdc = usdc_;
        share.approve(address(amm), type(uint256).max);
        usdc.approve(address(amm), type(uint256).max);
    }

    function swapShareForUsdc(uint256 amount) external {
        amount = bound(amount, 1, share.balanceOf(address(this)) / 4 + 1);
        try amm.swapShareForUsdc(address(share), amount, 0) {} catch {}
        _checkCumulative();
    }

    function swapUsdcForShare(uint256 amount) external {
        amount = bound(amount, 1, usdc.balanceOf(address(this)) / 4 + 1);
        try amm.swapUsdcForShare(address(share), amount, 0) {} catch {}
        _checkCumulative();
    }

    function addLiquidity(uint256 shares) external {
        shares = bound(shares, 1e18, share.balanceOf(address(this)) / 4 + 1e18);
        try amm.addLiquidity(address(share), shares, usdc.balanceOf(address(this)), 0) {} catch {}
        _checkCumulative();
    }

    function removeLiquidity(uint256 fraction) external {
        uint256 max = amm.maxRemovableLiquidity(address(share), address(this));
        if (max == 0) return;
        try amm.removeLiquidity(address(share), bound(fraction, 1, max), 0, 0) {} catch {}
        _checkCumulative();
    }

    function wait(uint256 secs) external {
        vm.warp(block.timestamp + bound(secs, 1, 3 days));
        vm.roll(block.number + 1);
        _checkCumulative();
    }

    function _checkCumulative() internal {
        uint256 c = amm.currentCumulativePrice(address(share));
        if (c < lastCumulative) cumulativeDecreased = true;
        lastCumulative = c;
    }
}

contract PulseAMMInvariantTest is PulseAMMFixture {
    PulseAMMHandler handler;
    uint256 initialProduct;
    uint256 initialLiquidity;

    function setUp() public {
        _deploy();
        handler = new PulseAMMHandler(amm, share, usdc);
        share.transfer(address(handler), 2_000_000e18);
        usdc.transfer(address(handler), 2_000_000e6);
        (uint256 rs, uint256 ru) = _reserves();
        initialProduct = rs * ru;
        initialLiquidity = amm.totalLiquidity(address(share));
        targetContract(address(handler));
    }

    function invariant_balances_equal_reserves() public view {
        (uint256 rs, uint256 ru) = _reserves();
        assertEq(share.balanceOf(address(amm)), rs);
        assertEq(usdc.balanceOf(address(amm)), ru);
    }

    function invariant_reserves_stay_above_the_floor() public view {
        (uint256 rs, uint256 ru) = _reserves();
        assertGe(rs, amm.MIN_RESERVE());
        assertGe(ru, amm.MIN_RESERVE());
    }

    function invariant_value_per_pool_share_never_falls() public view {
        (uint256 rs, uint256 ru) = _reserves();
        uint256 total = amm.totalLiquidity(address(share));
        // (rs * ru) / total^2 >= initialProduct / initialLiquidity^2, compared without division
        assertGe((rs * ru / total) * initialLiquidity, (initialProduct / initialLiquidity) * total - total);
    }

    function invariant_pool_shares_add_up() public view {
        assertEq(amm.liquidityOf(address(share), address(this)) + amm.liquidityOf(address(share), address(handler)),
                 amm.totalLiquidity(address(share)));
    }

    function invariant_price_accumulator_never_decreases() public view {
        assertFalse(handler.cumulativeDecreased());
    }
}
