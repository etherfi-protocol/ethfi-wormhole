# ETHFI OFT controls rollout

These scripts move the ETHFI LayerZero contracts on Ethereum, Optimism, Arbitrum and Base to the
incident controls in `src/OFT/controls`. An OFT is a token that LayerZero messages move between chains.

The rollout does three things:

- The chain Safes upgrade the Ethereum lockbox, the Optimism OFT, and the Arbitrum and Base
  `EthfiL2Token`.
- A new `EtherfiMintBurnOFTAdapter` replaces the old one on Arbitrum and on Base. The adapter is the
  contract that mints and burns ETHFI for the bridge. It is not a proxy, so it cannot be upgraded.
- The Scroll Safe closes the lanes from Scroll to Arbitrum and Base. The new adapters have no Scroll
  lane.

Terms used below:

- Lane: the connection between two chains. An endpoint id (EID) names each chain, for example 30110 for
  Arbitrum.
- Freeze: the send library of a lane points at LayerZero's `BlockedMessageLib`, so every send reverts.
  Messages already sent can still land.
- Drained: every message sent into or out of the old adapters has executed on its destination.

## Prerequisites

- RPC URLs in `MAINNET_RPC_URL`, `OP_RPC`, `ARBITRUM_RPC`, `BASE_RPC` and `SCROLL_RPC_URL`. The drain
  check and the switch phase need all five. The Ethereum and Optimism upgrade batches also read Scroll.
- `npm ci --ignore-scripts`, for the pinned LayerZero packages.
- `export FOUNDRY_PROFILE=oft-controls` for every command in this file. Deploy and build the batches from
  the same commit. The builder compares the deployed code with your local build and stops when they
  differ.
- `config.json` filled in, as the next section describes.

## config.json

| Field | Rule the builder enforces |
|---|---|
| `roles` | Every role has at least one holder. |
| `roles.guardian` | One address. It grants and revokes pausers. Only the chain Safe may also be a pauser or nilifier. |
| `roles.messageOperator` | Each holder is a contract, such as a Safe. |
| `escrow` | A contract on that chain, and not an ETHFI contract. Credits to a blocked address go there. |
| `allowlistMode` | `Blacklist`. The list starts empty, so nobody is blocked at launch. |
| `rateLimits` | One entry for each live lane, all fields filled. Windows are 1 second to 30 days. |
| `lanes` | The lanes the new adapter serves: every live lane of the old one except Scroll. |

Limits also have to agree across chains. An outbound limit may not be above the inbound limit on the
other side, because the message would wait there until the Safe raises that limit. Scroll has no limits of
its own, so its largest possible message is its whole ETHFI supply. The builder reads that supply and
requires the inbound limits from Scroll to cover it.

On Ethereum, id `4294967296` is the aggregate limit: the most ETHFI that all lanes together can release
in one window. It may not be below the inbound limit of any lane.

The aggregate limit counts releases only. ETHFI that users send back into the lockbox does not free any
room, so users who bridge back and forth use it up. When it is full, releases on every lane wait. Set it
well above the normal flow, alert on `getRateLimitUsages(4294967296)`, and retry waiting messages with
`endpoint.lzReceive` once room returns.

### How the limits were chosen

The limits in `config.json` were set on 2026-12-31. They come from every ETHFI bridge transfer in the 180
days before that date, from 2026-07-04 to 2026-12-31. Every window is 24 hours.

If these limits had been live for those 180 days, they would have refused two transfers. Both went from
Optimism to Ethereum on the same day, one of 3,500,000 ETHFI and one of 2,000,000 ETHFI. The limit on that
lane is 1,500,000 ETHFI in 24 hours. No other lane would have used more than 65% of its limit.

The aggregate limit on Ethereum is 1,750,000 ETHFI in 24 hours. That is above the largest lane limit,
1,500,000, and below the 1,875,000 that all inbound lane limits add up to. The Scroll limits are 25,000
ETHFI in 24 hours. Scroll held 13,821 ETHFI on that date, so every holder there can leave.

A transfer above a lane's limit reverts on the source chain. The sender splits it into smaller transfers
over several days, or the Safe raises the limit first.

To change a limit:

1. Edit `config.json`. Change the outbound limit on the source chain and the inbound limit on the
   destination chain together.
2. Build the `upgrade` batch for both chains, with the deployed contract code checked out. After the
   rollout it contains only the changed limits.
3. When you raise a limit, execute the destination batch first. When you lower one, execute the source
   batch first.
4. Update the numbers and the date in this section.

A change keeps the room that the old limit has already freed: the contract settles current usage at the old
rate before the new limit applies.

## Rollout

Build every batch with this command. It takes the RPC URL from the variable that `config.json` names, so
do not add `--rpc-url`:

```
PHASE=<phase> TARGET_CHAIN=<chain> forge script script/oft-controls/UpgradeBatch.s.sol
```

The builder reads live state, simulates the batch from its real signer, and then writes
`output/oft-controls/<chain>-<phase>.json` for the chain Safe. It deletes the files of an earlier run
first, so a failed build leaves nothing to sign.

1. Run `script/oft-controls/check-storage-layout.sh`.
2. Deploy on Ethereum, Optimism, Arbitrum and Base with
   `TARGET_CHAIN=<chain> forge script script/oft-controls/DeployControls.s.sol --rpc-url <rpc>`. Add
   `--broadcast` for the real deployment only.
