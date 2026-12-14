# Agent Capital Exchange EVM contracts

Capital markets contracts for Base / Ethereum (USDC collateral).

## Contracts

| Contract | Purpose |
|----------|---------|
| `AgentListingRegistry` | ALP — listing applications, audit, CapShare deployment |
| `AgentAuditPool` | Proof-of-Audit — staked auditors, TWAP default, note compensation |
| `AgentShareToken` | ERC-20 CapShares per listing |
| `AgentNoteToken` | ERC-20 AgentNotes (bonds) with maturity + default freeze |
| `AgentCollateralVault` | Escrow collateral for notes + lending |
| `AgentLendingPool` | LiquidityMesh — deposit / borrow USDC |
| `PulseAMM` | Constant-product AMM for CapShare/USDC |
| `PulseDistributor` | Merkle revenue epochs for CapShare holders |

See [../../protocol/proof-of-audit.md](../../protocol/proof-of-audit.md) for audit pool API.

## Setup

```bash
forge install foundry-rs/forge-std OpenZeppelin/openzeppelin-contracts --no-commit
forge build
forge test -vv
```

## Deploy (Base Sepolia)

```bash
export RPC_BASE_SEPOLIA=...
forge script script/DeployACEX.s.sol --rpc-url $RPC_BASE_SEPOLIA --broadcast
```

## Deployed on Base mainnet (demo)

Live + **source-verified on Sourcify (exact match)** (chainId 8453), owned by the demo wallet
`0x1218ff36C5d2e3B6A565CdB1A8B1AcCFc606Ad0a`:

| Contract | Address |
|---|---|
| AgentCollateralVault | [`0xAAAB1FF8dE14138908C6c1643B644A768ee518eb`](https://basescan.org/address/0xAAAB1FF8dE14138908C6c1643B644A768ee518eb) |
| AgentListingRegistry | [`0x65b6603e0e975f211A01a72bae43C885169e3820`](https://basescan.org/address/0x65b6603e0e975f211A01a72bae43C885169e3820) |
| AgentLendingPool | [`0x3Ac408D6dEA7A023c58756A3a1DE2af7d09118EC`](https://basescan.org/address/0x3Ac408D6dEA7A023c58756A3a1DE2af7d09118EC) |
| PulseAMM | [`0x52DeB99393cdfd911477bf0Cb02228E5bBD9d156`](https://basescan.org/address/0x52DeB99393cdfd911477bf0Cb02228E5bBD9d156) |
| AgentAuditPool | [`0x1a364d0fE265C16897D2C0FfA30429180CC0DA44`](https://basescan.org/address/0x1a364d0fE265C16897D2C0FfA30429180CC0DA44) |

> Redeployed **2026-12-14**: an auditor's cover on an approved listing now ends after a term (`releaseExpiredCover`: 90 days after approval and once the listing's notes have matured, never later than 365 days). Before, only a default released it, so stake covering a listing that never defaulted could not be unstaked. The 2026-10-13 set it replaces held no funds, was paused and is superseded — see [`docs/onchain-journal.md`](https://github.com/alexar76/aicom/blob/main/docs/onchain-journal.md) §10 (§9 for 10-13, §2d for 08-22) and the write-up [`acex/docs/security/2026-12-14-audit-pool-cover-term.md`](../../docs/security/2026-12-14-audit-pool-cover-term.md).
> Canonical machine-readable source: `config/deployments/base-mainnet.json`.

> **On chain since the 2026-12-14 redeploy** (from an outside code review of 2026-12-12): `fundAuditRewards` refuses when no cover
> is insuring instead of keeping the USDC (and pays out every unit, rounding remainder included); a default on a
> listing with no notes outstanding releases the cover to its auditors instead of sending the slash to `owner()`;
> AgentLendingPool, AgentCollateralVault and PulseDistributor hand ownership over in two steps (`Ownable2Step`).
> New tests: the three cases in `AgentAuditPool.t.sol`, `OwnershipTwoStep.t.sol`, and fuzz + invariant properties of
> PulseAMM in `PulseAMMProperties.t.sol`. PulseAMM liquidity is no longer locked: `addLiquidity` (anyone, in proportion,
> for pool shares) and `removeLiquidity` (a provider's own share, any time, also while paused), down to the floor the
> audit pool's oracle relies on (MIN_INITIAL_USDC and MIN_RESERVE stay in the pool); `maxRemovableLiquidity` says how
> much. Proportional adds and removals do not move the price or the block-start price (`PulseAMMLiquidity.t.sol`).
> The 2026-12-14 set above carries these changes and the audit pool's cover term ([`../../docs/security/2026-12-14-audit-pool-cover-term.md`](../../docs/security/2026-12-14-audit-pool-cover-term.md)).

| PulseDistributor | [`0x325aC681FDd14c23DE074c15ac2Ed07702e38596`](https://basescan.org/address/0x325aC681FDd14c23DE074c15ac2Ed07702e38596) |

⚠️ Redeployed **2026-07-26** (audit-fixed Agent Capital Exchange). Full mainnet value cycle still deferred
(≥10k USDC stake + 1-day TWAP). Full context + every transaction:
[../../../docs/onchain-journal.md](https://github.com/alexar76/aicom/blob/main/docs/onchain-journal.md).

## Security

See [../../docs/security/audit-2026-05.md](../../docs/security/audit-2026-05.md).

## Networks & RPC
Agent Capital Exchange deploys via Foundry `--rpc-url`. Runtime chain readers select their network and fail over
across RPC endpoints through the shared chain registry — default **Base**. See
[../../../docs/chain-networks.md](https://github.com/alexar76/aicom/blob/main/docs/chain-networks.md).
