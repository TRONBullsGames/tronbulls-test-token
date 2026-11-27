// Deploy TronBullsTestToken — SEPOLIA TESTNET ONLY (and local Hardhat).
// Refuses mainnet (chainId 1) and every other chain.
// Usage (testnet):
//   SEPOLIA_RPC_URL="https://..." SEPOLIA_PRIVATE_KEY="0x..." \
//     npx hardhat run scripts/deploy.js --network sepolia
// Usage (local):
//   npx hardhat run scripts/deploy.js
// No real funds are used by this script itself; the deployer pays testnet
// gas from their own Sepolia faucet ETH. Never run with a mainnet key.
const hre = require("hardhat");

const ALLOWED_CHAIN_IDS = new Set([11155111, 31337]); // Sepolia, Hardhat local

async function main() {
  const network = await hre.ethers.provider.getNetwork();
  const chainId = Number(network.chainId);
  console.log(`Network: ${network.name} (chainId ${chainId})`);
  if (chainId === 1) {
    throw new Error("REFUSED: mainnet (chainId 1) is never allowed by this deploy script.");
  }
  if (!ALLOWED_CHAIN_IDS.has(chainId)) {
    throw new Error(
      `REFUSED: chainId ${chainId} is not allowed. Only Sepolia (11155111) and local Hardhat (31337).`
    );
  }

  const [deployer] = await hre.ethers.getSigners();
  console.log(`Deployer: ${deployer.address}`);
  console.log(`Deployer balance: ${hre.ethers.formatEther(await hre.ethers.provider.getBalance(deployer.address))} ETH`);

  // Router: pass SEPOLIA_ROUTER env var for a real Sepolia DEX router, or
  // leave unset to deploy with address(0) — auto-buyback / auto-liquidity
  // stay disabled until the owner calls setRouter(). On local Hardhat a
  // mock router is deployed instead so the full flow can be exercised.
  let routerAddress = process.env.SEPOLIA_ROUTER || hre.ethers.ZeroAddress;
  if (chainId === 31337) {
    const MockWETH = await hre.ethers.getContractFactory("MockWETH");
    const weth = await MockWETH.deploy();
    await weth.waitForDeployment();
    const MockRouter = await hre.ethers.getContractFactory("MockRouter");
    const router = await MockRouter.deploy(await weth.getAddress());
    await router.waitForDeployment();
    routerAddress = await router.getAddress();
    console.log(`MockWETH deployed: ${await weth.getAddress()}`);
    console.log(`MockRouter deployed: ${routerAddress}`);
    // Fund the mock router so buybacks can pay out (local only).
    await deployer.sendTransaction({ to: routerAddress, value: hre.ethers.parseEther("100") });
    console.log("MockRouter funded with 100 ETH (local test ETH only)");
  } else {
    console.log(`Router: ${routerAddress} ${routerAddress === hre.ethers.ZeroAddress ? "(none — set later via setRouter)" : ""}`);
  }

  const Token = await hre.ethers.getContractFactory("TronBullsTestToken");
  const token = await Token.deploy(routerAddress, deployer.address);
  await token.waitForDeployment();
  const tokenAddress = await token.getAddress();
  console.log(`TronBullsTestToken (TBULLT) deployed: ${tokenAddress}`);
  console.log(`Total supply: ${hre.ethers.formatEther(await token.totalSupply())} TBULLT to ${deployer.address}`);
  console.log(`Total tax: ${await token.totalTaxBps()} bps (buyback ${await token.buybackTaxBps()}, liquidity ${await token.liquidityTaxBps()}, burn ${await token.burnTaxBps()})`);
  console.log(`Buyback threshold: ${hre.ethers.formatEther(await token.buybackThreshold())} TBULLT`);
  console.log("NEXT: verify on Sepolia Etherscan, fund a pool, then test buy/sell/transfer before any announcement.");
}

main().catch((err) => {
  console.error(err.message || err);
  process.exitCode = 1;
});
