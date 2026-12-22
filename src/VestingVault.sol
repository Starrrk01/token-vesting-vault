// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title VestingVault — token vesting with cliff, linear unlock and revocation
/// @notice One vault holds tokens for many beneficiaries. The owner (e.g. the project team)
///         creates schedules; beneficiaries (team, investors, advisors) receive tokens over time.
contract VestingVault is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============================================================
    //  PROVIDED PART (identical to the student starter file)
    // ============================================================
    struct Schedule {
        address beneficiary;
        uint256 total;      // total tokens promised
        uint256 released;   // tokens already paid out
        uint64 start;       // unix time when vesting starts
        uint64 cliff;       // seconds after `start` before ANY token vests
        uint64 duration;    // seconds after `start` when 100% is vested
        uint64 revokedAt;   // 0 while not revoked
        bool revocable;
        bool revoked;
    }

    IERC20 public immutable token;
    uint256 public scheduleCount;                       // ids start from 1
    uint256 public totalAllocated;                      // tokens promised to beneficiaries and not yet paid out
    mapping(uint256 => Schedule) public schedules;
    mapping(address => uint256[]) private _schedulesOf;

    event ScheduleCreated(uint256 indexed id, address indexed beneficiary, uint256 amount, uint64 start, uint64 cliff, uint64 duration, bool revocable);
    event Released(uint256 indexed id, address indexed beneficiary, uint256 amount);
    event Revoked(uint256 indexed id, uint256 returnedToOwner);
    event ScheduleTransferred(uint256 indexed id, address indexed from, address indexed to);

    constructor(IERC20 token_) Ownable(msg.sender) {
        require(address(token_) != address(0), "zero token");
        token = token_;
    }

    // ============================================================
    //  YOUR CODE STARTS HERE
    // ============================================================

    error ZeroAddress();
    error ZeroAmount();
    error ZeroDuration();
    error CliffExceedsDuration();
    error InsufficientUnallocated(uint256 available, uint256 requested);
    error UnknownSchedule(uint256 id);
    error NothingToRelease();
    error NotRevocable();
    error AlreadyRevoked();
    error NotBeneficiary();
    error NothingToWithdraw();

    /// @notice Creates a vesting schedule backed by tokens already held by the vault. Owner only.
    /// @param beneficiary Address that receives the tokens.
    /// @param amount Total number of tokens promised.
    /// @param start Unix time when vesting starts; may be in the past.
    /// @param cliff Seconds after `start` before anything vests.
    /// @param duration Seconds after `start` when everything is vested.
    /// @param revocable Whether the owner may later take back the unvested part.
    /// @return id Identifier of the new schedule, starting from 1.
    function createSchedule(
        address beneficiary,
        uint256 amount,
        uint64 start,
        uint64 cliff,
        uint64 duration,
        bool revocable
    ) external onlyOwner nonReentrant returns (uint256 id) {
        if (beneficiary == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (duration == 0) revert ZeroDuration();
        if (cliff > duration) revert CliffExceedsDuration();
        uint256 available = token.balanceOf(address(this)) - totalAllocated;
        if (amount > available) revert InsufficientUnallocated(available, amount);

        id = ++scheduleCount;
        schedules[id] = Schedule({
            beneficiary: beneficiary,
            total: amount,
            released: 0,
            start: start,
            cliff: cliff,
            duration: duration,
            revokedAt: 0,
            revocable: revocable,
            revoked: false
        });
        _schedulesOf[beneficiary].push(id);
        totalAllocated += amount;

        emit ScheduleCreated(id, beneficiary, amount, start, cliff, duration, revocable);
    }

    /// @notice Returns how many tokens of a schedule have vested so far, including released ones.
    /// @param id Schedule identifier.
    /// @return Vested amount; frozen at the revocation time for revoked schedules.
    function vestedAmount(uint256 id) public view returns (uint256) {
        return _vested(_get(id));
    }

    /// @notice Returns how many tokens can be released right now.
    /// @param id Schedule identifier.
    /// @return Vested amount minus the amount already released.
    function releasable(uint256 id) public view returns (uint256) {
        Schedule storage s = _get(id);
        return _vested(s) - s.released;
    }

    /// @notice Pays all releasable tokens to the beneficiary. Anyone may call it.
    /// @param id Schedule identifier.
    function release(uint256 id) external nonReentrant {
        Schedule storage s = _get(id);
        uint256 amount = _vested(s) - s.released;
        if (amount == 0) revert NothingToRelease();

        address beneficiary = s.beneficiary;
        s.released += amount;
        totalAllocated -= amount;

        emit Released(id, beneficiary, amount);
        token.safeTransfer(beneficiary, amount);
    }

    /// @notice Cancels future vesting and returns the unvested tokens to the owner. Owner only.
    /// @dev Tokens vested before this call stay claimable through {release}.
    /// @param id Schedule identifier.
    function revoke(uint256 id) external onlyOwner nonReentrant {
        Schedule storage s = _get(id);
        if (!s.revocable) revert NotRevocable();
        if (s.revoked) revert AlreadyRevoked();

        uint256 unvested = s.total - _vested(s);
        s.revoked = true;
        s.revokedAt = uint64(block.timestamp);
        totalAllocated -= unvested;

        emit Revoked(id, unvested);
        if (unvested != 0) token.safeTransfer(owner(), unvested);
    }

    /// @notice Sends tokens that are not promised to any schedule to `to`. Owner only.
    /// @param to Recipient of the unallocated tokens.
    /// @return amount Number of tokens sent.
    function withdrawUnallocated(address to) external onlyOwner nonReentrant returns (uint256 amount) {
        if (to == address(0)) revert ZeroAddress();
        amount = token.balanceOf(address(this)) - totalAllocated;
        if (amount == 0) revert NothingToWithdraw();
        token.safeTransfer(to, amount);
    }

    /// @notice Lists the schedules currently owned by an address. The order is not guaranteed.
    /// @param beneficiary Address to look up.
    /// @return Schedule identifiers.
    function schedulesOf(address beneficiary) external view returns (uint256[] memory) {
        return _schedulesOf[beneficiary];
    }

    /// @notice Hands a schedule over to another address. Only the current beneficiary.
    /// @dev Vested but unreleased tokens move with the schedule.
    /// @param id Schedule identifier.
    /// @param newBeneficiary Address that becomes the beneficiary.
    function transferSchedule(uint256 id, address newBeneficiary) external nonReentrant {
        Schedule storage s = _get(id);
        if (msg.sender != s.beneficiary) revert NotBeneficiary();
        if (newBeneficiary == address(0)) revert ZeroAddress();

        _removeId(_schedulesOf[msg.sender], id);
        _schedulesOf[newBeneficiary].push(id);
        s.beneficiary = newBeneficiary;

        emit ScheduleTransferred(id, msg.sender, newBeneficiary);
    }

    /// @dev Loads a schedule and reverts if it was never created.
    function _get(uint256 id) private view returns (Schedule storage s) {
        s = schedules[id];
        if (s.beneficiary == address(0)) revert UnknownSchedule(id);
    }

    /// @dev Linear vesting measured from `start`. Sums are done in uint256 so they cannot
    ///      overflow uint64; mulDiv keeps `total * elapsed` from overflowing and rounds down.
    function _vested(Schedule storage s) private view returns (uint256) {
        uint256 t = s.revoked ? s.revokedAt : block.timestamp;
        uint256 start = s.start;
        if (t < start + s.cliff) return 0;
        if (t >= start + s.duration) return s.total;
        return Math.mulDiv(s.total, t - start, s.duration);
    }

    /// @dev Swap-and-pop removal of `id` from a beneficiary's list.
    function _removeId(uint256[] storage ids, uint256 id) private {
        uint256 length = ids.length;
        for (uint256 i; i < length; ++i) {
            if (ids[i] == id) {
                ids[i] = ids[length - 1];
                ids.pop();
                return;
            }
        }
    }
}
