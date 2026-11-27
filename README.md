# TRONBulls Test Token (TBULLT) — Burnable ERC-20 with Tax, Auto-Buyback & Auto-Liquidity

**Status: CODE ONLY — testnet-ready, NOT deployed anywhere. No mainnet deploy
is authorised. Nothing here has touched a real network, real funds, or any
wallet/seed/private key.**

This is item 3 of `Build-plan-mainnet-testnet.md` (burnable ERC-20). The user
never answered the open questions (tax %, buyback %, liquidity %, supply,
name/symbol), so every parameter below is a **sensible testnet default chosen
by the builder** — each one is listed with its reasoning so Tron can change
it before any deploy. All parameters are constants or constructor args in
`contracts/TronBullsTestToken.sol`, not hidden in the code.

## Parameters chosen (all changeable)

| Parameter | Value | Why this default |
|---|---|---|
| Name / symbol | `TRONBulls Test Token` / `TBULLT` | Clearly a test token; rename before any public use |
| Total supply | 1,000,000,000 (1B), 18 decimals | Round, typical memecoin-scale supply; fixed at deployment, **no mint function exists afterwards** |
| Total transfer tax | **5%** (500 bps) | Noticeable enough to test buyback/liquidity, low enough not to break DEX UX in tests |
| — Buyback share | 2% (200 bps) | Funds buyback-and-burn |
| — Liquidity share | 2% (200 bps) | Funds auto-liquidity |
| — Burn share | 1% (100 bps) | Immediate deflation on every taxed transfer |
| Max tax cap | **10%** (1000 bps), enforced in code | `setTaxRates()` reverts with `TaxExceedsCap` above this; the cap itself is a `constant` and cannot be raised without redeploying |
| Buyback / auto-process threshold | **50,000 TBULLT** (0.005% of supply) | Low enough that auto-processing actually fires during Sepolia testing; raise it on any real deployment so swaps aren't dust-sized and gas-wasteful |
| Tax scope | Uniform on **every** non-excluded transfer | Buy, sell and plain transfer are taxed identically (see "Design decisions") |
| No tax on | Owner, the token contract itself, `address(0)`, and any address the owner adds via `setExcludedFromTax` | Owner funding / pool seeding must not be taxed; the contract must be able to move its own tax tokens without re-taxing itself |
| Router | Constructor arg; `address(0)` = auto-buyback/liquidity disabled | On Sepolia the owner sets a real router with `setRouter()`; tax still accrues while unset, it just isn't swapped |
| Owner powers | Only: change tax splits (within the 10% cap), set router / pair / threshold, exclude from tax, pause/unpause | **No minting, no blacklisting, no max-wallet, no trading toggle, no fee exemption for arbitrary addresses beyond the exclusion list** |

## Architecture

```
contracts/TronBullsTestToken.sol   — the token (ERC20 + ERC20Burnable + Ownable + Pausable + ReentrancyGuard)
contracts/mocks/MockWETH.sol       — WETH stand-in, local tests only
contracts/mocks/MockRouter.sol     — deterministic Uniswap-V2-style router, local tests only
contracts/mocks/ReentrancyAttacker.sol — test-only contract that tries to re-enter owner functions
scripts/deploy.js                  — Sepolia-only deploy (refuses mainnet + all other chains)
test/TronBullsTestToken.test.js     — 14 tests, all passing (see below)
```

### How the tax flows

On a taxed transfer of `value` (in `_update`, OpenZeppelin v5):

1. **Burn share** (1%) is burned immediately — supply falls on every taxed transfer.
2. **Buyback + liquidity shares** (4%) go to the token contract's own balance.
3. When that balance reaches `buybackThreshold` (50,000 TBULLT), `_processTaxes()`
   runs automatically at the end of the transfer:
   - **Buyback:** buyback-share tokens → ETH via the router, then that ETH →
     TBULLT via the router, and the bought tokens are **burned**
     (`BuybackExecuted` event).
   - **Liquidity:** half the liquidity-share tokens → ETH, then the other half +
     that ETH are added as liquidity via `addLiquidityETH`, LP tokens to the
     owner (`LiquidityAdded` event).
