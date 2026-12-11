// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {StakingRewards} from "../src/StakingRewards.sol";
import {MockERC20} from "../test/mocks/MockERC20.sol";

/// @notice Deploys StakingRewards. Configuration comes from env vars, never from code:
///   STAKING_TOKEN, REWARDS_TOKEN  token addresses (if unset on Anvil, two mock tokens are deployed)
///   REWARDS_DURATION              reward period in seconds (default 7 days)
///   OWNER                         contract owner (default: the deployer)
/// Local:   forge script script/Deploy.s.sol --rpc-url http://127.0.0.1:8545 --private-key <anvil key> --broadcast
/// Sepolia: forge script script/Deploy.s.sol --rpc-url $SEPOLIA_RPC_URL --account <keystore name> --broadcast --verify
contract Deploy is Script {
    /// @notice Thrown when token addresses are missing outside a local Anvil chain.
    error TokensRequired();

    uint256 internal constant ANVIL_CHAIN_ID = 31337;
    uint256 internal constant MOCK_SUPPLY = 1_000_000 ether;

    function run() external returns (StakingRewards staking) {
        address stakingToken = vm.envOr("STAKING_TOKEN", address(0));
        address rewardsToken = vm.envOr("REWARDS_TOKEN", address(0));
        uint256 duration = vm.envOr("REWARDS_DURATION", uint256(7 days));

        vm.startBroadcast();
        address owner = vm.envOr("OWNER", msg.sender);

        if (stakingToken == address(0) || rewardsToken == address(0)) {
            if (block.chainid != ANVIL_CHAIN_ID) revert TokensRequired();
            MockERC20 stk = new MockERC20("Mock Stake", "mSTK");
            MockERC20 rwd = new MockERC20("Mock Reward", "mRWD");
            stk.mint(msg.sender, MOCK_SUPPLY);
            rwd.mint(msg.sender, MOCK_SUPPLY);
            stakingToken = address(stk);
            rewardsToken = address(rwd);
        }

        staking = new StakingRewards(owner, stakingToken, rewardsToken, duration);
        vm.stopBroadcast();

        console.log("StakingRewards deployed at:", address(staking));
        console.log("Staking token:", stakingToken);
        console.log("Rewards token:", rewardsToken);
        console.log("Owner:", owner);
    }
}
