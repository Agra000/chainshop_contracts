// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title MockReentrantUSDT (Khusus Pengujian Keamanan)
/// @notice Mock ERC-20 dengan callback hook saat `transfer` / `transferFrom` untuk menguji
///         serangan same-function & cross-function re-entrancy terhadap ChainShopEscrow.
contract MockReentrantUSDT is ERC20 {
    address public attackTarget;
    bytes public attackCalldata;
    bool public attackOnTransfer;
    bool public attackOnTransferFrom;
    bool public lastAttackSucceeded;
    bytes public lastAttackReturnData;

    constructor() ERC20("Reentrant Mock USDT", "rmUSDT") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function armAttack(
        address target,
        bytes calldata data,
        bool onTransfer,
        bool onTransferFrom
    ) external {
        attackTarget = target;
        attackCalldata = data;
        attackOnTransfer = onTransfer;
        attackOnTransferFrom = onTransferFrom;
        lastAttackSucceeded = false;
        delete lastAttackReturnData;
    }

    function disarm() external {
        attackOnTransfer = false;
        attackOnTransferFrom = false;
    }

    function transfer(address to, uint256 value) public override returns (bool) {
        bool ok = super.transfer(to, value);
        if (attackOnTransfer && attackTarget != address(0)) {
            attackOnTransfer = false; // cegah infinite loop, cukup 1 kali percobaan re-enter
            (bool success, bytes memory ret) = attackTarget.call(attackCalldata);
            lastAttackSucceeded = success;
            lastAttackReturnData = ret;
        }
        return ok;
    }

    function transferFrom(address from, address to, uint256 value) public override returns (bool) {
        bool ok = super.transferFrom(from, to, value);
        if (attackOnTransferFrom && attackTarget != address(0)) {
            attackOnTransferFrom = false;
            (bool success, bytes memory ret) = attackTarget.call(attackCalldata);
            lastAttackSucceeded = success;
            lastAttackReturnData = ret;
        }
        return ok;
    }
}
