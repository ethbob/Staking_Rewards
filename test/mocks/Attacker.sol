// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {StakingRewards} from "../../src/StakingRewards.sol";
import {ITransferHook} from "./ReentrantERC20.sol";

/// @notice Tries to re-enter `getReward` while the reward payout transfer is still executing.
contract ReentrantClaimer is ITransferHook {
    StakingRewards public immutable staking;

    constructor(StakingRewards staking_) {
        staking = staking_;
    }

    function stake(uint256 amount) external {
        IERC20(address(staking.stakingToken())).approve(address(staking), amount);
        staking.stake(amount);
    }

    function claim() external {
        staking.getReward();
    }

    /// @dev Called by the reward token during the payout: attempt a second claim.
    function onTokenReceived() external {
        staking.getReward();
    }
}
