// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Deploy} from "../script/Deploy.s.sol";
import {StakingRewards} from "../src/StakingRewards.sol";

/// @notice Smoke test for the deployment script on the local chain id (mock tokens path).
contract DeployTest is Test {
    function test_DeployScript_LocalWithMocks() public {
        StakingRewards staking = new Deploy().run();
        assertTrue(address(staking.stakingToken()) != address(0));
        assertTrue(address(staking.rewardsToken()) != address(0));
        assertEq(staking.rewardsDuration(), 7 days);
    }

    function test_DeployScript_RequiresTokensOffAnvil() public {
        vm.chainId(11155111); // Sepolia
        Deploy deploy = new Deploy();
        vm.expectRevert(Deploy.TokensRequired.selector);
        deploy.run();
    }
}
