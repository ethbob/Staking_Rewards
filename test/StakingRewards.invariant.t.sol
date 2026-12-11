// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {StakingRewards} from "../src/StakingRewards.sol";
import {MockERC20} from "./mocks/MockERC20.sol";

/// @notice Turns random fuzzer input into valid stake / withdraw / claim / exit / fund / time-warp actions.
contract Handler is Test {
    StakingRewards internal staking;
    MockERC20 internal stakeToken;
    MockERC20 internal rewardToken;
    address internal owner;
    address[] public actors;

    // Ghost variables: tracked independently of the contract's own accounting.
    uint256 public ghostStaked;
    uint256 public ghostWithdrawn;
    uint256 public ghostNotified;
    uint256 public ghostClaimed;

    constructor(StakingRewards staking_, MockERC20 stakeToken_, MockERC20 rewardToken_, address owner_) {
        staking = staking_;
        stakeToken = stakeToken_;
        rewardToken = rewardToken_;
        owner = owner_;
        actors.push(makeAddr("alice"));
        actors.push(makeAddr("bob"));
        actors.push(makeAddr("carol"));
        actors.push(makeAddr("dave"));
    }

    function actorsCount() external view returns (uint256) {
        return actors.length;
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function stake(uint256 actorSeed, uint256 amount) external {
        address who = _actor(actorSeed);
        amount = bound(amount, 1, 1_000_000 ether);
        stakeToken.mint(who, amount);
        vm.startPrank(who);
        stakeToken.approve(address(staking), amount);
        staking.stake(amount);
        vm.stopPrank();
        ghostStaked += amount;
    }

    function withdraw(uint256 actorSeed, uint256 amount) external {
        address who = _actor(actorSeed);
        uint256 staked = staking.balanceOf(who);
        if (staked == 0) return;
        amount = bound(amount, 1, staked);
        vm.prank(who);
        staking.withdraw(amount);
        ghostWithdrawn += amount;
    }

    function getReward(uint256 actorSeed) external {
        address who = _actor(actorSeed);
        uint256 before = rewardToken.balanceOf(who);
        vm.prank(who);
        staking.getReward();
        ghostClaimed += rewardToken.balanceOf(who) - before;
    }

    function exit(uint256 actorSeed) external {
        address who = _actor(actorSeed);
        uint256 staked = staking.balanceOf(who);
        uint256 before = rewardToken.balanceOf(who);
        vm.prank(who);
        staking.exit();
        ghostWithdrawn += staked;
        ghostClaimed += rewardToken.balanceOf(who) - before;
    }

    function notifyReward(uint256 reward) external {
        reward = bound(reward, 1 ether, 100_000 ether);
        rewardToken.mint(address(staking), reward);
        vm.prank(owner);
        staking.notifyRewardAmount(reward);
        ghostNotified += reward;
    }

    function warp(uint256 secs) external {
        skip(bound(secs, 0, 3 days));
    }
}

contract StakingRewardsInvariantTest is Test {
    StakingRewards internal staking;
    MockERC20 internal stakeToken;
    MockERC20 internal rewardToken;
    Handler internal handler;

    function setUp() public {
        address owner = makeAddr("owner");
        stakeToken = new MockERC20("Stake", "STK");
        rewardToken = new MockERC20("Reward", "RWD");
        staking = new StakingRewards(owner, address(stakeToken), address(rewardToken), 7 days);
        handler = new Handler(staking, stakeToken, rewardToken, owner);
        targetContract(address(handler));
    }

    /// @notice Sum of all user stakes equals totalSupply.
    function invariant_SumOfBalancesEqualsTotalSupply() public view {
        uint256 sum;
        for (uint256 i; i < handler.actorsCount(); ++i) {
            sum += staking.balanceOf(handler.actors(i));
        }
        assertEq(sum, staking.totalSupply());
    }

    /// @notice The contract always holds every staked token; totalSupply matches the ghost ledger.
    function invariant_StakingTokenBacked() public view {
        assertGe(stakeToken.balanceOf(address(staking)), staking.totalSupply());
        assertEq(staking.totalSupply(), handler.ghostStaked() - handler.ghostWithdrawn());
    }

    /// @notice Claimed rewards never exceed notified rewards, and the contract's counters match the ghosts.
    function invariant_ClaimedNeverExceedsNotified() public view {
        assertLe(handler.ghostClaimed(), handler.ghostNotified());
        assertEq(staking.totalRewardsPaid(), handler.ghostClaimed());
        assertEq(staking.totalRewardsNotified(), handler.ghostNotified());
    }

    /// @notice Solvency: the reward balance covers everything owed, and everything users could claim now.
    function invariant_RewardsSolvent() public view {
        uint256 owed = staking.rewardsOwed();
        assertGe(rewardToken.balanceOf(address(staking)), owed);
        uint256 claimable;
        for (uint256 i; i < handler.actorsCount(); ++i) {
            claimable += staking.earned(handler.actors(i));
        }
        assertLe(claimable, owed);
    }
}
