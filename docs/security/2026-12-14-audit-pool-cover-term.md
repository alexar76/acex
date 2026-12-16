# AgentAuditPool: an auditor's cover could stay locked forever (2026-12-14)

**Status:** fixed in source (d2ac354ac) and redeployed on Base the same day. Nobody was harmed: no deployed pool held
any stake.
**Reported by:** [M1sh](https://x.com/M1sh21xl) (Discord), 2026-12-14 12:34 UTC, with a proof of concept that was offered but not needed. We
reproduced the issue ourselves.
**Severity:** medium. An auditor's stake could be frozen with no time limit. No funds could be taken by anyone.
**Issue:** _(link added once the tracking issue is open)_

## What was wrong

An auditor stakes USDC in `AgentAuditPool` and covers a listing while it waits for approval
(`coverListing`). The covered amount becomes `lockedStake`, and `unstake()` only pays out free stake.

When the registry approved the listing, `onListingApproved` turned every open cover into an insuring cover. After
that, only two paths gave the stake back:

- `onListingRejected` releases the cover, but `AgentListingRegistry.rejectListing` refuses a listing that is
  already approved;
- a default (`triggerDefault` or `triggerNoteDefault`) releases or slashes the cover, but only a CapShare drawdown
  of 50% or more, a baseline that was never established, or the owner's note-default path triggers it.

A listing that was approved and simply did well never defaulted. Its auditors' cover stayed insuring with no end
date, so `unstake()` of that stake reverted with `InsufficientFreeStake` forever. A year after approval
`lockedStake` was unchanged. The 2026-10-13 source reproduced this; the regression test is
`test_report_cover_stays_locked_until_the_term_ends`.

## The fix

The cover now has a term. `releaseExpiredCover(listingId)` ends an approved listing's cover and returns the
covered amount to the auditors as free stake. Anyone may call it, and it moves no funds; the auditors withdraw with
`unstake()` as usual. It succeeds only when all of the following hold:

- the listing is approved and has not defaulted;
- `COVER_TERM` (90 days) has passed since approval;
- the listing's notes, if it issued any, have matured, because the cover protects their holders until then;
- something is still insuring.

`MAX_COVER_TERM` (365 days) bounds the wait for maturity. A note with a far maturity cannot lock an auditor for
longer than a year after approval. After that, note holders rely on the notes' full collateral alone.

`COVER_TERM` is longer than `BASELINE_CAPTURE_WINDOW` (30 days). The "baseline never established" default
therefore stays reachable while the cover runs.

Tests: `acex/contracts/evm/test/AgentAuditPoolCoverTerm.t.sol` adds 5 tests:

- the report;
- release after the term, then unstake;
- unmatured notes keep the cover;
- the 365-day bound;
- defaulted or unapproved listings.

The whole Foundry suite passes: 108 tests.

## On chain (Base)

The pool is not upgradeable, and its registry and vault take their wiring once. The fix therefore shipped as a
redeploy of the whole Agent Capital Exchange set. All transactions are in
[`docs/onchain-journal.md`](../../../docs/onchain-journal.md) §10.

- **Paused** (`pause()`): the live pool `0xE0C711Ef82F9C97eefBF4C0e715de1b09F8a6160` (2026-10-13) and the older
  `0x86a4A9A85895AA10B5a8A680a7c95F4a2C060Cee` (2026-06-19). Both held 0 USDC.
- **New set**, verified on Sourcify (exact match):

| Contract | Address |
|---|---|
| AgentCollateralVault | `0xAAAB1FF8dE14138908C6c1643B644A768ee518eb` |
| AgentListingRegistry | `0x65b6603e0e975f211A01a72bae43C885169e3820` |
| AgentLendingPool | `0x3Ac408D6dEA7A023c58756A3a1DE2af7d09118EC` |
| PulseAMM | `0x52DeB99393cdfd911477bf0Cb02228E5bBD9d156` |
| AgentAuditPool | `0x1a364d0fE265C16897D2C0FfA30429180CC0DA44` |

Agent Capital Exchange on Base remains a demo: deployed, wired and verified, not value-tested.
