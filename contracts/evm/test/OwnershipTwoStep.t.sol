// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

// Every owned contract hands ownership over in two steps (2026-12 review: AgentLendingPool, AgentCollateralVault
// and PulseDistributor used plain Ownable, where a typo in transferOwnership loses the contract at once).

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {AgentCollateralVault} from "../src/AgentCollateralVault.sol";
import {AgentListingRegistry} from "../src/AgentListingRegistry.sol";
import {AgentLendingPool} from "../src/AgentLendingPool.sol";
import {PulseDistributor} from "../src/PulseDistributor.sol";

contract OwnUSDC is ERC20 {
    constructor() ERC20("USDC", "USDC") {}
    function decimals() public pure override returns (uint8) { return 6; }
}

contract OwnershipTwoStepTest is Test {
    address newOwner = address(0xB0B);

    function _checkTwoStep(Ownable2Step c) internal {
        address before = c.owner();
        c.transferOwnership(newOwner);
        assertEq(c.owner(), before);              // nothing changes until the new owner accepts
        assertEq(c.pendingOwner(), newOwner);
        vm.prank(address(0xBAD));
        vm.expectRevert();
        c.acceptOwnership();                      // nobody else can take it
        vm.prank(newOwner);
        c.acceptOwnership();
        assertEq(c.owner(), newOwner);
    }

    function test_vault_lending_and_distributor_hand_over_in_two_steps() public {
        OwnUSDC usdc = new OwnUSDC();
        AgentCollateralVault vault = new AgentCollateralVault(address(usdc));
        AgentListingRegistry registry = new AgentListingRegistry(address(vault), address(usdc));
        AgentLendingPool lending = new AgentLendingPool(address(usdc), address(vault), address(registry));
        PulseDistributor distributor = new PulseDistributor(address(this));
        _checkTwoStep(Ownable2Step(address(vault)));
        _checkTwoStep(Ownable2Step(address(lending)));
        _checkTwoStep(Ownable2Step(address(distributor)));
    }
}