4. Manual equivalents exist for the owner: `triggerBuyback()`,
   `triggerLiquidity()`, `triggerAutoTaxProcessing()` (both).

### Design decisions (and their trade-offs)

- **Uniform tax, no buy/sell distinction.** Distinguishing buys from sells
  requires trusting a `pair` address and special-casing it; that is a common
  source of bugs (wrong pair, router upgrades, multi-hop routes) and of
  "honeypot" accusations. A uniform tax is simpler, auditable, and testable.
  The `pair` variable exists for information only.
- **Buyback buys and burns, it does not hold ETH.** Holding ETH in the
  contract would make the buyback a treasury, not a buyback.
- **LP tokens go to the owner, not locked/burned.** Locking requires a locker
  contract or a dead address; sending LP to the owner is transparent for a
  testnet token, but **before any mainnet use the LP destination must be
  decided (locker / burn) — the owner currently could remove liquidity**.
  This is flagged in "Known risks".
- **Auto-processing runs inside the transfer that crosses the threshold.**
  That transfer pays the extra gas of the swaps. This is standard for
  tax tokens, but it means gas for a sell can spike when the threshold is
  crossed, and a failing swap would revert the user's transfer. Manual
  triggers exist so the owner can process tax on their own gas instead.
- **Mock router rate is fixed: 10,000 TBULLT = 1 ETH.** There is no pricing,
  no slippage and no reserves in the mock. It exists only so the swap logic
  can be tested deterministically. Never point tests at a real router.

## How to run

Prerequisites: Node.js 20+ (built with Node v24.22.1, Hardhat 2.26.3,
OpenZeppelin Contracts 5.3.0, ethers 6.14.4).

```bash
cd ~/workspace/builds/burnable-erc20
npm install
npx hardhat compile
npx hardhat test        # local Hardhat network only
```

### Test results (observed, 2026-11-27)

```
TronBullsTestToken (TBULLT)
  ✔ deployment: name, symbol, fixed 1B supply, 5% tax, 10% cap
  ✔ transfer: 5% tax split correctly (2% buyback + 2% liquidity to contract, 1% burned)
  ✔ buy and sell (simulated via a pair address) are taxed the same as a transfer
  ✔ excluded addresses pay no tax (owner, and addresses added by owner)
  ✔ manual burn and burnFrom reduce supply and the caller's balance
  ✔ tax cap: total above 10% reverts, exactly 10% is allowed, non-owner cannot change rates
  ✔ manual buyback: swaps the buyback share to ETH, buys tokens back and burns them
  ✔ manual liquidity: swaps half the liquidity share to ETH and adds liquidity
  ✔ auto-processing: a transfer crossing the 50k threshold runs buyback + liquidity
  ✔ pause: transfers and burns revert while paused, work again after unpause
  ✔ re-entrancy / unauthorised re-entry: non-owner trigger attempts revert and the token keeps working
  ✔ no router set: tax still accrues, auto-processing is skipped, manual triggers revert
  ✔ owner controls: setRouter / setPair / setThreshold work for owner only
  ✔ transfers exceeding balance revert; zero-value transfers are no-ops

14 passing
```

Deploy script verified on the local Hardhat network only
(`npx hardhat run scripts/deploy.js` — deploys MockWETH + MockRouter +
token, prints parameters). **No contract has been deployed to Sepolia or any
other live network.**

## Testnet deploy (Sepolia) — when Tron approves

```bash
# 1. Get Sepolia ETH from a faucet into a TEST wallet (never a mainnet wallet).
# 2. Set env vars (never commit them; use a .env file, which is gitignored):
export SEPOLIA_RPC_URL="https://sepolia.infura.io/v3/<YOUR_PROJECT_ID>"
export SEPOLIA_PRIVATE_KEY="0x<TEST_WALLET_PRIVATE_KEY>"
# Optional: a real Sepolia DEX router, e.g. the Uniswap V2 router on Sepolia.
# Leave unset to deploy with no router and call setRouter() later.
export SEPOLIA_ROUTER="0x<SEPOLIA_ROUTER_ADDRESS>"

npx hardhat run scripts/deploy.js --network sepolia
```

