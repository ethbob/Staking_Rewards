// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title StakingRewards
/// @author Michael (ethbob)
/// @notice Stake `stakingToken`, earn `rewardsToken` streamed linearly over a fixed reward period.
///         Every staker earns in proportion to their share of the pool and the time they stay in it.
/// @dev Reward accounting uses the "reward per token" accumulator pattern popularised by Synthetix:
///
///      rewardPerToken = rewardPerTokenStored
///                       + (lastTimeRewardApplicable - lastUpdateTime) * rewardRate * 1e18 / totalSupply
///      earned(user)   = balance(user) * (rewardPerToken - userRewardPerTokenPaid(user)) / 1e18 + rewards(user)
///
///      The accumulator is checkpointed (`_updateReward`) before ANY change to balances, totalSupply or
///      rewardRate, so every interval of time is priced with the balances actually staked during it.
///      All divisions round down, i.e. in favour of the protocol: total paid can never exceed total funded.
///
///      Supported tokens: standard ERC-20s. Fee-on-transfer staking tokens are rejected on `stake`
///      (balance-diff check). Rebasing tokens are NOT supported: their balances change without a transfer,
///      which breaks the `contract balance >= totalSupply` accounting. Staking and rewards token must differ.
contract StakingRewards is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @dev Fixed-point scale for `rewardPerToken`, so a small rate divided by a large supply keeps precision.
    uint256 private constant PRECISION = 1e18;

    /// @notice Token users deposit.
    IERC20 public immutable stakingToken;
    /// @notice Token paid out as rewards.
    IERC20 public immutable rewardsToken;

    /// @notice Timestamp at which the current reward period ends.
    uint256 public periodFinish;
    /// @notice Reward tokens distributed per second across all stakers.
    uint256 public rewardRate;
    /// @notice Length of a reward period in seconds.
    uint256 public rewardsDuration;
    /// @notice Last time the reward accumulator was checkpointed.
    uint256 public lastUpdateTime;
    /// @notice Accumulated reward per staked token (scaled by 1e18) as of `lastUpdateTime`.
    uint256 public rewardPerTokenStored;

    /// @notice Total reward tokens ever committed through `notifyRewardAmount`.
    uint256 public totalRewardsNotified;
    /// @notice Total reward tokens ever paid out to stakers.
    uint256 public totalRewardsPaid;

    /// @notice `rewardPerToken` value at the account's last checkpoint.
    mapping(address account => uint256) public userRewardPerTokenPaid;
    /// @notice Rewards earned by the account up to its last checkpoint and not yet claimed.
    mapping(address account => uint256) public rewards;

    uint256 private _totalSupply;
    mapping(address account => uint256) private _balances;

    // ---------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------

    /// @notice A token address passed to the constructor is zero.
    error ZeroAddress();
    /// @notice Staking and rewards token are the same contract.
    error SameToken();
    /// @notice Amount or duration must be greater than zero.
    error ZeroAmount();
    /// @notice The caller tries to withdraw more than they staked.
    error InsufficientStake(uint256 requested, uint256 staked);
    /// @notice The contract received a different amount than `stake` asked for (fee-on-transfer token).
    error FeeOnTransferNotSupported(uint256 expected, uint256 received);
    /// @notice `notifyRewardAmount` would produce a reward rate of zero.
    error RewardRateZero();
    /// @notice The contract does not hold enough reward tokens to cover what is owed plus the new reward.
    error InsufficientRewardBalance(uint256 required, uint256 available);
    /// @notice The reward duration can only change after the current period has finished.
    error RewardPeriodActive(uint256 periodFinish);
    /// @notice The owner tries to recover more of a token than the surplus not owed to users.
    error InsufficientRecoverable(address token, uint256 requested, uint256 available);

    // ---------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------

    /// @notice Emitted when `user` stakes `amount`.
    event Staked(address indexed user, uint256 amount);
    /// @notice Emitted when `user` withdraws `amount` of their stake.
    event Withdrawn(address indexed user, uint256 amount);
    /// @notice Emitted when `user` claims `reward`.
    event RewardPaid(address indexed user, uint256 reward);
    /// @notice Emitted when the owner funds a reward period.
    event RewardAdded(uint256 reward, uint256 rewardRate, uint256 periodFinish);
    /// @notice Emitted when the reward duration is set.
    event RewardsDurationUpdated(uint256 newDuration);
    /// @notice Emitted when the owner recovers surplus tokens.
    event Recovered(address indexed token, uint256 amount);

    // ---------------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------------

    /// @param initialOwner Address allowed to fund rewards and manage the contract (e.g. a multisig).
    /// @param stakingToken_ Token users stake.
    /// @param rewardsToken_ Token paid as rewards; must differ from `stakingToken_`.
    /// @param rewardsDuration_ Length of each reward period in seconds.
    constructor(address initialOwner, address stakingToken_, address rewardsToken_, uint256 rewardsDuration_)
        Ownable(initialOwner)
    {
        if (stakingToken_ == address(0) || rewardsToken_ == address(0)) revert ZeroAddress();
        if (stakingToken_ == rewardsToken_) revert SameToken();
        if (rewardsDuration_ == 0) revert ZeroAmount();
        stakingToken = IERC20(stakingToken_);
        rewardsToken = IERC20(rewardsToken_);
        rewardsDuration = rewardsDuration_;
        emit RewardsDurationUpdated(rewardsDuration_);
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    /// @notice Total amount of `stakingToken` staked.
    function totalSupply() external view returns (uint256) {
        return _totalSupply;
    }

    /// @notice Amount staked by `account`.
    function balanceOf(address account) external view returns (uint256) {
        return _balances[account];
    }

    /// @notice Rewards stop accruing at `periodFinish`.
    /// @return The current timestamp, capped at the end of the reward period.
    function lastTimeRewardApplicable() public view returns (uint256) {
        return block.timestamp < periodFinish ? block.timestamp : periodFinish;
    }

    /// @notice Cumulative reward per staked token, scaled by 1e18.
    /// @dev While nothing is staked the accumulator does not move: rewards for that time go to nobody.
    function rewardPerToken() public view returns (uint256) {
        if (_totalSupply == 0) return rewardPerTokenStored;
        return rewardPerTokenStored + ((lastTimeRewardApplicable() - lastUpdateTime) * rewardRate * PRECISION)
            / _totalSupply;
    }

    /// @notice Rewards `account` can claim right now.
    function earned(address account) public view returns (uint256) {
        return (_balances[account] * (rewardPerToken() - userRewardPerTokenPaid[account])) / PRECISION
            + rewards[account];
    }

    /// @notice Total rewards distributed over one full period at the current rate.
    function getRewardForDuration() external view returns (uint256) {
        return rewardRate * rewardsDuration;
    }

    /// @notice Reward tokens committed to stakers and not yet paid (an upper bound on what users can claim).
    function rewardsOwed() public view returns (uint256) {
        return totalRewardsNotified - totalRewardsPaid;
    }

    // ---------------------------------------------------------------------
    // User actions
    // ---------------------------------------------------------------------

    /// @notice Stake `amount` of `stakingToken`. Requires a prior `approve`.
    /// @dev Effects first, then the transfer. The balance-diff check reverts the whole call for
    ///      fee-on-transfer tokens, so the contract never credits tokens it did not receive.
    function stake(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        _updateReward(msg.sender);

        _totalSupply += amount;
        _balances[msg.sender] += amount;

        uint256 balanceBefore = stakingToken.balanceOf(address(this));
        stakingToken.safeTransferFrom(msg.sender, address(this), amount);
        uint256 received = stakingToken.balanceOf(address(this)) - balanceBefore;
        if (received != amount) revert FeeOnTransferNotSupported(amount, received);

        emit Staked(msg.sender, amount);
    }

    /// @notice Withdraw `amount` of your stake. Earned rewards stay claimable.
    function withdraw(uint256 amount) external nonReentrant {
        _updateReward(msg.sender);
        _withdraw(msg.sender, amount);
    }

    /// @notice Claim all earned rewards. Does nothing if there is nothing to claim.
    function getReward() external nonReentrant {
        _updateReward(msg.sender);
        _getReward(msg.sender);
    }

    /// @notice Withdraw the whole stake and claim all rewards in one transaction.
    function exit() external nonReentrant {
        _updateReward(msg.sender);
        uint256 staked = _balances[msg.sender];
        if (staked > 0) _withdraw(msg.sender, staked);
        _getReward(msg.sender);
    }

    // ---------------------------------------------------------------------
    // Owner actions
    // ---------------------------------------------------------------------

    /// @notice Start a new reward period (or extend the running one) distributing `reward` over
    ///         `rewardsDuration`. The undistributed remainder of a running period is rolled into the new one.
    /// @dev Push model: the owner transfers `reward` to this contract first, then calls this function.
    ///      Solvency check: everything already owed plus `reward` must be covered by the contract's balance,
    ///      which also guarantees `rewardRate * rewardsDuration <= balance`.
    /// @param reward Amount of `rewardsToken` to add.
    function notifyRewardAmount(uint256 reward) external onlyOwner {
        _updateReward(address(0));

        uint256 newRate;
        if (block.timestamp >= periodFinish) {
            newRate = reward / rewardsDuration;
        } else {
            uint256 leftover = (periodFinish - block.timestamp) * rewardRate;
            newRate = (reward + leftover) / rewardsDuration;
        }
        if (newRate == 0) revert RewardRateZero();

        uint256 required = rewardsOwed() + reward;
        uint256 available = rewardsToken.balanceOf(address(this));
        if (required > available) revert InsufficientRewardBalance(required, available);

        uint256 finish = block.timestamp + rewardsDuration;
        rewardRate = newRate;
        totalRewardsNotified += reward;
        lastUpdateTime = block.timestamp;
        periodFinish = finish;

        emit RewardAdded(reward, newRate, finish);
    }

    /// @notice Change the length of future reward periods. Only allowed once the current period has ended,
    ///         otherwise the rate promised for the running period would silently change.
    function setRewardsDuration(uint256 newDuration) external onlyOwner {
        if (block.timestamp <= periodFinish) revert RewardPeriodActive(periodFinish);
        if (newDuration == 0) revert ZeroAmount();
        rewardsDuration = newDuration;
        emit RewardsDurationUpdated(newDuration);
    }

    /// @notice Recover tokens sent here by mistake. For the staking and rewards token only the surplus
    ///         above what is owed to users can be taken, so the owner can never touch user funds.
    /// @param token Token to recover.
    /// @param amount Amount sent to the owner.
    function recoverERC20(address token, uint256 amount) external onlyOwner {
        uint256 balance = IERC20(token).balanceOf(address(this));
        uint256 reserved = 0;
        if (token == address(stakingToken)) reserved = _totalSupply;
        else if (token == address(rewardsToken)) reserved = rewardsOwed();

        uint256 available = balance > reserved ? balance - reserved : 0;
        if (amount > available) revert InsufficientRecoverable(token, amount, available);

        IERC20(token).safeTransfer(owner(), amount);
        emit Recovered(token, amount);
    }

    // ---------------------------------------------------------------------
    // Internal
    // ---------------------------------------------------------------------

    /// @dev Checkpoint the global accumulator and, if `account` is non-zero, the account's earned rewards.
    ///      Must run before any change to balances, totalSupply or rewardRate.
    function _updateReward(address account) private {
        uint256 rpt = rewardPerToken();
        rewardPerTokenStored = rpt;
        lastUpdateTime = lastTimeRewardApplicable();
        if (account != address(0)) {
            rewards[account] = earned(account);
            userRewardPerTokenPaid[account] = rpt;
        }
    }

    /// @dev Assumes `_updateReward(account)` already ran. Checks-Effects-Interactions.
    function _withdraw(address account, uint256 amount) private {
        if (amount == 0) revert ZeroAmount();
        uint256 staked = _balances[account];
        if (amount > staked) revert InsufficientStake(amount, staked);

        unchecked {
            _balances[account] = staked - amount; // amount <= staked, checked above
            _totalSupply -= amount; // _totalSupply >= _balances[account] >= amount
        }

        stakingToken.safeTransfer(account, amount);
        emit Withdrawn(account, amount);
    }

    /// @dev Assumes `_updateReward(account)` already ran. No-op when nothing is earned.
    function _getReward(address account) private {
        uint256 reward = rewards[account];
        if (reward == 0) return;

        rewards[account] = 0;
        totalRewardsPaid += reward;

        rewardsToken.safeTransfer(account, reward);
        emit RewardPaid(account, reward);
    }
}
