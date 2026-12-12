// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";


interface ISafe {
    function execTransactionFromModule(
        address to,
        uint256 value,
        bytes calldata data,
        uint256 operation 
    ) external returns (bool success);
}

contract SafeLifiAutomationModule {
    using SafeERC20 for IERC20;

    address public immutable safe = 0x5dd76AfEF498Fab393dC0115346B201033F6547C;
    address public immutable lifiDiamond = 0x1231DEB6f5749EF6cE6943a275A1D3E7486F4EaE;
    address public immutable executor;
    address public immutable recipient;

    IERC20 public immutable polygonUsdc = IERC20(0x3c499c542cEF5E3811e1192ce70d8cC03d5c3359);
    IERC20 public immutable polygonMana = IERC20(0xA1c57f48F0Deb89f569dFbE6E2B7f46D33606fD4);

    uint256 public constant COOLDOWN = 1 weeks;
    uint256 public nextAvailableActionTime;
    bool public shutdown;

    event ManaSwappedAndSent(
        uint256 manaSwapped,
        uint256 usdcSent,
        uint256 nextAvailableTimestamp
    );
    event ContractShutdown(address indexed caller);

    error UnauthorizedCaller(address caller);
    error CooldownNotElapsed(uint256 currentTimestamp, uint256 availableAt);
    error ContractIsShutdown();
    error ZeroAddress();
    error InvalidAmount(uint256 requested, uint256 maxAllowed);
    error InvalidCalldata();
    error SafeCallFailed(bytes4 selector);
    error InsufficientUsdcOutput(uint256 received, uint256 minimum);

    constructor(address _executor, address _recipient) {
        if (_executor == address(0) || _recipient == address(0)) {
            revert ZeroAddress();
        }
        executor = _executor;
        recipient = _recipient;
        nextAvailableActionTime = block.timestamp;
    }

    function shutdownContract() external {
        if (msg.sender != executor && msg.sender != safe) {
            revert UnauthorizedCaller(msg.sender);
        }
        shutdown = true;
        emit ContractShutdown(msg.sender);
    }


    function executeAutomatedSwap(
        uint256 swapAmount,
        bytes calldata lifiCalldata,
        uint256 minUsdcOut
    ) external {
        if (msg.sender != executor) revert UnauthorizedCaller(msg.sender);
        if (shutdown) revert ContractIsShutdown();
        if (block.timestamp < nextAvailableActionTime) {
            revert CooldownNotElapsed(block.timestamp, nextAvailableActionTime);
        }

        // Enforce 1/2 cap of current Safe MANA balance on-chain
        uint256 manaBalance = polygonMana.balanceOf(safe);
        uint256 maxHalf = manaBalance / 2;
        if (swapAmount == 0 || swapAmount > maxHalf) {
            revert InvalidAmount(swapAmount, maxHalf);
        }
        if (lifiCalldata.length < 4) revert InvalidCalldata();

        uint256 usdcBefore = polygonUsdc.balanceOf(safe);

        // 1. Approve LI.FI Diamond from Safe for exact swapAmount
        _execSafeCall(
            address(polygonMana),
            abi.encodeCall(IERC20.approve, (lifiDiamond, swapAmount)),
            IERC20.approve.selector
        );

        // 2. Execute LI.FI swap calldata (must send output USDC to `safe`)
        _execSafeCall(
            lifiDiamond,
            lifiCalldata,
            bytes4(lifiCalldata[:4])
        );

        // 3. Reset approval back to 0
        _execSafeCall(
            address(polygonMana),
            abi.encodeCall(IERC20.approve, (lifiDiamond, 0)),
            IERC20.approve.selector
        );

        // 4. Verify USDC received and transfer to hardcoded recipient
        uint256 usdcAfter = polygonUsdc.balanceOf(safe);
        uint256 usdcReceived = usdcAfter - usdcBefore;
        if (usdcReceived < minUsdcOut) {
            revert InsufficientUsdcOutput(usdcReceived, minUsdcOut);
        }

        _execSafeCall(
            address(polygonUsdc),
            abi.encodeCall(IERC20.transfer, (recipient, usdcReceived)),
            IERC20.transfer.selector
        );

        nextAvailableActionTime = block.timestamp + COOLDOWN;
        emit ManaSwappedAndSent(
            swapAmount,
            usdcReceived,
            nextAvailableActionTime
        );
    }

    function _execSafeCall(
        address target,
        bytes memory data,
        bytes4 selector
    ) internal {
        bool ok = ISafe(safe).execTransactionFromModule(target, 0, data, 0);
        if (!ok) revert SafeCallFailed(selector);
    }
}