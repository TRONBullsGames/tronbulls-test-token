const { expect } = require("chai");
const { ethers } = require("hardhat");

const toTokens = (n) => ethers.parseEther(n.toString());
const fmt = (v) => Number(ethers.formatEther(v));

async function deployFixture(routerAddress) {
  const [owner, alice, bob, pair] = await ethers.getSigners();
  const MockWETH = await ethers.getContractFactory("MockWETH");
  const weth = await MockWETH.deploy();
  const MockRouter = await ethers.getContractFactory("MockRouter");
  const router = await MockRouter.deploy(await weth.getAddress());
  // Fund the mock router: 100 ETH to pay token->ETH swaps, 10M TBULLT to
  // pay ETH->token buybacks. (Local Hardhat ETH only.)
  await owner.sendTransaction({ to: await router.getAddress(), value: ethers.parseEther("100") });
  const Token = await ethers.getContractFactory("TronBullsTestToken");
  const token = await Token.deploy(routerAddress || await router.getAddress(), owner.address);
  await owner.sendTransaction({ to: await router.getAddress(), value: 0 }); // no-op, keeps flow explicit
  // Give the router a TBULLT reserve for buybacks (owner is tax-excluded).
  await token.transfer(await router.getAddress(), toTokens(10_000_000));
  // Fund alice with 5M TBULLT (owner transfer: no tax).
  await token.transfer(alice.address, toTokens(5_000_000));
  return { token, router, weth, owner, alice, bob, pair };
}

