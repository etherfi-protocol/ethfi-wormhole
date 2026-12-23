# ETHFI OFT controls rollout

These scripts move the ETHFI LayerZero OFTs on Ethereum, Optimism, Arbitrum and Base to the incident
controls in `src/OFT/controls`. Scroll is not part of this rollout.

The rollout does two things:

- It upgrades the three UUPS proxies (the Ethereum lockbox, the Optimism OFT, and the Arbitrum and Base
  `EthfiL2Token`) through their Safes.
- It replaces the Arbitrum and Base `EtherfiMintBurnOFTAdapter`, which is not a proxy, with a new adapter
  and makes the new adapter the token minter.

## Prerequisites

- RPC URLs in `MAINNET_RPC_URL`, `OP_RPC`, `ARBITRUM_RPC` and `BASE_RPC`.
- `npm ci --ignore-scripts`, for the pinned LayerZero utils packages.
- Decisions recorded in `config.json`. An empty role holder, escrow or allowlist mode is skipped and
  logged, never guessed.
- A rate-limit entry for every peered lane (Scroll included) and, on Ethereum, for the aggregate id
  `4294967296`. LayerZero 4.0.27 closes an id with no config, so the upgrade phase refuses to build
  without them and sets them in the same Safe batch as the upgrade. A window of `0` means no limit in
  that direction.

Terms:

- Freeze: no new message can enter or leave the old L2 adapters, but in-flight messages can still land.
- Drained: every message sent to or from the old L2 adapters has executed on its destination.

## Steps

1. Run the storage check: `script/oft-controls/check-storage-layout.sh`.
2. On each chain, deploy with
   `FOUNDRY_PROFILE=oft-controls TARGET_CHAIN=<chain> forge script script/oft-controls/DeployControls.s.sol --rpc-url <rpc>`.
   Add `--broadcast` only for the real deployment.
3. Copy `implementation` and, on Arbitrum and Base, `newAdapter` from
   `output/oft-controls/<chain>-deployments.json` into `config.json`.
4. On each chain, build the upgrade batch with
   `PHASE=upgrade TARGET_CHAIN=<chain> forge script script/oft-controls/UpgradeBatch.s.sol --rpc-url <rpc>`.
5. Propose and execute `output/oft-controls/<chain>-upgrade.json` from that chain's Safe. Do Ethereum and
   Optimism before the freeze: the freeze uses the new rate-limit setter.
6. If the builder wrote `output/oft-controls/<chain>-upgrade-guardian.json`, execute it from the
   guardian. GUARDIAN_ROLE administers PAUSER_ROLE after the upgrade, so PAUSER_ROLE grants come from
   the guardian, not the Safe.
7. On each chain, build and execute the `freeze` batch the same way.
8. Run `forge script script/oft-controls/CheckDrain.s.sol` until it reports every pathway drained.
9. On each chain, build and execute the `switch` batch.

Every batch is built from live state at the time it runs and contains only calls that change
something. Run the builder again after a batch executes: it should report nothing to change.

## Definition of done

- `UpgradeBatch` reports nothing to change for every phase on all four chains.
- `EthfiL2Token.minter()` on Arbitrum and Base is the new adapter.
- The Ethereum lockbox and the Optimism OFT peer the new Arbitrum and Base adapters.
- A test transfer in each direction lands.

## Scroll

The Scroll adapter still peers the old Arbitrum and Base adapters. After the switch, a Scroll to Arbitrum
or Base message reaches an adapter that can no longer mint, so it cannot execute. Before the switch, the
Scroll Safe should either block those pathways or repoint them at the new adapters.

## Blocking a pathway (runbook)

The contracts have no pathway-block function. In an incident, the LayerZero delegate (the chain Safe)
points the pathway at the endpoint's BlockedMessageLib:

1. Read `blockedLibrary()` on the endpoint.
2. From the Safe, call `endpoint.setSendLibrary(oapp, eid, blockedLibrary)` to stop sends, and
   `endpoint.setReceiveLibrary(oapp, eid, blockedLibrary, 0)` to stop new verifications.
3. Pause the lane with `setLanePaused(eid, true)`: packets that are already verified can still execute.
4. To restore, set the pinned send and receive libraries back from the Safe.
