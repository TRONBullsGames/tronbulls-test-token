// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../TronBullsTestToken.sol";

/// @notice Test-only attacker: on receiving ETH from the token contract during
///         a buyback swap, it tries to re-enter triggerAutoTaxProcessing().
///         A correct token must reject the re-entry (nonReentrant) and the
///         original swap must still complete.
contract ReentrancyAttacker {
    TronBullsTestToken public immutable token;
    bool public reentered;
    bool public reentryReverted;

    constructor(address _token) {
        token = TronBullsTestToken(payable(_token));
    }

    // Called when the mock router pays ETH to... (see test: attacker is set
    // as the router's ETH recipient is the token, so this contract instead
    // attacks via a direct call path — see test notes). This receive hook
    // attempts re-entry if it ever receives ETH while a swap is in flight.
    receive() external payable {
        if (!reentered) {
            reentered = true;
            try token.triggerAutoTaxProcessing() {
                // If this succeeds, the guard failed.
            } catch {
                reentryReverted = true;
            }
        }
    }

    /// @notice Direct re-entry attempt from an EOA-style call (no ETH involved).
    function attack() external {
        try token.triggerAutoTaxProcessing() {
        } catch {
            reentryReverted = true;
        }
    }
}