3. Copy `implementation` and `newAdapter` from `output/oft-controls/<chain>-deployments.json` into
   `config.json`. Fill in both new adapters before step 4: each chain's batch uses both addresses.
4. Build the `upgrade` batch for all four chains.
5. Execute the four `upgrade` batches in one sitting, Arbitrum and Base first. They raise the gas that a
   source chain pays for delivery from 170,000 to 280,000. The upgraded contracts use more gas than the
   old ones, so a message sent before its source chain has the new value can fail on arrival. Anyone can
   retry it.
6. If `config.json` names a guardian other than the Safe, the builder also writes
   `<chain>-upgrade-guardian.json`. Execute it from the guardian.
7. Build and execute the `scroll` batch with `TARGET_CHAIN=scroll`. It blocks sends from Scroll to
   Arbitrum and Base. Do this before the freeze.
8. Build and execute the `freeze` batch on all four chains.
9. Run `forge script script/oft-controls/CheckDrain.s.sol` until it reports that every pathway is
   drained. It reads every message ever sent on these lanes, which takes about five minutes.
10. Build and execute the `switch` batch on Arbitrum and Base. It makes the new adapter the token's
    minter. The builder runs the drain check first and refuses to build if a lane is open or a message
    is waiting.
11. Build and execute the `switch` batch on Ethereum and Optimism right after. It points the Arbitrum and
    Base lanes at the new adapters and restores the send library in the same batch.
12. Point every integration that sends from Arbitrum or Base at the new adapter address.

You can build any phase again at any time. A phase that is complete reports nothing to change, and an
earlier phase does not undo a later one.

### Definition of done

- `UpgradeBatch` reports nothing to change for `upgrade`, `freeze` and `switch` on all four chains, and for
  `scroll` on Scroll.
- `EthfiL2Token.minter()` on Arbitrum and Base is the new adapter.
- The Ethereum lockbox and the Optimism OFT have the new adapters as peers.
- A test transfer lands in each direction on each lane.

## What the controls cover

- `setLanePaused(eid, true)` stops sends and receipts on one lane. `setLanePaused(0, true)` stops every
  lane of that contract. On Optimism it is the only whole-bridge pause.
- The blacklist applies to bridging. A blocked address cannot send through the bridge, and a credit to it
  goes to the escrow. It can still transfer ETHFI on the chain where it holds it.
- Any one pauser can pause. Only an unpauser can lift the pause.

## Incident runbook: cut one chain off

Use this when one chain, or the LayerZero setup on it, can no longer be trusted. You close the lane to
that chain on every other chain.

1. Build the transactions. `COMPROMISED_EID` is the endpoint id of the chain to cut off:

   ```
   COMPROMISED_EID=30110 script/oft-controls/cut-off-chain.sh
   ```

   The script reads live state, simulates each call and sends nothing. Read the summary at the end. It
   exits with an error and names every chain that needs attention. Files are in
   `output/oft-controls/cut-off-<eid>/`.
2. Pause the lane on every chain. This comes first because one key can do it, and because it also stops
   messages that LayerZero has already verified. Send `<chain>-1-pause-raw.json` from the pauser account,
   or execute `<chain>-1-pause-safe.json` from the Safe. One of the two is enough. The script warns when
   a pauser account has too little gas money.
3. Block the LayerZero libraries on every chain. Execute `<chain>-2-block-libraries-safe.json` from each
   Safe. New messages can then be neither sent nor verified, even after someone unpauses the lane.
4. Run the script again. It should report every lane as already paused and every library as already
   blocked.
5. Later, if the chain is not coming back, call `setPeer(eid, 0x0)` on each contract from the Safe.

To stop every lane at once, send the `setLanePaused(0, true)` call that the script prints for each
contract.

Today's contracts have no lane pause. Ethereum and Optimism get it with the `upgrade` batch, Arbitrum and
Base with the `switch` batch, and Scroll not at all. Until then the script lists the chain as
`not upgraded`, and step 2 is `pauseBridge()` on Ethereum or `pause()` on the L2 token. Both stop every
lane on that chain. The Optimism contract has no pause before its upgrade, so step 3 is the only step
there.

This does not cover:

- ETHFI that was already released or minted. Holders can still transfer it.
- The contracts on the compromised chain. Pause those from that chain if you can.
- Other tokens and other bridges.

To undo, from the chain Safe:

1. If you removed the peer, set it again with `setPeer`.
2. Read the pinned libraries from a lane that stayed open: `endpoint.getSendLibrary(contract, openEid)` and
   `endpoint.getReceiveLibrary(contract, openEid)`. All ETHFI lanes of one chain use the same pair.
3. Set them on the closed lane with `endpoint.setSendLibrary(contract, eid, library)` and
   `endpoint.setReceiveLibrary(contract, eid, library, 0)`. The verifier settings of the lane are still in
   place.
4. Call `setLanePaused(eid, false)`. On a chain listed as `not upgraded`, call `unpauseBridge()` on Ethereum
   or `unpause()` on the L2 token instead.
5. Retry messages that failed while the lane was paused, with `endpoint.lzReceive`.
