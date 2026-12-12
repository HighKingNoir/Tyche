// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";


interface ISafe {
    function execTransactionFromModule(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation
    ) external returns (bool success);
}

interface AggregatorV3Interface {
    function decimals() external view returns (uint8);
 
    function latestRoundData()
        external
        view
        returns (
            uint80 roundId,
            int256 answer,
            uint256 startedAt,
            uint256 updatedAt,
            uint80 answeredInRound
        );
}

contract SafeLifiAutomationModule {
    using SafeERC20 for IERC20;

    address public immutable safe = 0x5dd76AfEF498Fab393dC0115346B201033F6547C;
    address public immutable lifiDiamond = 0x1231DEB6f5749EF6cE6943a275A1D3E7486F4EaE;
    address public immutable executor;
    address public immutable recipient;

    IERC20 public immutable polygonUsdc = IERC20(0x3c499c542cEF5E3811e1192ce70d8cC03d5c3359);
    IERC20 public immutable polygonMana = IERC20(0xA1c57f48F0Deb89f569dFbE6E2B7f46D33606fD4);

    AggregatorV3Interface public immutable manaUsdFeed = AggregatorV3Interface(0xA1CbF3Fe43BC3501e3Fc4b573e822c70e76A7512);
    AggregatorV3Interface public immutable usdcUsdFeed = AggregatorV3Interface(0xfE4A8cc5b5B2366C1B58Bea3858e81843581b2F7);

    uint256 private immutable MANA_TO_USDC_SCALE = 1e12; // 18 decimals -> 6 decimals
    uint256 public immutable MAX_ORACLE_AGE = 1 hours;
    uint256 public immutable maxSlippageBps = 300;
    uint256 private immutable BPS = 10_000;

    uint256 public immutable COOLDOWN = 1 weeks;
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
    error UnexpectedManaSpent(uint256 spent, uint256 approved);
    error InvalidOraclePrice(address feed);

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

    
        nextAvailableActionTime = block.timestamp + COOLDOWN - MAX_ORACLE_AGE;

        // Enforce 1/2 cap of current Safe MANA balance on-chain
        uint256 manaBefore  = polygonMana.balanceOf(safe);
        uint256 maxHalf = manaBefore / 2;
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

        // 4. Verify output against the oracle price floor (and the executor's own minimum)
        (uint256 manaSpent, uint256 usdcReceived) = _verifyOutput(
            manaBefore,
            usdcBefore,
            swapAmount,
            minUsdcOut
        );

 
        // 5. Forward the USDC to the hardcoded recipient
        _execSafeCall(
            address(polygonUsdc),
            abi.encodeCall(IERC20.transfer, (recipient, usdcReceived)),
            IERC20.transfer.selector
        );

        emit ManaSwappedAndSent(
            manaSpent,
            usdcReceived,
            nextAvailableActionTime
        );
    }

    function _verifyOutput(
        uint256 manaBefore,
        uint256 usdcBefore,
        uint256 swapAmount,
        uint256 minUsdcOut
    ) internal view returns (uint256 manaSpent, uint256 usdcReceived) {
        // Price the MANA that actually left the Safe, not the amount the executor claimed.
        manaSpent = manaBefore - polygonMana.balanceOf(safe);
        if (manaSpent == 0 || manaSpent > swapAmount) {
            revert UnexpectedManaSpent(manaSpent, swapAmount);
        }
 
        uint256 floorOut = oracleMinUsdcOut(manaSpent);
        uint256 requiredMin = minUsdcOut > floorOut ? minUsdcOut : floorOut;
 
        usdcReceived = polygonUsdc.balanceOf(safe) - usdcBefore;
        if (usdcReceived < requiredMin) {
            revert InsufficientUsdcOutput(usdcReceived, requiredMin);
        }
    }

    function oracleMinUsdcOut(uint256 manaAmount) public view returns (uint256) {
        uint256 manaUsd = _oraclePrice(manaUsdFeed);
        uint256 usdcUsd = _oraclePrice(usdcUsdFeed);
 
        // USD value / USDC price, rescaled from 18 to 6 decimals. Both feeds are 8 decimals,
        // so the 1e8 factors cancel.
        uint256 expectedUsdc = (manaAmount * manaUsd) / (usdcUsd * MANA_TO_USDC_SCALE);
        return (expectedUsdc * (BPS - maxSlippageBps)) / BPS;
    }

    function _oraclePrice(AggregatorV3Interface feed) internal view returns (uint256) {
        (, int256 answer, , uint256 updatedAt, ) = feed.latestRoundData();
        if (
            answer <= 0 ||
            updatedAt > block.timestamp ||
            block.timestamp - updatedAt > MAX_ORACLE_AGE
        ) {
            revert InvalidOraclePrice(address(feed));
        }
        return uint256(answer);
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
