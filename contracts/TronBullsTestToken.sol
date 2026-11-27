// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title TRONBulls Test Token (TBULLT) — burnable ERC-20 with transfer tax,
///        auto-buyback and auto-liquidity.
/// @notice TESTNET-ONLY code. No mainnet deployment is authorised by this repo.
///         Tax is uniform on every non-excluded transfer (buy / sell / transfer
///         are not distinguished on-chain — see README for why).
/// @dev Tax flow on a taxed transfer of `value`:
///      - burnBps   -> burned immediately (sent to address(0) via _burn)
///      - buybackBps + liquidityBps -> held by this contract until the
///        accumulated balance reaches `buybackThreshold`, at which point
///        _processTaxes() runs automatically (or the owner can trigger it
///        manually). Buyback: tax tokens -> ETH -> buy TBULLT -> burn the
///        bought tokens. Liquidity: half the liquidity tokens -> ETH, then
///        the other half + that ETH are added as liquidity via the router.
///      The contract itself, the owner and any `excluded` address pay no tax,
///      and internal swap transfers (while `swapping == true`) pay no tax,
///      so the tax can never recurse into itself.
interface IDEXRouter {
    function WETH() external pure returns (address);
    function swapExactTokensForETHSupportingFeeOnTransferTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external;
    function swapExactETHForTokensSupportingFeeOnTransferTokens(
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external payable;
    function addLiquidityETH(
        address token,
        uint256 amountTokenDesired,
        uint256 amountTokenMin,
        uint256 amountETHMin,
        address to,
        uint256 deadline
    ) external payable returns (uint256 amountToken, uint256 amountETH, uint256 liquidity);
}

contract TronBullsTestToken is ERC20, ERC20Burnable, Ownable, Pausable, ReentrancyGuard {
    // ---- Constants / caps -------------------------------------------------
    uint256 public constant TOTAL_SUPPLY = 1_000_000_000 ether; // 1B tokens, 18 decimals
    uint256 public constant MAX_TAX_BPS = 1_000; // 10% — hard cap, enforced in setTaxRates
    uint256 public constant BPS_DENOMINATOR = 10_000;

    // ---- Tax parameters (defaults: 5% total) ----------------------------
    uint256 public buybackTaxBps = 200;   // 2%
    uint256 public liquidityTaxBps = 200; // 2%
    uint256 public burnTaxBps = 100;      // 1%

    /// @notice Auto-processing triggers when the contract holds this many
    ///         tax tokens. Default 50,000 TBULLT (0.005% of supply).
    uint256 public buybackThreshold = 50_000 ether;

    // ---- DEX / state ------------------------------------------------------
    address public router; // IDEXRouter (Uniswap-V2-style). Zero = auto functions disabled.
    address public pair;   // informational only; tax is uniform, pair is not special-cased.
    bool public swapping;   // re-entrancy / recursion guard for internal swaps
    mapping(address => bool) public isExcludedFromTax;

    // ---- Events -----------------------------------------------------------
    event TaxRatesUpdated(uint256 buybackBps, uint256 liquidityBps, uint256 burnBps);
    event RouterUpdated(address indexed router);
    event PairUpdated(address indexed pair);
    event BuybackThresholdUpdated(uint256 threshold);
    event ExcludedFromTaxUpdated(address indexed account, bool excluded);
    event BuybackExecuted(uint256 tokensSwapped, uint256 ethReceived, uint256 tokensBoughtAndBurned);
    event LiquidityAdded(uint256 tokensAdded, uint256 ethAdded, uint256 liquidity);
    event TaxesProcessed(uint256 contractBalanceBefore);

    error RouterNotSet();
    error TaxExceedsCap(uint256 totalBps);
    error ZeroAddress();

    constructor(address _router, address initialOwner)
        ERC20("TRONBulls Test Token", "TBULLT")
        Ownable(initialOwner)
    {
        if (initialOwner == address(0)) revert ZeroAddress();
        router = _router; // may be address(0) on Sepolia until a router is set
        // Owner, this contract and the dead address never pay tax.
        isExcludedFromTax[initialOwner] = true;
        isExcludedFromTax[address(this)] = true;
        isExcludedFromTax[address(0)] = true;
        _mint(initialOwner, TOTAL_SUPPLY); // fixed supply; no mint function exists after this
    }

    // ---- Views ------------------------------------------------------------
    function totalTaxBps() public view returns (uint256) {
        return buybackTaxBps + liquidityTaxBps + burnTaxBps;
    }

    /// @notice Tax that would be taken on `amount` for a taxed transfer.
    function calculateTax(uint256 amount)
        public
        view
        returns (uint256 burnAmount, uint256 buybackAmount, uint256 liquidityAmount, uint256 totalTax)
    {
        totalTax = (amount * totalTaxBps()) / BPS_DENOMINATOR;
        burnAmount = (amount * burnTaxBps) / BPS_DENOMINATOR;
        buybackAmount = (amount * buybackTaxBps) / BPS_DENOMINATOR;
        liquidityAmount = (amount * liquidityTaxBps) / BPS_DENOMINATOR;
    }

    // ---- Core transfer logic (tax) ---------------------------------------
    function _update(address from, address to, uint256 value) internal override {
        if (paused()) revert EnforcedPause();
        // No tax on mints, burns, zero-value, internal swaps, or excluded parties.
        if (
            value == 0 ||
            from == address(0) ||
            to == address(0) ||
            swapping ||
            isExcludedFromTax[from] ||
            isExcludedFromTax[to]
        ) {
            super._update(from, to, value);
            return;
        }

        (uint256 burnAmount, uint256 buybackAmount, uint256 liquidityAmount, uint256 totalTax) =
            calculateTax(value);
        uint256 netAmount = value - totalTax;
        uint256 contractAmount = buybackAmount + liquidityAmount;

        if (burnAmount > 0) super._update(from, address(0), burnAmount);
        if (contractAmount > 0) super._update(from, address(this), contractAmount);
        super._update(from, to, netAmount);

        // Auto-process once the accumulated tax balance crosses the threshold.
        // `swapping` is false here by construction (early return above).
        if (router != address(0) && balanceOf(address(this)) >= buybackThreshold) {
            _processTaxes();
        }
    }

    // ---- Auto buyback + auto liquidity ------------------------------------
    /// @notice Split the contract's accumulated tax tokens between buyback
    ///         and liquidity in proportion to their tax shares, and execute both.
    function _processTaxes() internal {
        uint256 contractBalance = balanceOf(address(this));
        if (contractBalance == 0 || router == address(0)) return;
        emit TaxesProcessed(contractBalance);
        uint256 taxBase = buybackTaxBps + liquidityTaxBps;
        if (taxBase == 0) return;
        uint256 buybackTokens = (contractBalance * buybackTaxBps) / taxBase;
        uint256 liquidityTokens = contractBalance - buybackTokens;
        swapping = true;
        if (buybackTokens > 0) _doBuyback(buybackTokens);
        if (liquidityTokens > 0) _doLiquidity(liquidityTokens);
        swapping = false;
    }

    /// @dev Swap `tokenAmount` TBULLT -> ETH, use the ETH to buy TBULLT back,
    ///      and burn everything bought. Emits BuybackExecuted.
    function _doBuyback(uint256 tokenAmount) internal {
        IDEXRouter r = IDEXRouter(router);
        address weth = r.WETH();
        address[] memory path = new address[](2);
        path[0] = address(this);
        path[1] = weth;

        _approve(address(this), router, tokenAmount);
        uint256 ethBefore = address(this).balance;
        r.swapExactTokensForETHSupportingFeeOnTransferTokens(
            tokenAmount, 0, path, address(this), block.timestamp
        );
        uint256 ethReceived = address(this).balance - ethBefore;
        if (ethReceived == 0) return;

        address[] memory buyPath = new address[](2);
        buyPath[0] = weth;
        buyPath[1] = address(this);
        uint256 tokensBefore = balanceOf(address(this));
        r.swapExactETHForTokensSupportingFeeOnTransferTokens{value: ethReceived}(
            0, buyPath, address(this), block.timestamp
        );
        uint256 tokensBought = balanceOf(address(this)) - tokensBefore;
        if (tokensBought > 0) _burn(address(this), tokensBought);
        emit BuybackExecuted(tokenAmount, ethReceived, tokensBought);
    }

    /// @dev Swap half of `tokenAmount` -> ETH, add the other half + ETH as liquidity.
    function _doLiquidity(uint256 tokenAmount) internal {
        IDEXRouter r = IDEXRouter(router);
        address weth = r.WETH();
        uint256 half = tokenAmount / 2;
        uint256 otherHalf = tokenAmount - half;

        uint256 ethReceived = 0;
        if (half > 0) {
            address[] memory path = new address[](2);
            path[0] = address(this);
            path[1] = weth;
            _approve(address(this), router, half);
            uint256 ethBefore = address(this).balance;
            r.swapExactTokensForETHSupportingFeeOnTransferTokens(
                half, 0, path, address(this), block.timestamp
            );
            ethReceived = address(this).balance - ethBefore;
        }
        if (otherHalf > 0 && ethReceived > 0) {
            _approve(address(this), router, otherHalf);
            (uint256 amountToken, uint256 amountETH, uint256 liquidity) = r.addLiquidityETH{
                value: ethReceived
            }(address(this), otherHalf, 0, 0, owner(), block.timestamp);
            emit LiquidityAdded(amountToken, amountETH, liquidity);
        }
    }

    // ---- Manual triggers (owner only) -------------------------------------
    /// @notice Manually run buyback + liquidity on the accumulated tax balance.
    function triggerAutoTaxProcessing() external onlyOwner nonReentrant whenNotPaused {
        if (router == address(0)) revert RouterNotSet();
        swapping = true;
        // Reuse the split logic without re-entering _processTaxes' guard flow:
        uint256 contractBalance = balanceOf(address(this));
        uint256 taxBase = buybackTaxBps + liquidityTaxBps;
        if (contractBalance > 0 && taxBase > 0) {
            uint256 buybackTokens = (contractBalance * buybackTaxBps) / taxBase;
            uint256 liquidityTokens = contractBalance - buybackTokens;
            if (buybackTokens > 0) _doBuyback(buybackTokens);
            if (liquidityTokens > 0) _doLiquidity(liquidityTokens);
        }
        swapping = false;
    }

    /// @notice Manually run ONLY the buyback share of the accumulated balance.
    function triggerBuyback() external onlyOwner nonReentrant whenNotPaused {
        if (router == address(0)) revert RouterNotSet();
        uint256 contractBalance = balanceOf(address(this));
        uint256 taxBase = buybackTaxBps + liquidityTaxBps;
        if (contractBalance == 0 || taxBase == 0) return;
        uint256 buybackTokens = (contractBalance * buybackTaxBps) / taxBase;
        swapping = true;
        _doBuyback(buybackTokens);
        swapping = false;
    }

    /// @notice Manually run ONLY the liquidity share of the accumulated balance.
    function triggerLiquidity() external onlyOwner nonReentrant whenNotPaused {
        if (router == address(0)) revert RouterNotSet();
        uint256 contractBalance = balanceOf(address(this));
        uint256 taxBase = buybackTaxBps + liquidityTaxBps;
        if (contractBalance == 0 || taxBase == 0) return;
        uint256 liquidityTokens = contractBalance - (contractBalance * buybackTaxBps) / taxBase;
        swapping = true;
        _doLiquidity(liquidityTokens);
        swapping = false;
    }

    // ---- Owner controls (minimal by design) -------------------------------
    /// @notice Change tax splits. Total is hard-capped at MAX_TAX_BPS (10%).
    function setTaxRates(uint256 _buybackBps, uint256 _liquidityBps, uint256 _burnBps)
        external
        onlyOwner
    {
        uint256 total = _buybackBps + _liquidityBps + _burnBps;
        if (total > MAX_TAX_BPS) revert TaxExceedsCap(total);
        buybackTaxBps = _buybackBps;
        liquidityTaxBps = _liquidityBps;
        burnTaxBps = _burnBps;
        emit TaxRatesUpdated(_buybackBps, _liquidityBps, _burnBps);
    }

    function setRouter(address _router) external onlyOwner {
        if (_router == address(0)) revert ZeroAddress();
        router = _router;
        emit RouterUpdated(_router);
    }

    function setPair(address _pair) external onlyOwner {
        pair = _pair;
        emit PairUpdated(_pair);
    }

    function setBuybackThreshold(uint256 _threshold) external onlyOwner {
        buybackThreshold = _threshold;
        emit BuybackThresholdUpdated(_threshold);
    }

    function setExcludedFromTax(address account, bool excluded) external onlyOwner {
        if (account == address(0)) revert ZeroAddress();
        isExcludedFromTax[account] = excluded;
        emit ExcludedFromTaxUpdated(account, excluded);
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    // Accept ETH from the router (token -> ETH swaps pay the contract).
    receive() external payable {}
}