The script **refuses chainId 1 (mainnet) and every chain other than Sepolia
(11155111) and local Hardhat (31337)**. After deploy, on Sepolia still to do:
verify the contract on Etherscan, create a pool, then test buy / sell /
transfer / tax collection / buyback / liquidity / burn against the real
router before announcing anything.

## Audit checklist (from the plan)

| Check | Status |
|---|---|
| Re-entrancy | **Mitigated, partially tested.** Manual triggers are `nonReentrant`; internal swaps set a `swapping` flag so the tax logic cannot recurse; the token's `receive()` holds no logic. Test covers unauthorised re-entry attempts. A dedicated malicious-router test (router calling back into the token mid-swap) is **not** yet written — see "Still needed". |
| Tax-on-transfer edge cases | **Tested.** Zero-value, excluded sender/recipient, mint/burn paths, insufficient balance, no-router accrual, threshold crossing. DEX routers that don't support fee-on-transfer tokens will still fail — that is a deployment-time check, not a code fix. |
| Owner powers | **Minimal by design.** No mint, no blacklist, no trading switch. Remaining powers (tax splits within cap, router, threshold, exclusions, pause) are all owner-only and tested for access control. LP tokens go to the owner — see risks. |
| Pausing | **Tested.** `pause()` blocks transfers and burns (`EnforcedPause`); `unpause()` restores them; only the owner can pause. |
| Max-tax cap | **Tested and enforced in code.** 11% reverts (`TaxExceedsCap`); exactly 10% is allowed. The cap is a constant, so it cannot be raised without redeploying. |
| External review | **Not done.** Required before any mainnet deploy (see below). |

## Known risks

- **Tax tokens are often flagged** by DEX routers, aggregators and wallets
  (fee-on-transfer handling, "honeypot" heuristics). Expect friction listing
  / trading this on a real DEX, and test against the actual Sepolia router
  before assuming it works.
- **Auto-buyback / auto-liquidity can be gamed.** Anyone can trigger the
  threshold-crossing transfer and sandwich the predictable swaps; the fixed
  `amountOutMin = 0` in the internal swaps accepts any price, which is fine
  against the deterministic mock but is a **real MEV/slippage risk on a live
  DEX** — add slippage protection before mainnet.
- **LP tokens go to the owner**, who can remove liquidity. Decide the LP
  destination (locker / burn address) before any public or mainnet use.
- **Auto-processing gas spike:** the user whose transfer crosses the
  threshold pays for the swaps, and a swap failure reverts their transfer.
- **Owner is a single key** (no timelock, no multisig). Any owner-power
  abuse (e.g. setting tax to the 10% cap) is possible until ownership is
  transferred to a multisig/timelock.
- **No anti-bot / max-tx limits** by design — that is a separate feature, not
  an oversight, but it means launch-time sniping is unmitigated.

## What is still needed before any testnet deploy

1. **Tron's approval** — including confirmation (or changes) to every
   parameter in the table above: name/symbol, supply, tax splits, threshold.
2. **Sepolia faucet ETH** in a test wallet (the deployer pays gas only).
3. **A real Sepolia DEX router address** (or deploy with no router and set it
   later via `setRouter()`).
4. **Sepolia live tests** after deploy: create a pool, then buy, sell,
   transfer, tax collection, buyback, liquidity add, and burn against the
   real router — the local mock proves the logic, not the DEX integration.
5. **External review before any mainnet deploy** (per the plan). Mainnet is
   out of scope for this build: the deploy script refuses it, and no mainnet
   decision has been made.
6. Recommended follow-ups (not blockers for a Sepolia test): malicious-router
   re-entrancy test, slippage protection on internal swaps, LP locking
   decision, multisig/timelock for ownership.

## Files

- `contracts/TronBullsTestToken.sol`
- `contracts/mocks/MockWETH.sol`, `contracts/mocks/MockRouter.sol`,
  `contracts/mocks/ReentrancyAttacker.sol`
- `scripts/deploy.js`, `hardhat.config.js`, `package.json`
- `test/TronBullsTestToken.test.js`
- `README.md` (this file), `.gitignore`

No secrets are stored in this folder (verified by scan, 2026-11-27).
Placeholder values in examples (e.g. `<YOUR_PROJECT_ID>`) are obviously fake.
