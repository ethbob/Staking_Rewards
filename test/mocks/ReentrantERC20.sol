// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice Receives a callback on every incoming transfer (like ERC-777 hooks).
interface ITransferHook {
    function onTokenReceived() external;
}

/// @notice ERC-20 that calls `onTokenReceived` on the recipient if it is the registered hook contract.
///         Lets a test hand control to an attacker in the middle of a payout.
contract ReentrantERC20 is ERC20 {
    address public hook;

    constructor() ERC20("Hook Token", "HOOK") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setHook(address hook_) external {
        hook = hook_;
    }

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (to == hook && from != address(0)) ITransferHook(to).onTokenReceived();
    }
}
