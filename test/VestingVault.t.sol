// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {VestingVault} from "../src/VestingVault.sol";

/// Test token with an ERC-777-like receive callback.
contract HookToken is ERC20 {
    address public hook;

    constructor() ERC20("Hook", "HOOK") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setHook(address h) external {
        hook = h;
    }

    function _update(address from, address to, uint256 amount) internal override {
        super._update(from, to, amount);
        if (to == hook && to != address(0)) Attacker(to).onReceive();
    }
}

contract Attacker {
    VestingVault immutable vault;
    uint256 public id;
    bytes4 public reentryError;

    constructor(VestingVault v) {
        vault = v;
    }

    function setId(uint256 id_) external {
        id = id_;
    }

    function onReceive() external {
        try vault.release(id) {}
        catch (bytes memory reason) {
            reentryError = bytes4(reason);
        }
    }
}

contract VestingVaultTest is Test {
    HookToken token;
    VestingVault vault;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    uint256 constant TOTAL = 1_000_000;
    uint64 constant START = 10_000;

    function setUp() public {
        vm.warp(START - 100);
        token = new HookToken();
        vault = new VestingVault(token);
        token.mint(address(vault), TOTAL);
    }

    function _create(bool revocable) internal returns (uint256) {
        return vault.createSchedule(alice, TOTAL, START, 200, 1000, revocable);
    }

    function test_FormulaTable() public {
        uint256 id = _create(true);
        uint256[7] memory times =
            [uint256(START - 10), START + 199, START + 200, START + 500, START + 777, START + 1000, START + 5000];
        uint256[7] memory expected = [uint256(0), 0, 200_000, 500_000, 777_000, TOTAL, TOTAL];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            assertEq(vault.vestedAmount(id), expected[i]);
        }
    }

    function test_RoundsDown() public {
        uint256 id = vault.createSchedule(alice, 1000, START, 0, 3, false);
        vm.warp(START + 1);
        assertEq(vault.vestedAmount(id), 333);
        vm.warp(START + 2);
        assertEq(vault.vestedAmount(id), 666);
        vm.warp(START + 3);
        assertEq(vault.vestedAmount(id), 1000);
    }

    function test_CliffEqualsDuration() public {
        uint256 id = vault.createSchedule(alice, TOTAL, START, 100, 100, false);
        vm.warp(START + 99);
        assertEq(vault.vestedAmount(id), 0);
        vm.warp(START + 100);
        assertEq(vault.vestedAmount(id), TOTAL);
    }

    function test_RepeatedReleasePaysExactlyTotal() public {
        uint256 id = _create(false);
        for (uint256 t = 333; t <= 1332; t += 333) {
            vm.warp(START + t);
            vm.prank(bob);
            vault.release(id);
        }
        assertEq(token.balanceOf(alice), TOTAL);
        assertEq(token.balanceOf(bob), 0);
        assertEq(vault.totalAllocated(), 0);
    }

    function test_ReleaseNothingReverts() public {
        uint256 id = _create(false);
        vm.expectRevert(VestingVault.NothingToRelease.selector);
        vault.release(id);
    }

    function test_UnknownIdReverts() public {
        bytes memory err = abi.encodeWithSelector(VestingVault.UnknownSchedule.selector, 7);
        vm.expectRevert(err);
        vault.vestedAmount(7);
        vm.expectRevert(err);
        vault.releasable(7);
        vm.expectRevert(err);
        vault.release(7);
        vm.expectRevert(err);
        vault.revoke(7);
    }

    function test_InputValidation() public {
        vm.expectRevert(VestingVault.ZeroAddress.selector);
        vault.createSchedule(address(0), 1, START, 0, 1, false);
        vm.expectRevert(VestingVault.ZeroAmount.selector);
        vault.createSchedule(alice, 0, START, 0, 1, false);
        vm.expectRevert(VestingVault.ZeroDuration.selector);
        vault.createSchedule(alice, 1, START, 0, 0, false);
        vm.expectRevert(VestingVault.CliffExceedsDuration.selector);
        vault.createSchedule(alice, 1, START, 2, 1, false);
    }

    function test_CannotOverAllocate() public {
        _create(false);
        vm.expectRevert(abi.encodeWithSelector(VestingVault.InsufficientUnallocated.selector, 0, 1));
        vault.createSchedule(bob, 1, START, 0, 1, false);
    }

    function test_RevokeBeforeCliff() public {
        uint256 id = _create(true);
        vm.warp(START + 100);
        vault.revoke(id);
        assertEq(token.balanceOf(address(this)), TOTAL);
        vm.warp(START + 5000);
        assertEq(vault.releasable(id), 0);
        assertEq(vault.totalAllocated(), 0);
    }

    function test_RevokeMidwayFreezes() public {
        uint256 id = _create(true);
        vm.warp(START + 500);
        vault.revoke(id);
        assertEq(token.balanceOf(address(this)), TOTAL / 2);
        vm.warp(START + 10 * 365 days);
        assertEq(vault.vestedAmount(id), TOTAL / 2);
        vault.release(id);
        assertEq(token.balanceOf(alice), TOTAL / 2);
        vm.expectRevert(VestingVault.NothingToRelease.selector);
        vault.release(id);
    }

    function test_RevokeAfterReleaseKeepsAccounting() public {
        uint256 id = _create(true);
        vm.warp(START + 300);
        vault.release(id);
        vm.warp(START + 600);
        vault.revoke(id);
        assertEq(vault.releasable(id), 300_000);
        assertEq(vault.totalAllocated(), 300_000);
    }

    function test_RevokeAfterEndReturnsZero() public {
        uint256 id = _create(true);
        vm.warp(START + 1000);
        vault.revoke(id);
        assertEq(token.balanceOf(address(this)), 0);
        assertEq(vault.releasable(id), TOTAL);
    }

    function test_RevokeRestrictions() public {
        uint256 id = _create(false);
        vm.expectRevert(VestingVault.NotRevocable.selector);
        vault.revoke(id);

        token.mint(address(vault), TOTAL);
        uint256 id2 = _create(true);
        vault.revoke(id2);
        vm.expectRevert(VestingVault.AlreadyRevoked.selector);
        vault.revoke(id2);
    }

    function test_OnlyOwner() public {
        uint256 id = _create(true);
        bytes memory err = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, bob);
        vm.startPrank(bob);
        vm.expectRevert(err);
        vault.createSchedule(bob, 1, START, 0, 1, false);
        vm.expectRevert(err);
        vault.revoke(id);
        vm.expectRevert(err);
        vault.withdrawUnallocated(bob);
        vm.stopPrank();
    }

    function test_WithdrawUnallocatedKeepsPromised() public {
        _create(false);
        vm.expectRevert(VestingVault.NothingToWithdraw.selector);
        vault.withdrawUnallocated(bob);
        token.mint(address(vault), 55);
        assertEq(vault.withdrawUnallocated(bob), 55);
        assertEq(token.balanceOf(address(vault)), TOTAL);
    }

    function test_TransferSchedule() public {
        uint256 first = vault.createSchedule(alice, 1000, START, 0, 100, false);
        uint256 second = vault.createSchedule(alice, 1000, START, 0, 100, false);
        vm.warp(START + 50);
        vault.release(first);

        vm.prank(bob);
        vm.expectRevert(VestingVault.NotBeneficiary.selector);
        vault.transferSchedule(first, bob);

        vm.startPrank(alice);
        vm.expectRevert(VestingVault.ZeroAddress.selector);
        vault.transferSchedule(first, address(0));
        vault.transferSchedule(first, bob);
        vm.stopPrank();

        assertEq(vault.schedulesOf(alice).length, 1);
        assertEq(vault.schedulesOf(alice)[0], second);
        assertEq(vault.schedulesOf(bob)[0], first);

        vm.warp(START + 100);
        vault.release(first);
        assertEq(token.balanceOf(alice), 500);
        assertEq(token.balanceOf(bob), 500);
    }

    function test_ReentrancyBlocked() public {
        Attacker attacker = new Attacker(vault);
        uint256 id = vault.createSchedule(address(attacker), TOTAL, START, 0, 1000, false);
        attacker.setId(id);
        token.setHook(address(attacker));
        vm.warp(START + 500);
        vault.release(id);
        assertEq(token.balanceOf(address(attacker)), TOTAL / 2);
        assertEq(attacker.reentryError(), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
    }

    function testFuzz_VestedBoundedAndMonotonic(uint256 amount, uint64 cliff, uint64 duration, uint64 t1, uint64 t2)
        public
    {
        amount = bound(amount, 1, type(uint256).max - TOTAL);
        duration = uint64(bound(duration, 1, type(uint64).max));
        cliff = uint64(bound(cliff, 0, duration));
        t1 = uint64(bound(t1, 0, type(uint64).max - 1));
        t2 = uint64(bound(t2, t1, type(uint64).max - 1));
        token.mint(address(vault), amount);
        uint256 id = vault.createSchedule(alice, amount, START, cliff, duration, false);

        vm.warp(t1);
        uint256 v1 = vault.vestedAmount(id);
        vm.warp(t2);
        uint256 v2 = vault.vestedAmount(id);
        assertLe(v1, v2);
        assertLe(v2, amount);
    }
}
