# StakingRewards — Synthetix-style ERC-20 staking

[![Tests](https://github.com/ethbob/Staking_Rewards/actions/workflows/test.yml/badge.svg)](https://github.com/ethbob/Staking_Rewards/actions/workflows/test.yml)
![Solidity](https://img.shields.io/badge/Solidity-0.8.24-363636?logo=solidity)
![Foundry](https://img.shields.io/badge/Built%20with-Foundry-FFDB1C)
![Coverage](https://img.shields.io/badge/coverage-100%25-brightgreen)

Stake an ERC-20, earn another ERC-20 streamed linearly over a reward period. Each staker earns in proportion
to **their share of the pool** and **the time they stay in it** — the same accounting model used by
Synthetix `StakingRewards` and countless DeFi farms, written from scratch on top of OpenZeppelin primitives
(`Ownable`, `ReentrancyGuard`, `SafeERC20`).

The goal of the project is to show the reward math, the ordering rules that keep it correct, and how to
prove it with unit, fuzz and invariant tests.

## Features

| | |
|---|---|
| **Stake / withdraw** | `stake`, `withdraw`, `exit` (withdraw all + claim), `getReward` |
| **Linear rewards** | Owner funds a period with `notifyRewardAmount`; rewards stream at `rewardRate` tokens/second |
| **Rollover** | Funding during an active period rolls the undistributed remainder into a new period |
| **Solvency check** | `notifyRewardAmount` reverts unless the contract holds everything already owed + the new reward |
| **Safe duration changes** | `setRewardsDuration` only after the current period ends |
| **Safe token recovery** | `recoverERC20` can only take the *surplus* of the staking / reward token, never user funds |
| **Fee-on-transfer guard** | `stake` checks the received balance diff and rejects tokens that take a fee |
| **Custom errors & events** | Every revert path has a typed error; every state change emits an event |

## How the reward math works

Paying every staker every second would cost unbounded gas. Instead the contract keeps one global
accumulator — *how many reward tokens one staked token has earned since the start*:

```
rewardPerToken = rewardPerTokenStored
               + (lastTimeRewardApplicable − lastUpdateTime) × rewardRate × 1e18 / totalSupply

earned(user)   = balance(user) × (rewardPerToken − userRewardPerTokenPaid(user)) / 1e18
               + rewards(user)
```

- `lastTimeRewardApplicable = min(block.timestamp, periodFinish)` — rewards stop at the end of the period.
- `userRewardPerTokenPaid[user]` is a snapshot of the accumulator at the user's last action, so the
  difference is exactly what one token earned *while this user held this balance*.
- `rewards[user]` stores what was earned before the last action and not yet claimed.
- `1e18` is fixed-point scaling: with a large `totalSupply` the per-token increment would otherwise round to 0.

**The ordering rule.** Before *any* change to a balance, `totalSupply` or `rewardRate`, the contract runs
`_updateReward(account)`: it checkpoints the accumulator and the user's `earned`. This way every interval of
time is priced with the balances that actually existed during it. Forgetting the checkpoint (or doing it after
the balance change) lets a user claim rewards for time they were not staked — a classic bug.

Example (7,000 tokens over 7 days → 1,000/day): Alice stakes 100 at day 0, Bob stakes 100 at day 1,
Carol stakes 200 at day 2. Day 1: Alice 100%. Day 2: Alice/Bob 50/50. Day 3: 25/25/50. After 3 days
Alice earned 1,750, Bob 750, Carol 500 — `test_Earned_StakeTimingWithThreeUsers` checks exactly this.

**Rollover.** `notifyRewardAmount(reward)` during an active period computes
`leftover = (periodFinish − now) × rewardRate` and sets `rewardRate = (reward + leftover) / rewardsDuration`,
restarting the period from now.

**Rounding.** Every division rounds down (`rewardRate`, `rewardPerToken`, `earned`), i.e. in favour of the
protocol: the sum of all claims can never exceed what was funded. The dust (`reward % duration` plus a few wei
per user) stays in the contract.

## Architecture

```
src/
  StakingRewards.sol            Staking + reward accounting (Ownable, ReentrancyGuard, SafeERC20)
test/
  StakingRewards.t.sol          57 unit tests + 5 fuzz tests
  StakingRewards.invariant.t.sol  Handler + 4 invariants with ghost variables
  Deploy.t.sol                  Smoke tests for the deploy script
  mocks/MockERC20.sol           Mintable ERC-20 + 1% fee-on-transfer token
  mocks/ReentrantERC20.sol      Token with a transfer hook (ERC-777-like) to hand control to an attacker
  mocks/Attacker.sol            Re-enters getReward() during the payout
script/
  Deploy.s.sol                  Env-driven deployment (mock tokens on Anvil)
```

State is deliberately small: two immutable tokens, five reward variables (`periodFinish`, `rewardRate`,
`rewardsDuration`, `lastUpdateTime`, `rewardPerTokenStored`), two per-user mappings, and two counters
(`totalRewardsNotified`, `totalRewardsPaid`) used for the solvency check and safe token recovery.

## Getting started

```bash
curl -L https://foundry.paradigm.xyz | bash && foundryup

git clone --recursive https://github.com/ethbob/Staking_Rewards.git
cd Staking_Rewards
forge build
forge test -vv
forge coverage --no-match-coverage "(script|test)"
```

## Tests

```
forge test → 65 passing (Foundry counts the invariant suite as one entry)
  57 unit tests  — every function, revert path and event; multi-user proportional rewards; late joiners;
                   empty-pool periods; rollover; duration changes; surplus-only recovery;
                   fee-on-transfer rejection; re-entrancy attack during payout
   2 deploy tests — script on Anvil (mock tokens) and refusal without tokens on another chain
   5 fuzz tests  — 1,000 runs each: stake/withdraw round trip, single-staker earnings vs ideal,
                   proportional split, total paid ≤ funded with random timings, underfunded notify
   4 invariants  — 256 runs × 50 random stake / withdraw / getReward / exit / notify / warp calls
                   (12,800 calls, 0 reverts):
                   • sum of balances == totalSupply
                   • staking-token balance ≥ totalSupply == ghostStaked − ghostWithdrawn
                   • claimed ≤ notified, contract counters == ghost counters
                   • reward balance ≥ rewardsOwed ≥ Σ earned(users)
```

Coverage (`forge coverage`, `src/` only):

| File | Lines | Statements | Branches | Functions |
|---|---|---|---|---|
| `src/StakingRewards.sol` | 100% (97/97) | 100% (116/116) | 100% (25/25) | 100% (18/18) |

## Static analysis (Slither 0.11.6)

`slither src/StakingRewards.sol --filter-paths lib` → **0 high / 0 medium issues**, 7 informational/low results, all reviewed:

| Detector | Result | Verdict |
|---|---|---|
| `incorrect-equality` | `reward == 0`, `newRate == 0` | False positive — zero checks on our own state, not on manipulable balances |
| `timestamp` | `block.timestamp` comparisons (5) | By design — time-based rewards; seconds of validator drift are negligible for multi-day periods |

## Deploy

Configuration comes only from environment variables (see `.env.example`); no keys in code.

```bash
anvil
# Anvil: deploys two mock tokens + StakingRewards
forge script script/Deploy.s.sol --rpc-url http://127.0.0.1:8545 --private-key <first Anvil private key> --broadcast

# Testnet with existing tokens (encrypted keystore, never a raw key):
STAKING_TOKEN=0x... REWARDS_TOKEN=0x... forge script script/Deploy.s.sol \
  --rpc-url $SEPOLIA_RPC_URL --account deployer --broadcast --verify
```

Fund and start a period with `cast`:

```bash
cast send <REWARD_TOKEN> "transfer(address,uint256)" <STAKING> 7000ether --private-key <KEY> --rpc-url http://127.0.0.1:8545
cast send <STAKING> "notifyRewardAmount(uint256)" 7000ether --private-key <KEY> --rpc-url http://127.0.0.1:8545
cast call <STAKING> "rewardRate()(uint256)" --rpc-url http://127.0.0.1:8545
```

## Security considerations

- **Checkpoint before balance changes.** `_updateReward` runs first in `stake`, `withdraw`, `exit`,
  `getReward` and `notifyRewardAmount`.
- **Checks-Effects-Interactions + `nonReentrant`.** State is updated before every token transfer, and all user
  entry points are `nonReentrant`. `test_Reentrancy_ClaimDuringPayoutReverts` uses a token with a transfer hook
  to re-enter `getReward` mid-payout — it reverts with `ReentrancyGuardReentrantCall`.
- **Owner cannot rug users.** `recoverERC20` reserves `totalSupply` of the staking token and `rewardsOwed()` of
  the reward token; only the surplus is recoverable. Covered by unit tests and the solvency invariant.
- **No unfunded promises.** `notifyRewardAmount` requires `rewardsOwed + reward ≤ rewardsToken.balanceOf(this)`,
  so the same tokens cannot be announced twice and the rate is always backed by real balance.
- **SafeERC20** handles tokens that return no bool (USDT-style).
- **Fee-on-transfer tokens** are rejected in `stake` by comparing the balance before/after the transfer.
  **Rebasing tokens are not supported** (their balance changes without transfers, breaking accounting) —
  do not use them as the staking or reward token.
- **Staking token ≠ reward token**, enforced in the constructor, so stake and rewards never share a balance.
- **Timestamp dependence.** Rewards depend on `block.timestamp`; validators can shift it by a few seconds,
  which is negligible for multi-day periods (Foundry lint flags this; accepted by design).
- **Centralisation.** The owner controls funding and duration. In production the owner should be a multisig /
  timelock.
- **Known limitation (shared with Synthetix):** rewards for time when `totalSupply == 0` are not assigned to
  anyone and stay in the contract as part of `rewardsOwed`, so they are not recoverable.

## Design decisions

- **Push funding model** (transfer, then `notifyRewardAmount`) like Synthetix, so funding can come from any
  source (treasury, distributor contract); the solvency check makes it safe.
- **`totalRewardsNotified` / `totalRewardsPaid` counters** instead of Synthetix's
  `rewardRate ≤ balance / duration` check: they give an exact upper bound on obligations, which powers both the
  solvency check and surplus-only recovery of the reward token.
- **Reject fee-on-transfer instead of crediting the received amount.** Crediting the diff is possible, but a
  token whose fee can change makes `withdraw` amounts unpredictable; failing loudly is simpler and safer.
- **`setRewardsDuration` only after `periodFinish`** (strictly after) — changing it mid-period would silently
  change the promised rate.
- **`exit` and `getReward` never revert on zero rewards** — UX: a user can always leave.
- **Plain `Ownable`** to keep the surface small; `Ownable2Step` would be the next step for production.

## What I'd do next

- `stakeWithPermit` (EIP-2612) to skip the separate `approve` transaction.
- `Ownable2Step` + timelock for admin actions; a `Pausable` emergency stop for deposits.
- Let the owner sweep rewards from empty-pool periods (track undistributed time explicitly).
- Multiple reward tokens (Curve-style `MultiRewards`) and boosted rewards (veToken model).
- Gas: pack `periodFinish`/`lastUpdateTime` into one slot (`uint64`), compare with `forge snapshot`.
- Formal checks with Halmos / Certora for the solvency invariant; Slither as a CI job.

## License

MIT
