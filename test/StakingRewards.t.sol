// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {StakingRewards} from "../src/StakingRewards.sol";
import {MockERC20, FeeOnTransferERC20} from "./mocks/MockERC20.sol";
import {ReentrantERC20} from "./mocks/ReentrantERC20.sol";
import {ReentrantClaimer} from "./mocks/Attacker.sol";

contract StakingRewardsTest is Test {
    StakingRewards internal staking;
    MockERC20 internal stakeToken;
    MockERC20 internal rewardToken;

    address internal owner = makeAddr("owner");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");

    uint256 internal constant DURATION = 7 days;
    uint256 internal constant REWARD = 7_000 ether; // 7000 / 604800 s => rate 11574074074074074 wei/s
    uint256 internal constant START = 1_000_000; // arbitrary non-zero start timestamp

    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardAdded(uint256 reward, uint256 rewardRate, uint256 periodFinish);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address indexed token, uint256 amount);

    function setUp() public {
        vm.warp(START);
        stakeToken = new MockERC20("Stake", "STK");
        rewardToken = new MockERC20("Reward", "RWD");
        staking = new StakingRewards(owner, address(stakeToken), address(rewardToken), DURATION);

        address[3] memory users = [alice, bob, carol];
        for (uint256 i; i < users.length; ++i) {
            stakeToken.mint(users[i], 1_000_000 ether);
            vm.prank(users[i]);
            stakeToken.approve(address(staking), type(uint256).max);
        }
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _stake(address user, uint256 amount) internal {
        vm.prank(user);
        staking.stake(amount);
    }

    function _fund(uint256 reward) internal {
        rewardToken.mint(address(staking), reward);
        vm.prank(owner);
        staking.notifyRewardAmount(reward);
    }

    function _rate(uint256 reward) internal pure returns (uint256) {
        return reward / DURATION;
    }

    // ---------------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------------

    function test_Constructor_SetsState() public view {
        assertEq(address(staking.stakingToken()), address(stakeToken));
        assertEq(address(staking.rewardsToken()), address(rewardToken));
        assertEq(staking.rewardsDuration(), DURATION);
        assertEq(staking.owner(), owner);
        assertEq(staking.totalSupply(), 0);
        assertEq(staking.periodFinish(), 0);
        assertEq(staking.rewardRate(), 0);
    }

    function test_Constructor_EmitsDuration() public {
        vm.expectEmit(false, false, false, true);
        emit RewardsDurationUpdated(DURATION);
        new StakingRewards(owner, address(stakeToken), address(rewardToken), DURATION);
    }

    function test_Constructor_RevertsOnZeroStakingToken() public {
        vm.expectRevert(StakingRewards.ZeroAddress.selector);
        new StakingRewards(owner, address(0), address(rewardToken), DURATION);
    }

    function test_Constructor_RevertsOnZeroRewardsToken() public {
        vm.expectRevert(StakingRewards.ZeroAddress.selector);
        new StakingRewards(owner, address(stakeToken), address(0), DURATION);
    }

    function test_Constructor_RevertsOnSameToken() public {
        vm.expectRevert(StakingRewards.SameToken.selector);
        new StakingRewards(owner, address(stakeToken), address(stakeToken), DURATION);
    }

    function test_Constructor_RevertsOnZeroDuration() public {
        vm.expectRevert(StakingRewards.ZeroAmount.selector);
        new StakingRewards(owner, address(stakeToken), address(rewardToken), 0);
    }

    function test_Constructor_RevertsOnZeroOwner() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new StakingRewards(address(0), address(stakeToken), address(rewardToken), DURATION);
    }

    // ---------------------------------------------------------------------
    // stake
    // ---------------------------------------------------------------------

    function test_Stake_UpdatesBalancesAndTransfers() public {
        _stake(alice, 100 ether);
        assertEq(staking.balanceOf(alice), 100 ether);
        assertEq(staking.totalSupply(), 100 ether);
        assertEq(stakeToken.balanceOf(address(staking)), 100 ether);
        assertEq(stakeToken.balanceOf(alice), 1_000_000 ether - 100 ether);
    }

    function test_Stake_EmitsStaked() public {
        vm.expectEmit(true, false, false, true, address(staking));
        emit Staked(alice, 100 ether);
        _stake(alice, 100 ether);
    }

    function test_Stake_Accumulates() public {
        _stake(alice, 100 ether);
        _stake(alice, 50 ether);
        _stake(bob, 25 ether);
        assertEq(staking.balanceOf(alice), 150 ether);
        assertEq(staking.totalSupply(), 175 ether);
    }

    function test_Stake_RevertsOnZero() public {
        vm.expectRevert(StakingRewards.ZeroAmount.selector);
        _stake(alice, 0);
    }

    function test_Stake_RevertsWithoutApproval() public {
        address dave = makeAddr("dave");
        stakeToken.mint(dave, 10 ether);
        vm.expectRevert(
            abi.encodeWithSelector(
                IERC20Errors.ERC20InsufficientAllowance.selector, address(staking), 0, 10 ether
            )
        );
        _stake(dave, 10 ether);
    }

    function test_Stake_RevertsOnFeeOnTransferToken() public {
        FeeOnTransferERC20 fee = new FeeOnTransferERC20();
        StakingRewards feePool = new StakingRewards(owner, address(fee), address(rewardToken), DURATION);
        fee.mint(alice, 100 ether);
        vm.startPrank(alice);
        fee.approve(address(feePool), 100 ether);
        vm.expectRevert(
            abi.encodeWithSelector(StakingRewards.FeeOnTransferNotSupported.selector, 100 ether, 99 ether)
        );
        feePool.stake(100 ether);
        vm.stopPrank();
        assertEq(feePool.totalSupply(), 0);
    }

    // ---------------------------------------------------------------------
    // withdraw
    // ---------------------------------------------------------------------

    function test_Withdraw_Partial() public {
        _stake(alice, 100 ether);
        vm.prank(alice);
        staking.withdraw(40 ether);
        assertEq(staking.balanceOf(alice), 60 ether);
        assertEq(staking.totalSupply(), 60 ether);
        assertEq(stakeToken.balanceOf(alice), 1_000_000 ether - 60 ether);
    }

    function test_Withdraw_EmitsWithdrawn() public {
        _stake(alice, 100 ether);
        vm.expectEmit(true, false, false, true, address(staking));
        emit Withdrawn(alice, 100 ether);
        vm.prank(alice);
        staking.withdraw(100 ether);
    }

    function test_Withdraw_RevertsOnZero() public {
        _stake(alice, 100 ether);
        vm.expectRevert(StakingRewards.ZeroAmount.selector);
        vm.prank(alice);
        staking.withdraw(0);
    }

    function test_Withdraw_RevertsAboveStake() public {
        _stake(alice, 100 ether);
        vm.expectRevert(
            abi.encodeWithSelector(StakingRewards.InsufficientStake.selector, 101 ether, 100 ether)
        );
        vm.prank(alice);
        staking.withdraw(101 ether);
    }

    function test_Withdraw_CannotTakeOthersStake() public {
        _stake(alice, 100 ether);
        vm.expectRevert(abi.encodeWithSelector(StakingRewards.InsufficientStake.selector, 1, 0));
        vm.prank(bob);
        staking.withdraw(1);
    }

    function test_Withdraw_KeepsEarnedRewards() public {
        _stake(alice, 100 ether);
        _fund(REWARD);
        skip(1 days);
        uint256 earnedBefore = staking.earned(alice);
        vm.prank(alice);
        staking.withdraw(100 ether);
        assertEq(staking.rewards(alice), earnedBefore);
        skip(1 days);
        assertEq(staking.earned(alice), earnedBefore, "no accrual without stake");
    }

    // ---------------------------------------------------------------------
    // getReward / exit
    // ---------------------------------------------------------------------

    function test_GetReward_PaysAndResets() public {
        _stake(alice, 100 ether);
        _fund(REWARD);
        skip(1 days);
        uint256 expected = staking.earned(alice);
        assertGt(expected, 0);

        vm.expectEmit(true, false, false, true, address(staking));
        emit RewardPaid(alice, expected);
        vm.prank(alice);
        staking.getReward();

        assertEq(rewardToken.balanceOf(alice), expected);
        assertEq(staking.rewards(alice), 0);
        assertEq(staking.earned(alice), 0);
        assertEq(staking.totalRewardsPaid(), expected);
    }

    function test_GetReward_NoopWhenNothingEarned() public {
        vm.recordLogs();
        vm.prank(alice);
        staking.getReward();
        assertEq(vm.getRecordedLogs().length, 0);
        assertEq(rewardToken.balanceOf(alice), 0);
    }

    function test_GetReward_TwiceDoesNotDoublePay() public {
        _stake(alice, 100 ether);
        _fund(REWARD);
        skip(1 days);
        vm.startPrank(alice);
        staking.getReward();
        uint256 paid = rewardToken.balanceOf(alice);
        staking.getReward();
        vm.stopPrank();
        assertEq(rewardToken.balanceOf(alice), paid);
    }

    function test_Exit_WithdrawsAndClaims() public {
        _stake(alice, 100 ether);
        _fund(REWARD);
        skip(DURATION);
        uint256 expected = staking.earned(alice);

        vm.expectEmit(true, false, false, true, address(staking));
        emit Withdrawn(alice, 100 ether);
        vm.expectEmit(true, false, false, true, address(staking));
        emit RewardPaid(alice, expected);
        vm.prank(alice);
        staking.exit();

        assertEq(staking.balanceOf(alice), 0);
        assertEq(staking.totalSupply(), 0);
        assertEq(stakeToken.balanceOf(alice), 1_000_000 ether);
        assertEq(rewardToken.balanceOf(alice), expected);
    }

    function test_Exit_WithOnlyRewardsLeft() public {
        _stake(alice, 100 ether);
        _fund(REWARD);
        skip(1 days);
        vm.prank(alice);
        staking.withdraw(100 ether);
        uint256 expected = staking.earned(alice);
        vm.prank(alice);
        staking.exit();
        assertEq(rewardToken.balanceOf(alice), expected);
    }

    function test_Exit_NoopForStranger() public {
        vm.prank(carol);
        staking.exit();
        assertEq(rewardToken.balanceOf(carol), 0);
    }

    // ---------------------------------------------------------------------
    // Reward math
    // ---------------------------------------------------------------------

    function test_Earned_ZeroBeforeFunding() public {
        _stake(alice, 100 ether);
        skip(1 days);
        assertEq(staking.earned(alice), 0);
        assertEq(staking.rewardPerToken(), 0);
    }

    function test_Earned_SingleStakerGetsWholePeriod() public {
        _stake(alice, 100 ether);
        _fund(REWARD);
        skip(DURATION);
        uint256 distributed = _rate(REWARD) * DURATION;
        assertApproxEqAbs(staking.earned(alice), distributed, 1);
        assertLe(staking.earned(alice), REWARD);
        // dust lost to rate rounding: REWARD - rate * DURATION
        assertEq(REWARD - distributed, REWARD % DURATION);
    }

    function test_Earned_ExactRewardPerToken() public {
        _stake(alice, 100 ether);
        _fund(REWARD);
        skip(1 hours);
        uint256 expectedRpt = (1 hours * _rate(REWARD) * 1e18) / 100 ether;
        assertEq(staking.rewardPerToken(), expectedRpt);
        assertEq(staking.earned(alice), (100 ether * expectedRpt) / 1e18);
    }

    function test_Earned_StopsAtPeriodFinish() public {
        _stake(alice, 100 ether);
        _fund(REWARD);
        skip(DURATION);
        uint256 atEnd = staking.earned(alice);
        skip(30 days);
        assertEq(staking.earned(alice), atEnd);
        assertEq(staking.lastTimeRewardApplicable(), staking.periodFinish());
    }

    function test_Earned_EqualStakesSplitEqually() public {
        _stake(alice, 100 ether);
        _stake(bob, 100 ether);
        _fund(REWARD);
        skip(DURATION);
        assertEq(staking.earned(alice), staking.earned(bob));
        assertApproxEqAbs(staking.earned(alice), _rate(REWARD) * DURATION / 2, 1);
    }

    function test_Earned_ProportionalToShare() public {
        _stake(alice, 100 ether);
        _stake(bob, 300 ether);
        _fund(REWARD);
        skip(DURATION);
        uint256 distributed = _rate(REWARD) * DURATION;
        assertApproxEqAbs(staking.earned(alice), distributed / 4, 1);
        assertApproxEqAbs(staking.earned(bob), (distributed * 3) / 4, 1);
    }

    function test_Earned_LateJoinerOnlyEarnsFromJoin() public {
        _stake(alice, 100 ether);
        _fund(REWARD);
        skip(DURATION / 2);
        _stake(bob, 100 ether);
        skip(DURATION / 2);

        uint256 rate = _rate(REWARD);
        uint256 half = DURATION / 2;
        // first half: alice alone; second half: split 50/50
        assertApproxEqAbs(staking.earned(alice), rate * half + (rate * half) / 2, 2);
        assertApproxEqAbs(staking.earned(bob), (rate * half) / 2, 2);
    }

    function test_Earned_StakeTimingWithThreeUsers() public {
        _fund(REWARD);
        uint256 rate = _rate(REWARD);
        _stake(alice, 100 ether); // t=0
        skip(1 days);
        _stake(bob, 100 ether); // t=1d
        skip(1 days);
        _stake(carol, 200 ether); // t=2d
        skip(1 days);

        // day 1: alice 100%; day 2: alice/bob 50/50; day 3: 25/25/50
        uint256 day = rate * 1 days;
        assertApproxEqAbs(staking.earned(alice), day + day / 2 + day / 4, 3);
        assertApproxEqAbs(staking.earned(bob), day / 2 + day / 4, 3);
        assertApproxEqAbs(staking.earned(carol), day / 2, 3);
    }

    function test_Earned_NoStakersMeansNoDistribution() public {
        _fund(REWARD);
        skip(1 days); // nobody staked: these rewards go to no one
        _stake(alice, 100 ether);
        skip(DURATION);
        uint256 rate = _rate(REWARD);
        assertApproxEqAbs(staking.earned(alice), rate * (DURATION - 1 days), 1);
    }

    function test_GetRewardForDuration() public {
        _fund(REWARD);
        assertEq(staking.getRewardForDuration(), _rate(REWARD) * DURATION);
    }

    function test_LastTimeRewardApplicable() public {
        assertEq(staking.lastTimeRewardApplicable(), 0);
        _fund(REWARD);
        assertEq(staking.lastTimeRewardApplicable(), vm.getBlockTimestamp());
        skip(1 days);
        assertEq(staking.lastTimeRewardApplicable(), vm.getBlockTimestamp());
        skip(DURATION);
        assertEq(staking.lastTimeRewardApplicable(), START + DURATION);
    }

    // ---------------------------------------------------------------------
    // notifyRewardAmount
    // ---------------------------------------------------------------------

    function test_Notify_SetsRateAndPeriod() public {
        rewardToken.mint(address(staking), REWARD);
        vm.expectEmit(false, false, false, true, address(staking));
        emit RewardAdded(REWARD, _rate(REWARD), START + DURATION);
        vm.prank(owner);
        staking.notifyRewardAmount(REWARD);

        assertEq(staking.rewardRate(), _rate(REWARD));
        assertEq(staking.periodFinish(), START + DURATION);
        assertEq(staking.lastUpdateTime(), START);
        assertEq(staking.totalRewardsNotified(), REWARD);
        assertEq(staking.rewardsOwed(), REWARD);
    }

    function test_Notify_OnlyOwner() public {
        rewardToken.mint(address(staking), REWARD);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        staking.notifyRewardAmount(REWARD);
    }

    function test_Notify_RevertsOnZeroRate() public {
        rewardToken.mint(address(staking), DURATION - 1);
        vm.expectRevert(StakingRewards.RewardRateZero.selector);
        vm.prank(owner);
        staking.notifyRewardAmount(DURATION - 1);
    }

    function test_Notify_RevertsWhenUnfunded() public {
        rewardToken.mint(address(staking), REWARD - 1);
        vm.expectRevert(
            abi.encodeWithSelector(StakingRewards.InsufficientRewardBalance.selector, REWARD, REWARD - 1)
        );
        vm.prank(owner);
        staking.notifyRewardAmount(REWARD);
    }

    function test_Notify_CannotReuseSameFunds() public {
        _fund(REWARD);
        // the balance already backs the first notify; announcing it again must fail
        vm.expectRevert(
            abi.encodeWithSelector(StakingRewards.InsufficientRewardBalance.selector, 2 * REWARD, REWARD)
        );
        vm.prank(owner);
        staking.notifyRewardAmount(REWARD);
    }

    function test_Notify_RolloverAddsLeftover() public {
        _stake(alice, 100 ether);
        _fund(REWARD);
        uint256 oldRate = staking.rewardRate();
        skip(2 days);

        uint256 leftover = (DURATION - 2 days) * oldRate;
        _fund(REWARD);

        assertEq(staking.rewardRate(), (REWARD + leftover) / DURATION);
        assertEq(staking.periodFinish(), block.timestamp + DURATION);
        assertApproxEqAbs(staking.earned(alice), oldRate * 2 days, 1, "earned before rollover is kept");
    }

    function test_Notify_RolloverTotalPayoutBounded() public {
        _stake(alice, 100 ether);
        _fund(REWARD);
        skip(3 days);
        _fund(REWARD);
        skip(DURATION);
        vm.prank(alice);
        staking.getReward();
        assertLe(rewardToken.balanceOf(alice), 2 * REWARD);
        assertApproxEqAbs(rewardToken.balanceOf(alice), 2 * REWARD, 2 * DURATION);
    }

    function test_Notify_NewPeriodAfterFinish() public {
        _stake(alice, 100 ether);
        _fund(REWARD);
        skip(DURATION + 1 days); // one idle day after the end
        _fund(2 * REWARD);
        assertEq(staking.rewardRate(), _rate(2 * REWARD));
        skip(DURATION);
        assertApproxEqAbs(staking.earned(alice), _rate(REWARD) * DURATION + _rate(2 * REWARD) * DURATION, 2);
    }

    // ---------------------------------------------------------------------
    // setRewardsDuration
    // ---------------------------------------------------------------------

    function test_SetDuration_BeforeAnyPeriod() public {
        vm.expectEmit(false, false, false, true, address(staking));
        emit RewardsDurationUpdated(30 days);
        vm.prank(owner);
        staking.setRewardsDuration(30 days);
        assertEq(staking.rewardsDuration(), 30 days);
    }

    function test_SetDuration_RevertsDuringPeriod() public {
        _fund(REWARD);
        vm.expectRevert(abi.encodeWithSelector(StakingRewards.RewardPeriodActive.selector, START + DURATION));
        vm.prank(owner);
        staking.setRewardsDuration(30 days);
    }

    function test_SetDuration_RevertsAtExactFinish() public {
        _fund(REWARD);
        vm.warp(START + DURATION);
        vm.expectRevert(abi.encodeWithSelector(StakingRewards.RewardPeriodActive.selector, START + DURATION));
        vm.prank(owner);
        staking.setRewardsDuration(30 days);
    }

    function test_SetDuration_AfterPeriodEnds() public {
        _fund(REWARD);
        vm.warp(START + DURATION + 1);
        vm.prank(owner);
        staking.setRewardsDuration(30 days);
        _fund(REWARD);
        assertEq(staking.rewardRate(), REWARD / 30 days);
        assertEq(staking.periodFinish(), block.timestamp + 30 days);
    }

    function test_SetDuration_RevertsOnZero() public {
        vm.expectRevert(StakingRewards.ZeroAmount.selector);
        vm.prank(owner);
        staking.setRewardsDuration(0);
    }

    function test_SetDuration_OnlyOwner() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        staking.setRewardsDuration(1 days);
    }

    // ---------------------------------------------------------------------
    // recoverERC20
    // ---------------------------------------------------------------------

    function test_Recover_ForeignToken() public {
        MockERC20 other = new MockERC20("Other", "OTH");
        other.mint(address(staking), 5 ether);
        vm.expectEmit(true, false, false, true, address(staking));
        emit Recovered(address(other), 5 ether);
        vm.prank(owner);
        staking.recoverERC20(address(other), 5 ether);
        assertEq(other.balanceOf(owner), 5 ether);
    }

    function test_Recover_StakingTokenOnlySurplus() public {
        _stake(alice, 100 ether);
        stakeToken.mint(address(staking), 3 ether); // sent by mistake
        vm.expectRevert(
            abi.encodeWithSelector(
                StakingRewards.InsufficientRecoverable.selector, address(stakeToken), 3 ether + 1, 3 ether
            )
        );
        vm.prank(owner);
        staking.recoverERC20(address(stakeToken), 3 ether + 1);

        vm.prank(owner);
        staking.recoverERC20(address(stakeToken), 3 ether);
        assertEq(stakeToken.balanceOf(address(staking)), staking.totalSupply());
    }

    function test_Recover_RewardTokenOnlySurplus() public {
        _stake(alice, 100 ether);
        _fund(REWARD);
        rewardToken.mint(address(staking), 1 ether); // extra, not notified
        vm.expectRevert(
            abi.encodeWithSelector(
                StakingRewards.InsufficientRecoverable.selector, address(rewardToken), 1 ether + 1, 1 ether
            )
        );
        vm.prank(owner);
        staking.recoverERC20(address(rewardToken), 1 ether + 1);

        vm.prank(owner);
        staking.recoverERC20(address(rewardToken), 1 ether);

        skip(DURATION);
        vm.prank(alice);
        staking.getReward(); // users can still be paid in full
        assertApproxEqAbs(rewardToken.balanceOf(alice), _rate(REWARD) * DURATION, 1);
    }

    function test_Recover_RevertsWhenNothingSpare() public {
        _stake(alice, 100 ether);
        vm.expectRevert(
            abi.encodeWithSelector(StakingRewards.InsufficientRecoverable.selector, address(stakeToken), 1, 0)
        );
        vm.prank(owner);
        staking.recoverERC20(address(stakeToken), 1);
    }

    function test_Recover_OnlyOwner() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        staking.recoverERC20(address(rewardToken), 0);
    }

    // ---------------------------------------------------------------------
    // Ownership & security
    // ---------------------------------------------------------------------

    function test_TransferOwnership() public {
        vm.prank(owner);
        staking.transferOwnership(alice);
        assertEq(staking.owner(), alice);
        rewardToken.mint(address(staking), REWARD);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
        vm.prank(owner);
        staking.notifyRewardAmount(REWARD);
    }

    function test_Reentrancy_ClaimDuringPayoutReverts() public {
        ReentrantERC20 hookToken = new ReentrantERC20();
        StakingRewards pool = new StakingRewards(owner, address(stakeToken), address(hookToken), DURATION);
        ReentrantClaimer attacker = new ReentrantClaimer(pool);
        hookToken.setHook(address(attacker));

        stakeToken.mint(address(attacker), 100 ether);
        attacker.stake(100 ether);
        hookToken.mint(address(pool), REWARD);
        vm.prank(owner);
        pool.notifyRewardAmount(REWARD);
        skip(1 days);

        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        attacker.claim();
        assertEq(hookToken.balanceOf(address(attacker)), 0);
    }

    // ---------------------------------------------------------------------
    // Fuzz
    // ---------------------------------------------------------------------

    function testFuzz_StakeWithdrawRoundTrip(uint256 amount) public {
        amount = bound(amount, 1, 1_000_000 ether);
        _stake(alice, amount);
        vm.prank(alice);
        staking.withdraw(amount);
        assertEq(stakeToken.balanceOf(alice), 1_000_000 ether);
        assertEq(staking.totalSupply(), 0);
    }

    function testFuzz_SingleStakerEarnings(uint256 amount, uint256 reward, uint256 elapsed) public {
        amount = bound(amount, 1, 1_000_000 ether);
        reward = bound(reward, DURATION, 1e30);
        elapsed = bound(elapsed, 0, 2 * DURATION);

        _stake(alice, amount);
        _fund(reward);
        skip(elapsed);

        uint256 effective = elapsed < DURATION ? elapsed : DURATION;
        uint256 ideal = staking.rewardRate() * effective;
        uint256 got = staking.earned(alice);
        assertLe(got, ideal, "never more than streamed");
        assertLe(got, reward, "never more than funded");
        // rounding loss is at most amount/1e18 + 1 wei
        assertApproxEqAbs(got, ideal, amount / 1e18 + 1);
    }

    function testFuzz_ProportionalSplit(uint256 a, uint256 b, uint256 reward) public {
        a = bound(a, 1 ether, 1_000_000 ether);
        b = bound(b, 1 ether, 1_000_000 ether);
        reward = bound(reward, DURATION, 1e27);
        _stake(alice, a);
        _stake(bob, b);
        _fund(reward);
        skip(DURATION);

        uint256 ea = staking.earned(alice);
        uint256 eb = staking.earned(bob);
        uint256 distributed = staking.rewardRate() * DURATION;
        assertLe(ea + eb, distributed);
        // ea / eb == a / b  (cross-multiplied, with rounding tolerance)
        // each earned() loses at most stake/1e18 + 1 wei to rounding
        assertApproxEqAbs(ea * b, eb * a, (a / 1e18 + 1) * b + (b / 1e18 + 1) * a);
    }

    function testFuzz_TotalPaidNeverExceedsFunded(
        uint256 a,
        uint256 b,
        uint256 reward,
        uint256 t1,
        uint256 t2,
        uint256 t3
    ) public {
        a = bound(a, 1, 1_000_000 ether);
        b = bound(b, 1, 1_000_000 ether);
        reward = bound(reward, DURATION, 1e30);
        t1 = bound(t1, 0, DURATION);
        t2 = bound(t2, 0, DURATION);
        t3 = bound(t3, 0, 2 * DURATION);

        _fund(reward);
        _stake(alice, a);
        skip(t1);
        _stake(bob, b);
        skip(t2);
        vm.prank(alice);
        staking.withdraw(a);
        skip(t3);
        vm.prank(alice);
        staking.getReward();
        vm.prank(bob);
        staking.exit();

        uint256 paid = rewardToken.balanceOf(alice) + rewardToken.balanceOf(bob);
        assertEq(paid, staking.totalRewardsPaid());
        assertLe(paid, reward);
        assertGe(rewardToken.balanceOf(address(staking)), staking.rewardsOwed());
    }

    function testFuzz_NotifyRevertsIfUnderfunded(uint256 reward, uint256 funded) public {
        reward = bound(reward, DURATION, 1e30);
        funded = bound(funded, 0, reward - 1);
        rewardToken.mint(address(staking), funded);
        vm.expectRevert(
            abi.encodeWithSelector(StakingRewards.InsufficientRewardBalance.selector, reward, funded)
        );
        vm.prank(owner);
        staking.notifyRewardAmount(reward);
    }
}