describe("TronBullsTestToken (TBULLT)", function () {
  let token, router, owner, alice, bob, pair;

  beforeEach(async function () {
    ({ token, router, owner, alice, bob, pair } = await deployFixture());
  });

  it("deployment: name, symbol, fixed 1B supply, 5% tax, 10% cap", async function () {
    expect(await token.name()).to.equal("TRONBulls Test Token");
    expect(await token.symbol()).to.equal("TBULLT");
    expect(await token.decimals()).to.equal(18);
    expect(await token.totalSupply()).to.equal(toTokens(1_000_000_000));
    expect(await token.totalTaxBps()).to.equal(500);
    expect(await token.buybackTaxBps()).to.equal(200);
    expect(await token.liquidityTaxBps()).to.equal(200);
    expect(await token.burnTaxBps()).to.equal(100);
    expect(await token.MAX_TAX_BPS()).to.equal(1000);
    expect(await token.buybackThreshold()).to.equal(toTokens(50_000));
    expect(await token.owner()).to.equal(owner.address);
    expect(await token.balanceOf(owner.address)).to.equal(
      toTokens(1_000_000_000 - 10_000_000 - 5_000_000)
    );
  });

  it("transfer: 5% tax split correctly (2% buyback + 2% liquidity to contract, 1% burned)", async function () {
    const supplyBefore = await token.totalSupply();
    await token.connect(alice).transfer(bob.address, toTokens(100_000));
    expect(await token.balanceOf(bob.address)).to.equal(toTokens(95_000));
    expect(await token.balanceOf(await token.getAddress())).to.equal(toTokens(4_000)); // 2%+2%
    expect(await token.totalSupply()).to.equal(supplyBefore - toTokens(1_000)); // 1% burned
  });

  it("buy and sell (simulated via a pair address) are taxed the same as a transfer", async function () {
    // "Buy": pair -> alice, 100k tokens.
    await token.transfer(pair.address, toTokens(1_000_000)); // owner: no tax
    await token.connect(pair).transfer(alice.address, toTokens(100_000));
    expect(await token.balanceOf(alice.address)).to.equal(toTokens(5_000_000 + 95_000));
    // "Sell": alice -> pair, 100k tokens.
    await token.connect(alice).transfer(pair.address, toTokens(100_000));
    expect(await token.balanceOf(pair.address)).to.equal(toTokens(1_000_000 - 100_000 + 95_000));
  });

  it("excluded addresses pay no tax (owner, and addresses added by owner)", async function () {
    // Owner is excluded by default.
    await token.transfer(bob.address, toTokens(100_000));
    expect(await token.balanceOf(bob.address)).to.equal(toTokens(100_000));
    // Exclude bob, then a taxed sender pays no tax to him.
    await token.setExcludedFromTax(bob.address, true);
    await token.connect(alice).transfer(bob.address, toTokens(100_000));
    expect(await token.balanceOf(bob.address)).to.equal(toTokens(200_000));
    // Remove the exclusion: tax applies again.
    await token.setExcludedFromTax(bob.address, false);
    await token.connect(alice).transfer(bob.address, toTokens(100_000));
    expect(await token.balanceOf(bob.address)).to.equal(toTokens(295_000));
  });

  it("manual burn and burnFrom reduce supply and the caller's balance", async function () {
    const supplyBefore = await token.totalSupply();
    await token.connect(alice).burn(toTokens(1_000));
    expect(await token.balanceOf(alice.address)).to.equal(toTokens(5_000_000 - 1_000));
    expect(await token.totalSupply()).to.equal(supplyBefore - toTokens(1_000));
    await token.connect(alice).approve(bob.address, toTokens(500));
    await token.connect(bob).burnFrom(alice.address, toTokens(500));
    expect(await token.balanceOf(alice.address)).to.equal(toTokens(5_000_000 - 1_500));
  });

  it("tax cap: total above 10% reverts, exactly 10% is allowed, non-owner cannot change rates", async function () {
    await expect(token.setTaxRates(600, 300, 200)) // 11%
      .to.be.revertedWithCustomError(token, "TaxExceedsCap");
    await expect(token.connect(alice).setTaxRates(100, 100, 100))
      .to.be.revertedWithCustomError(token, "OwnableUnauthorizedAccount");
    await token.setTaxRates(400, 400, 200); // exactly 10%
    expect(await token.totalTaxBps()).to.equal(1000);
    await token.setTaxRates(200, 200, 100); // restore defaults
    expect(await token.totalTaxBps()).to.equal(500);
  });

  it("manual buyback: swaps the buyback share to ETH, buys tokens back and burns them", async function () {
    await token.setBuybackThreshold(toTokens(10_000_000)); // disable auto-trigger
    await token.connect(alice).transfer(bob.address, toTokens(1_000_000));
    // Contract holds 40,000 (2% buyback + 2% liquidity); 10,000 was burned as tax.
    expect(await token.balanceOf(await token.getAddress())).to.equal(toTokens(40_000));
    const supplyBefore = await token.totalSupply();
    const routerTokenBefore = await token.balanceOf(await router.getAddress());
    await expect(token.triggerBuyback()).to.emit(token, "BuybackExecuted");
    // Buyback share = 40,000 * 200/400 = 20,000 tokens -> 2 ETH -> 20,000 tokens bought & burned.
    expect(await token.balanceOf(await token.getAddress())).to.equal(toTokens(20_000)); // liquidity share left
    expect(await token.totalSupply()).to.equal(supplyBefore - toTokens(20_000));
    expect(await token.balanceOf(await router.getAddress())).to.equal(routerTokenBefore + toTokens(20_000) - toTokens(20_000));
    expect(await router.swapTokensForEthCalls()).to.equal(1);
    expect(await router.swapEthForTokensCalls()).to.equal(1);
  });

  it("manual liquidity: swaps half the liquidity share to ETH and adds liquidity", async function () {
    await token.setBuybackThreshold(toTokens(10_000_000)); // disable auto-trigger
    await token.connect(alice).transfer(bob.address, toTokens(1_000_000));
    await expect(token.triggerLiquidity()).to.emit(token, "LiquidityAdded");
    // Liquidity share = 20,000: half (10,000) -> 1 ETH, then 10,000 tokens + 1 ETH added.
    expect(await token.balanceOf(await token.getAddress())).to.equal(toTokens(20_000)); // buyback share left
    expect(await router.totalLiquidityTokens()).to.equal(toTokens(10_000));
    expect(await router.totalLiquidityETH()).to.equal(ethers.parseEther("1"));
    expect(await router.liquidityCalls()).to.equal(1);
  });

  it("auto-processing: a transfer crossing the 50k threshold runs buyback + liquidity", async function () {
    const supplyBefore = await token.totalSupply();
    await token.connect(alice).transfer(bob.address, toTokens(2_000_000));
    // Tax: 100,000 total — 20,000 burned, 80,000 to contract (>= 50k threshold).
    // Auto: buyback 40,000 tokens -> 4 ETH -> 40,000 tokens bought & burned;
    // liquidity 40,000: 20,000 -> 2 ETH, 20,000 tokens + 2 ETH added as liquidity.
    expect(await token.balanceOf(await token.getAddress())).to.equal(0);
    expect(await token.totalSupply()).to.equal(supplyBefore - toTokens(20_000) - toTokens(40_000));
    expect(await router.totalLiquidityTokens()).to.equal(toTokens(20_000));
    expect(await router.totalLiquidityETH()).to.equal(ethers.parseEther("2"));
    expect(await router.swapTokensForEthCalls()).to.equal(2);
    expect(await router.swapEthForTokensCalls()).to.equal(1);
    expect(await bob.address).to.not.equal(ethers.ZeroAddress);
    expect(await token.balanceOf(bob.address)).to.equal(toTokens(1_900_000));
  });

  it("pause: transfers and burns revert while paused, work again after unpause", async function () {
    await token.pause();
    await expect(token.connect(alice).transfer(bob.address, toTokens(1_000)))
      .to.be.revertedWithCustomError(token, "EnforcedPause");
    await expect(token.connect(alice).burn(toTokens(1_000)))
      .to.be.revertedWithCustomError(token, "EnforcedPause");
    await expect(token.connect(alice).pause())
      .to.be.revertedWithCustomError(token, "OwnableUnauthorizedAccount");
    await token.unpause();
    await token.connect(alice).transfer(bob.address, toTokens(1_000));
    expect(await token.balanceOf(bob.address)).to.equal(toTokens(950));
  });

  it("re-entrancy / unauthorised re-entry: non-owner trigger attempts revert and the token keeps working", async function () {
    const Attacker = await ethers.getContractFactory("ReentrancyAttacker");
    const attacker = await Attacker.deploy(await token.getAddress());
    await attacker.attack();
    expect(await attacker.reentryReverted()).to.equal(true);
    await expect(token.connect(alice).triggerBuyback())
      .to.be.revertedWithCustomError(token, "OwnableUnauthorizedAccount");
    // Token still functions after the attempt.
    await token.connect(alice).transfer(bob.address, toTokens(10_000));
    expect(await token.balanceOf(bob.address)).to.equal(toTokens(9_500));
  });

  it("no router set: tax still accrues, auto-processing is skipped, manual triggers revert", async function () {
    const { token: noRouterToken } = await deployFixture(ethers.ZeroAddress);
    // deployFixture funds alice on the *first* token; fund alice on this one via its owner.
    const [, alice2] = await ethers.getSigners();
    // Owner of noRouterToken is the same owner signer; give alice2 tokens.
    const signers = await ethers.getSigners();
    await noRouterToken.transfer(signers[1].address, toTokens(1_000_000));
    await noRouterToken.connect(signers[1]).transfer(signers[2].address, toTokens(100_000));
    expect(await noRouterToken.balanceOf(await noRouterToken.getAddress())).to.equal(toTokens(4_000));
    await expect(noRouterToken.triggerBuyback()).to.be.revertedWithCustomError(noRouterToken, "RouterNotSet");
    await expect(noRouterToken.triggerLiquidity()).to.be.revertedWithCustomError(noRouterToken, "RouterNotSet");
    await expect(noRouterToken.triggerAutoTaxProcessing()).to.be.revertedWithCustomError(noRouterToken, "RouterNotSet");
  });

  it("owner controls: setRouter / setThreshold / setPair work for owner only", async function () {
    await token.setBuybackThreshold(toTokens(123_456));
    expect(await token.buybackThreshold()).to.equal(toTokens(123_456));
    await token.setPair(pair.address);
    expect(await token.pair()).to.equal(pair.address);
    await expect(token.connect(alice).setRouter(alice.address))
      .to.be.revertedWithCustomError(token, "OwnableUnauthorizedAccount");
    await expect(token.connect(alice).setBuybackThreshold(1))
      .to.be.revertedWithCustomError(token, "OwnableUnauthorizedAccount");
  });

  it("transfers exceeding balance revert; zero-value transfers are no-ops", async function () {
    await expect(token.connect(alice).transfer(bob.address, toTokens(99_000_000)))
      .to.be.revertedWithCustomError(token, "ERC20InsufficientBalance");
    await token.connect(alice).transfer(bob.address, 0);
    expect(await token.balanceOf(bob.address)).to.equal(0);
  });
});
