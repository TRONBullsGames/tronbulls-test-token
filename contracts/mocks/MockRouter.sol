// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Deterministic mock of a Uniswap-V2-style router, for LOCAL TESTS ONLY.
/// @dev Fixed rate: 10,000 TBULLT = 1 ETH (and 1 ETH = 10,000 TBULLT).
///      The mock must be funded with ETH (to pay token->ETH swaps) and with
///      TBULLT (to pay ETH->token buybacks) before buyback tests run.
///      It holds no real pricing, no slippage, no reserves — it is not a DEX.
contract MockRouter {
    address public immutable weth;
    uint256 public constant TOKENS_PER_ETH = 10_000;

    uint256 public totalLiquidityTokens;
    uint256 public totalLiquidityETH;
    uint256 public liquidityCalls;
    uint256 public swapTokensForEthCalls;
    uint256 public swapEthForTokensCalls;

    event MockSwapTokensForETH(address indexed token, uint256 amountIn, uint256 amountOut);
    event MockSwapETHForTokens(uint256 ethIn, uint256 tokensOut);
    event MockAddLiquidity(address indexed token, uint256 amountToken, uint256 amountETH);

    constructor(address _weth) {
        weth = _weth;
    }

    function WETH() external view returns (address) {
        return weth;
    }

    function getAmountsOut(uint256 amountIn, address[] calldata path)
        external
        view
        returns (uint256[] memory amounts)
    {
        amounts = new uint256[](2);
        amounts[0] = amountIn;
        if (path[0] == weth) {
            amounts[1] = amountIn * TOKENS_PER_ETH; // ETH -> tokens
        } else {
            amounts[1] = amountIn / TOKENS_PER_ETH; // tokens -> ETH
        }
    }

    function swapExactTokensForETHSupportingFeeOnTransferTokens(
        uint256 amountIn,
        uint256 /* amountOutMin */,
        address[] calldata path,
        address to,
        uint256 /* deadline */
    ) external {
        IERC20(path[0]).transferFrom(msg.sender, address(this), amountIn);
        uint256 amountOut = amountIn / TOKENS_PER_ETH;
        require(address(this).balance >= amountOut, "MockRouter: insufficient ETH");
        swapTokensForEthCalls++;
        (bool ok, ) = payable(to).call{value: amountOut}("");
        require(ok, "MockRouter: ETH transfer failed");
        emit MockSwapTokensForETH(path[0], amountIn, amountOut);
    }

    function swapExactETHForTokensSupportingFeeOnTransferTokens(
        uint256 /* amountOutMin */,
        address[] calldata path,
        address to,
        uint256 /* deadline */
    ) external payable {
        uint256 tokensOut = msg.value * TOKENS_PER_ETH;
        require(
            IERC20(path[1]).balanceOf(address(this)) >= tokensOut,
            "MockRouter: insufficient token reserve"
        );
        swapEthForTokensCalls++;
        IERC20(path[1]).transfer(to, tokensOut);
        emit MockSwapETHForTokens(msg.value, tokensOut);
    }

    function addLiquidityETH(
        address token,
        uint256 amountTokenDesired,
        uint256 /* amountTokenMin */,
        uint256 /* amountETHMin */,
        address /* to */,
        uint256 /* deadline */
    ) external payable returns (uint256 amountToken, uint256 amountETH, uint256 liquidity) {
        IERC20(token).transferFrom(msg.sender, address(this), amountTokenDesired);
        totalLiquidityTokens += amountTokenDesired;
        totalLiquidityETH += msg.value;
        liquidityCalls++;
        emit MockAddLiquidity(token, amountTokenDesired, msg.value);
        return (amountTokenDesired, msg.value, amountTokenDesired);
    }

    receive() external payable {}
}
