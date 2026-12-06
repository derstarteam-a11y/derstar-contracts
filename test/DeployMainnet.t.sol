// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {DeployMainnet} from "../script/DeployMainnet.s.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockAggregator} from "../src/mocks/MockAggregator.sol";
import {OptionType} from "../src/types/DerstarTypes.sol";

contract DeployMainnetTest is Test {
    DeployMainnet internal s;
    DeployMainnet.Env internal e;
    address internal keeper = makeAddr("keeper");
    address internal safe;
    bytes32 internal constant ADMIN = 0x00;
    bytes32 internal constant GUARDIAN = keccak256("GUARDIAN_ROLE");

    function setUp() public {
        vm.chainId(42161);
        s = new DeployMainnet();
        safe = address(new MockERC20("not a safe, just code", "SAFE", 0, 0, address(this)));
        e.deployer = address(s);
        e.keeper = keeper;
        e.safe = safe;
        e.usdc = address(new MockERC20("USDC", "USDC", 6, 0, address(this)));
        e.wbtc = address(new MockERC20("WBTC", "WBTC", 8, 0, address(this)));
        e.weth = address(new MockERC20("WETH", "WETH", 18, 0, address(this)));
        e.btcFeed = _feed(104_000e8);
        e.ethFeed = _feed(3_100e8);
        e.sequencerFeed = _feed(0);
        e.delay = 48 hours;
    }

    function _feed(int256 price) internal returns (address) {
        MockAggregator f = new MockAggregator(8, "feed", address(this));
        if (price > 0) f.pushPrice(price);
        return address(f);
    }

    function test_deployLeavesTheDeployerNothing() public {
        s.check(e);
        DeployMainnet.Deployed memory d = s.deploy(e);
        address tl = address(d.timelock);

        address[8] memory admin = [
            address(d.registry),
            address(d.oracle),
            address(d.ivFeed),
            address(d.clearing),
            address(d.book),
            address(d.btcCalls),
            address(d.ethCalls),
            address(d.puts)
        ];
        for (uint256 i; i < 8; ++i) {
            assertFalse(_has(admin[i], ADMIN, address(s)), "deployer kept admin");
            assertTrue(_has(admin[i], ADMIN, tl), "timelock is admin");
        }
        address[4] memory guarded = [address(d.clearing), address(d.btcCalls), address(d.ethCalls), address(d.puts)];
        for (uint256 i; i < 4; ++i) {
            assertFalse(_has(guarded[i], GUARDIAN, address(s)), "deployer kept guardian");
            assertTrue(_has(guarded[i], GUARDIAN, safe), "safe is guardian");
        }

        // Keeper: listing and IV only.
        assertTrue(d.registry.hasRole(d.registry.SERIES_ROLE(), keeper));
        assertTrue(d.ivFeed.hasRole(d.ivFeed.PUBLISHER_ROLE(), keeper));
        assertFalse(d.ivFeed.hasRole(ADMIN, keeper));

        // Wiring.
        assertEq(d.clearing.feeRecipient(), address(d.collector));
        assertEq(d.clearing.orderBook(), address(d.book));
        assertEq(d.registry.quoteToken(), e.usdc);
        assertEq(d.registry.demoInterval(), 0);
        assertTrue(d.book.hasRole(d.book.EXECUTOR_ROLE(), address(d.stops)));
        assertEq(d.agents.book(), address(d.book), "API wallets wired to the book");
        assertEq(d.agents.stops(), address(d.stops));
        assertEq(address(d.agents.ivFeed()), address(d.ivFeed));
        assertTrue(d.book.hasRole(d.book.EXECUTOR_ROLE(), address(d.puts)));
        assertTrue(d.clearing.isVault(address(d.btcCalls)) && d.clearing.isVault(address(d.puts)));
        assertTrue(d.registry.isCollateral(e.wbtc) && d.registry.isCollateral(e.weth));
        // Vaults start empty: no seeded or donated funds.
        assertEq(d.puts.totalSupply(), 0);
        assertEq(d.clearing.freeBalance(address(d.btcCalls), e.usdc), 0);
    }

    function _has(address target, bytes32 role, address who) internal view returns (bool) {
        (bool ok, bytes memory r) = target.staticcall(abi.encodeWithSignature("hasRole(bytes32,address)", role, who));
        return ok && abi.decode(r, (bool));
    }

    function test_checkStopsOnWrongInputs() public {
        DeployMainnet.Env memory bad = e;
        bad.wbtc = e.usdc; // 6 decimals where WBTC has 8
        vm.expectRevert(bytes("WBTC: wrong decimals"));
        s.check(bad);

        bad = e;
        bad.keeper = address(s);
        vm.expectRevert(bytes("KEEPER: own wallet"));
        s.check(bad);

        bad = e;
        bad.safe = makeAddr("eoa");
        vm.expectRevert(bytes("SAFE must be a deployed multisig"));
        s.check(bad);

        bad = e;
        bad.ethFeed = e.sequencerFeed; // a feed with no price yet
        vm.expectRevert();
        s.check(bad);

        bad = e;
        bad.delay = 1 hours;
        vm.expectRevert(bytes("TIMELOCK_DELAY below 24 h"));
        s.check(bad);

        vm.chainId(421614);
        vm.expectRevert(bytes("wrong chain"));
        s.check(e);
    }
}
