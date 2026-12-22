// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {VestingVault} from "../src/VestingVault.sol";
import {HookToken} from "./VestingVault.t.sol";

contract Handler is Test {
    HookToken public token;
    VestingVault public vault;

    constructor() {
        token = new HookToken();
        vault = new VestingVault(token);
    }

    function create(uint96 amount, uint32 cliff, uint32 duration, bool revocable) external {
        uint256 a = bound(amount, 1, type(uint96).max);
        uint64 d = uint64(bound(duration, 1, 1000 days));
        token.mint(address(vault), a);
        address who = address(uint160(0x1000 + a % 3));
        vault.createSchedule(who, a, uint64(block.timestamp), uint64(bound(cliff, 0, d)), d, revocable);
    }

    function release(uint256 id) external {
        if (vault.scheduleCount() == 0) return;
        id = bound(id, 1, vault.scheduleCount());
        if (vault.releasable(id) != 0) vault.release(id);
    }

    function revoke(uint256 id) external {
        if (vault.scheduleCount() == 0) return;
        id = bound(id, 1, vault.scheduleCount());
        (,,,,,,, bool revocable, bool revoked) = vault.schedules(id);
        if (revocable && !revoked) vault.revoke(id);
    }

    function withdraw() external {
        if (token.balanceOf(address(vault)) > vault.totalAllocated()) vault.withdrawUnallocated(address(0xBEEF));
    }

    function warp(uint32 delta) external {
        vm.warp(block.timestamp + bound(delta, 1, 100 days));
    }

    function outstanding() external view returns (uint256 sum) {
        for (uint256 id = 1; id <= vault.scheduleCount(); ++id) {
            (, uint256 total, uint256 released,,,,,, bool revoked) = vault.schedules(id);
            sum += (revoked ? vault.vestedAmount(id) : total) - released;
        }
    }
}

contract VestingVaultInvariantTest is Test {
    Handler handler;

    function setUp() public {
        handler = new Handler();
        targetContract(address(handler));
        bytes4[] memory s = new bytes4[](5);
        s[0] = Handler.create.selector;
        s[1] = Handler.release.selector;
        s[2] = Handler.revoke.selector;
        s[3] = Handler.withdraw.selector;
        s[4] = Handler.warp.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: s}));
    }

    function invariant_Solvent() public view {
        assertGe(handler.token().balanceOf(address(handler.vault())), handler.vault().totalAllocated());
    }

    function invariant_AllocationMatchesSchedules() public view {
        assertEq(handler.vault().totalAllocated(), handler.outstanding());
    }
}
