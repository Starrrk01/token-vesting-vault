# Token Vesting Vault

A single ERC-20 vault that lets a token project vest tokens to many team members, investors and advisors, with a cliff, linear unlock and optional revocation.

## How vesting works

Example: 4,800,000 tokens, 12-month cliff, 48-month total duration.

| Months since `start` | Vested | Note |
|---|---|---|
| 0–11 | 0 | cliff |
| 12 | 1,200,000 | the accrued 12/48 unlocks at once |
| 24 | 2,400,000 | linear |
| 36 | 3,600,000 | linear |
| 48 and later | 4,800,000 | fully vested |

```
t <  start + cliff     -> 0
t >= start + duration  -> total
otherwise              -> total * (t - start) / duration   (rounded down)
```

All times are in seconds. After revocation `t` is frozen at `revokedAt`.

## Usage

1. Deploy `VestingVault(token)`.
2. Transfer tokens to the vault.
3. The owner calls `createSchedule(beneficiary, amount, start, cliff, duration, revocable)`.
4. Anyone calls `release(id)`; tokens always go to the beneficiary.

The beneficiary can move a schedule to another address with `transferSchedule`.

## Tests

Requires [Foundry](https://book.getfoundry.sh/).

```sh
sh setup.sh
forge test
forge coverage
```

20 tests: unit tests, one fuzz test (1,000 runs), a reentrancy attack with a callback token, and two invariants (the vault stays solvent; `totalAllocated` matches the schedules).

Coverage of `src/VestingVault.sol`: 100% lines, 97.8% statements, 89.5% branches, 100% functions.

## Security model

| Role | Can | Cannot |
|---|---|---|
| Owner | create schedules, revoke revocable ones, withdraw unallocated tokens, transfer or renounce ownership | take vested tokens, revoke non-revocable schedules, withdraw promised tokens |
| Beneficiary | transfer their schedule | change its amount or timing |
| Anyone | call `release` | redirect the payment |

**A malicious owner or a stolen owner key** can revoke every revocable schedule, receive all unvested tokens, withdraw everything unallocated (including by creating schedules for their own address) and hand ownership to someone else. Vested tokens and non-revocable schedules remain safe. For production use a multisig, ideally behind a timelock.

**Addressed risks**

- Reentrancy: state is updated before transfers, and state-changing functions use `nonReentrant`.
- Over-promising: a schedule is created only if enough unallocated tokens are in the vault.
- Overflow: Solidity 0.8 checked arithmetic, `uint256` time sums, `Math.mulDiv` for `total * elapsed`.
- Non-standard ERC-20 return values: `SafeERC20`.

**Not addressed**

- A compromised owner key (see above).
- A malicious, pausable, blacklisting or upgradeable token can block or alter payments.
- `block.timestamp` can be influenced slightly by block producers.
- The code has not been audited.

## Known limitations

- Fee-on-transfer tokens are not supported: recipients would receive less than recorded.
- Rebasing tokens are not supported: a negative rebase can leave the vault short.
- `renounceOwnership` permanently disables revocation and withdrawal of unallocated tokens.
- A beneficiary with very many schedules makes `transferSchedule` and `schedulesOf` expensive, possibly beyond the block gas limit.
- `schedulesOf` does not preserve order after a transfer.
- Transferring a schedule to a wrong address cannot be undone by the sender.
