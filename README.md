# BallotPrint

BallotPrint is a Clarity smart contract deployed on the Stacks blockchain that tracks and analyzes the on-chain voting behavior of individual addresses. It produces a quantitative "ballot fingerprint" for each voter by measuring participation frequency, voting-pattern consistency, and democratic engagement recency. These three dimensions are combined into a single composite metric called the Democratic Engagement Depth (DED) score.

---

## Table of Contents

- [Features](#features)
- [Architecture Overview](#architecture-overview)
- [Engagement Scoring Model](#engagement-scoring-model)
- [Contract Functions](#contract-functions)
  - [Voter Registration](#voter-registration)
  - [Proposal Management](#proposal-management)
  - [Voting](#voting)
  - [Finalization](#finalization)
  - [Admin](#admin)
  - [Read-Only: Proposals](#read-only-proposals)
  - [Read-Only: Voter Data](#read-only-voter-data)
  - [Read-Only: Engagement Scores](#read-only-engagement-scores)
- [Error Reference](#error-reference)
- [Constants Reference](#constants-reference)
- [Installation](#installation)
- [Running Tests](#running-tests)
- [Deployment](#deployment)
- [Security Considerations](#security-considerations)

---

## Features

- **Voter registration system** — addresses opt in before participating, enabling permissioned governance patterns
- **On-chain proposal lifecycle** — create, vote on, and finalize proposals entirely within the contract
- **Flexible vote choices** — FOR, AGAINST, and ABSTAIN are all first-class options
- **Block-height-bounded proposals** — voting windows are defined in Stacks blocks for deterministic timing
- **Ballot fingerprinting** — every voter accumulates a persistent record of their voting history
- **Majority-match tracking** — voters can lazily claim whether they voted with the winning outcome after finalization
- **Participation score** — measures how consistently a voter shows up relative to proposals they have seen
- **Consistency score** — measures how often a voter aligns with the majority outcome
- **Recency score** — decays linearly with block distance from the voter's last ballot
- **Democratic Engagement Depth (DED)** — weighted composite of all three scores, ranging from 0 to 100
- **Force-finalization by owner** — the contract deployer can close any proposal immediately if needed

---

## Architecture Overview

The contract is organized around four primary data structures:

| Map | Key | Purpose |
|---|---|---|
| `voter-registry` | `principal` | Tracks registration status and registration block |
| `proposals` | `uint` (proposal ID) | Stores proposal metadata, vote tallies, and finalization state |
| `ballots` | `{ voter, proposal-id }` | Records each individual ballot cast |
| `voter-fingerprint` | `principal` | Accumulates lifetime voting statistics per address |

A monotonically incrementing `proposal-nonce` data variable serves as the proposal ID counter.

The typical lifecycle for a voter is:

1. Call `register-voter` once.
2. Call `create-proposal` (optional) to introduce a governance topic.
3. Call `cast-vote` on any open proposal.
4. After the proposal's end block passes, anyone calls `finalize-proposal`.
5. Each participating voter calls `claim-majority-match` to update their consistency record.
6. Read `get-full-ballot-print` at any time to inspect a voter's current scores.

---

## Engagement Scoring Model

All scores are unsigned integers in the range 0 to 100.

### Participation Score

```
participation = (total-votes / proposals-seen) * 100
```

Measures how often a voter participates relative to the number of finalized proposals they have been credited with seeing (via `claim-majority-match`). Returns 0 before any proposals are seen.

### Consistency Score

```
consistency = (majority-matches / proposals-seen) * 100
```

Measures how frequently the voter sided with the winning outcome. Returns 0 until the voter has participated in at least `MIN-VOTES-FOR-CONSISTENCY` (3) finalized proposals. This threshold prevents noise from small sample sizes.

### Recency Score

```
recency = max(0, 100 - floor((current-block - last-vote-block) / RECENCY-DECAY-UNIT))
```

Starts at 100 immediately after a ballot and decays by 1 point for every 100 blocks of inactivity. The score reaches 0 after 10,000 blocks (~70 days on mainnet). Returns 0 if the voter has never voted.

### Democratic Engagement Depth (DED)

```
DED = (participation * 50 + consistency * 30 + recency * 20) / 100
```

The three weights sum to 100, ensuring the composite score remains in the 0-100 range. Participation is weighted most heavily (50%) because showing up is considered the primary indicator of engagement. Consistency (30%) rewards coherent voting behavior. Recency (20%) penalizes long gaps in activity.

---

## Contract Functions

### Voter Registration

---

#### `register-voter`

Registers the calling address as an active voter and initializes their fingerprint record to zero values. This must be called once before any other voter action.

| Parameter | Type | Description |
|---|---|---|
| — | — | No parameters |

Returns `(ok true)` on success.

Errors: `ERR-ALREADY-REGISTERED` if the caller is already in the registry.

---

#### `deactivate-voter`

Sets the caller's registration status to inactive. An inactive voter cannot cast ballots or create proposals. Historical fingerprint data is preserved.

| Parameter | Type | Description |
|---|---|---|
| — | — | No parameters |

Returns `(ok true)` on success.

Errors: `ERR-NOT-REGISTERED` if the caller has no registration record.

---

#### `reactivate-voter`

Restores an inactive registration to active status, allowing the voter to participate again.

| Parameter | Type | Description |
|---|---|---|
| — | — | No parameters |

Returns `(ok true)` on success.

Errors: `ERR-NOT-REGISTERED` if the caller has no registration record.

---

### Proposal Management

---

#### `create-proposal`

Creates a new proposal. Any registered, active voter may submit a proposal. The voting window opens at the current block height and closes after the specified duration in blocks.

| Parameter | Type | Description |
|---|---|---|
| `title` | `(string-ascii 128)` | Short human-readable title of the proposal |
| `description` | `(string-ascii 512)` | Full description of what is being decided |
| `duration` | `uint` | Number of Stacks blocks the voting window remains open |

Returns `(ok uint)` where the uint is the newly assigned proposal ID.

Errors: `ERR-NOT-REGISTERED` if the caller is unregistered or inactive. `ERR-ZERO-DURATION` if `duration` is `u0`.

---

### Voting

---

#### `cast-vote`

Casts a ballot on an open proposal. Each voter may vote at most once per proposal. The ballot is recorded in the `ballots` map and the proposal's running tallies are updated immediately. The voter's fingerprint is also updated with lifetime vote counts and block timestamps.

| Parameter | Type | Description |
|---|---|---|
| `proposal-id` | `uint` | The ID of the proposal to vote on |
| `choice` | `uint` | `u1` for FOR, `u2` for AGAINST, `u3` for ABSTAIN |

Returns `(ok true)` on success.

Errors: `ERR-NOT-REGISTERED` if the caller is unregistered or inactive. `ERR-PROPOSAL-NOT-FOUND` if the proposal ID does not exist. `ERR-ALREADY-VOTED` if the caller has already voted on this proposal. `ERR-PROPOSAL-CLOSED` if the proposal is not currently open (outside its block window or already finalized). `ERR-INVALID-CHOICE` if the choice value is not 1, 2, or 3.

---

### Finalization

---

#### `finalize-proposal`

Locks a proposal after its voting window has ended. Anyone may call this function. Finalization is required before majority-match claims can be processed.

| Parameter | Type | Description |
|---|---|---|
| `proposal-id` | `uint` | The ID of the proposal to finalize |

Returns `(ok true)` on success.

Errors: `ERR-PROPOSAL-NOT-FOUND` if the proposal ID does not exist. `ERR-PROPOSAL-ACTIVE` if the end block has not yet passed. `ERR-PROPOSAL-CLOSED` if the proposal is already finalized.

---

#### `claim-majority-match`

Called by a voter after a proposal they participated in has been finalized. This function determines whether the voter's choice matched the majority outcome and increments the voter's `majority-matches` and `proposals-seen` counters accordingly. The score update is lazy, meaning it only applies when the voter explicitly calls this function.

| Parameter | Type | Description |
|---|---|---|
| `proposal-id` | `uint` | The ID of a finalized proposal the caller voted on |

Returns `(ok true)` if the voter matched the majority, `(ok false)` if they did not or if the vote was a tie.

Errors: `ERR-PROPOSAL-NOT-FOUND` if the proposal ID does not exist. `ERR-NOT-REGISTERED` if the caller did not vote on this proposal or has no fingerprint. `ERR-PROPOSAL-ACTIVE` if the proposal has not been finalized yet.

---

### Admin

---

#### `admin-finalize-proposal`

Allows the contract owner to immediately finalize any proposal regardless of its current block window. This is intended as an emergency control, for example to close a proposal early in the event of a governance attack.

| Parameter | Type | Description |
|---|---|---|
| `proposal-id` | `uint` | The ID of the proposal to force-finalize |

Returns `(ok true)` on success.

Errors: `ERR-NOT-OWNER` if the caller is not the contract deployer. `ERR-PROPOSAL-NOT-FOUND` if the proposal ID does not exist. `ERR-PROPOSAL-CLOSED` if the proposal is already finalized.

---

### Read-Only: Proposals

---

#### `get-proposal`

Returns the full proposal record for a given ID, or `none` if it does not exist.

| Parameter | Type | Description |
|---|---|---|
| `proposal-id` | `uint` | The proposal ID to look up |

Returns `(optional { title, description, proposer, start-block, end-block, votes-for, votes-against, votes-abstain, is-finalized })`.

---

#### `get-latest-proposal-id`

Returns the highest proposal ID that has been issued so far.

| Parameter | Type | Description |
|---|---|---|
| — | — | No parameters |

Returns `uint`.

---

#### `get-ballot`

Returns the ballot a specific voter cast on a specific proposal, or `none` if no ballot exists.

| Parameter | Type | Description |
|---|---|---|
| `voter` | `principal` | The voter's address |
| `proposal-id` | `uint` | The proposal ID |

Returns `(optional { choice: uint, cast-block: uint })`.

---

#### `get-proposal-analytics`

Returns an aggregated summary of a proposal including total votes, per-choice tallies, the current majority outcome, and finalization status.

| Parameter | Type | Description |
|---|---|---|
| `proposal-id` | `uint` | The proposal ID |

Returns `(optional { total-votes, votes-for, votes-against, votes-abstain, majority-choice, is-finalized })`.

The `majority-choice` field is `u1` (FOR), `u2` (AGAINST), `u3` (ABSTAIN), or `u0` if there is a tie or no votes have been cast.

---

### Read-Only: Voter Data

---

#### `get-voter-registry`

Returns the registry entry for a voter, including their registration block and active status.

| Parameter | Type | Description |
|---|---|---|
| `voter` | `principal` | The voter's address |

Returns `(optional { registered-at-block: uint, is-active: bool })`.

---

#### `get-voter-fingerprint`

Returns the raw aggregated voting statistics for a voter.

| Parameter | Type | Description |
|---|---|---|
| `voter` | `principal` | The voter's address |

Returns `(optional { total-votes, votes-for, votes-against, votes-abstain, first-vote-block, last-vote-block, majority-matches, proposals-seen })`.

---

### Read-Only: Engagement Scores

---

#### `get-participation-score`

Returns the voter's participation frequency score from 0 to 100.

| Parameter | Type | Description |
|---|---|---|
| `voter` | `principal` | The voter's address |

Returns `uint`.

---

#### `get-consistency-score`

Returns the voter's voting-pattern consistency score from 0 to 100. Returns `u0` if the voter has not yet participated in the minimum required number of finalized proposals (3).

| Parameter | Type | Description |
|---|---|---|
| `voter` | `principal` | The voter's address |

Returns `uint`.

---

#### `get-recency-score`

Returns the voter's recency score from 0 to 100, reflecting how recently they cast their last ballot. Decays by 1 point per 100 blocks of inactivity.

| Parameter | Type | Description |
|---|---|---|
| `voter` | `principal` | The voter's address |

Returns `uint`.

---

#### `get-engagement-depth`

Returns the composite Democratic Engagement Depth score from 0 to 100.

| Parameter | Type | Description |
|---|---|---|
| `voter` | `principal` | The voter's address |

Returns `uint`.

---

#### `get-full-ballot-print`

Returns all four scores for a voter in a single read call. This is the primary endpoint for reading a complete ballot fingerprint.

| Parameter | Type | Description |
|---|---|---|
| `voter` | `principal` | The voter's address |

Returns `{ participation-score: uint, consistency-score: uint, recency-score: uint, engagement-depth: uint }`.

---

## Error Reference

| Constant | Code | Meaning |
|---|---|---|
| `ERR-NOT-OWNER` | `u100` | Caller is not the contract deployer |
| `ERR-PROPOSAL-NOT-FOUND` | `u101` | No proposal exists with the given ID |
| `ERR-ALREADY-VOTED` | `u102` | Caller has already cast a ballot on this proposal |
| `ERR-PROPOSAL-CLOSED` | `u103` | Proposal is finalized or outside its voting window |
| `ERR-PROPOSAL-ACTIVE` | `u104` | Proposal is still active; operation requires it to be closed |
| `ERR-INVALID-CHOICE` | `u105` | Vote choice must be `u1`, `u2`, or `u3` |
| `ERR-NOT-REGISTERED` | `u106` | Caller is not registered or not active |
| `ERR-ALREADY-REGISTERED` | `u107` | Caller is already in the voter registry |
| `ERR-ZERO-DURATION` | `u108` | Proposal duration must be greater than zero |

---

## Constants Reference

| Constant | Value | Purpose |
|---|---|---|
| `VOTE-FOR` | `u1` | Choice identifier for a FOR vote |
| `VOTE-AGAINST` | `u2` | Choice identifier for an AGAINST vote |
| `VOTE-ABSTAIN` | `u3` | Choice identifier for an ABSTAIN vote |
| `WEIGHT-PARTICIPATION` | `u50` | Score weight for participation (50%) |
| `WEIGHT-CONSISTENCY` | `u30` | Score weight for consistency (30%) |
| `WEIGHT-RECENCY` | `u20` | Score weight for recency (20%) |
| `MIN-VOTES-FOR-CONSISTENCY` | `u3` | Minimum proposals-seen before consistency score activates |
| `RECENCY-DECAY-UNIT` | `u100` | Blocks per 1-point decay in recency score |

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) version 2.0.0 or later
- [Node.js](https://nodejs.org) 18 or later (optional, for test scripts)
- [Git](https://git-scm.com)

### Steps

1. Clone the repository:

```bash
git clone https://github.com/your-org/ballot-print.git
cd ballot-print
```

2. Install Clarinet by following the [official installation guide](https://docs.hiro.so/clarinet/getting-started). On macOS with Homebrew:

```bash
brew install clarinet
```

3. Verify the installation:

```bash
clarinet --version
```

4. Check that the project configuration is valid:

```bash
clarinet check
```

A successful check will report no errors or warnings. The contract file should be located at `contracts/ballot-print.clar` and registered in `Clarinet.toml`.

---

## Running Tests

BallotPrint includes a unit test suite that can be executed against the Clarinet simnet (a local in-process blockchain).

Run all tests:

```bash
clarinet test
```

Run tests with a coverage report:

```bash
clarinet test --coverage
```

Open `coverage/lcov.info` with a compatible viewer such as `genhtml` to browse line-level coverage.

---

## Deployment

### Local Devnet

Start a local Clarinet devnet with the contract pre-deployed:

```bash
clarinet integrate
```

The devnet console provides funded test addresses and a live block explorer at `http://localhost:8000`.

### Testnet (Stacks Testnet)

1. Generate or import a Stacks account and fund it with testnet STX from the [Stacks faucet](https://explorer.hiro.so/sandbox/faucet?chain=testnet).

2. Configure the deployer account in `settings/Testnet.toml`:

```toml
[accounts.deployer]
mnemonic = "your twenty four word mnemonic phrase goes here"
```

3. Deploy the contract:

```bash
clarinet deployments apply --manifest deployments/testnet.yaml
```

4. Verify the deployment on the [Stacks Testnet Explorer](https://explorer.hiro.so/?chain=testnet) by searching for the contract principal.

### Mainnet

1. Confirm the contract has been audited and all tests pass against the target Clarity version.

2. Fund a mainnet Stacks address with sufficient STX to cover deployment fees.

3. Configure the deployer account in `settings/Mainnet.toml`.

4. Deploy:

```bash
clarinet deployments apply --manifest deployments/mainnet.yaml
```

The deploying address becomes `CONTRACT-OWNER` and retains the ability to call `admin-finalize-proposal`. This address cannot be changed after deployment.

---

## Security Considerations

- **Immutable owner**: `CONTRACT-OWNER` is set to `tx-sender` at deploy time. There is no ownership transfer function. Ensure the deploying key is stored securely.
- **Lazy majority-match crediting**: `proposals-seen` and `majority-matches` are only updated when `claim-majority-match` is explicitly called. Off-chain clients should prompt voters to claim matches to keep their scores accurate.
- **No duplicate claim protection**: The current implementation does not prevent a voter from calling `claim-majority-match` more than once on the same proposal. Callers should track which proposals have already been claimed, or this should be addressed in a future version with an additional map guard.
- **Block-height timing**: Proposal end times are based on `stacks-block-height`. Block production rates on Stacks can vary. Size voting windows with sufficient margin.
- **String length limits**: Proposal titles are capped at 128 ASCII characters and descriptions at 512. Inputs exceeding these limits will be rejected at the Clarity type level before executing any contract logic.
- **Integer overflow**: All arithmetic uses unsigned integers. The `safe-div` helper prevents division-by-zero. Score values are clamped to 100 by `clamp-100`.