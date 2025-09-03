// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import "./Interfaces.sol";

contract FujiHub {
  ITeleporter public immutable teleporter;
  ICCIP      public immutable ccip;
  address    public immutable ccipRouter;

  constructor(
    address _teleporter,
    address _ccip,
    address _ccipRouter
  ) {
    teleporter = ITeleporter(_teleporter);
    ccip       = ICCIP(_ccip);
    ccipRouter = _ccipRouter;
  }

  /// @notice Called by Teleporter when bridging _from_ Avalanche
  function teleporter_receive(
    address token,
    uint256 amount,
    bytes calldata payload
  ) external {
    // payload already contains the final-swap info & target chain ID
    _route(token, amount, payload);
  }

  /// @notice Called by CCIP when bridging _from_ Arbitrum
  function ccipReceive(
    address, /* sender */
    bytes memory payload,
    address token,
    uint256 amount
  ) external {
    _route(token, amount, payload);
  }

  function _route(
    address token,
    uint256 amount,
    bytes memory payload
  ) internal {
    // unpack: (user, tokenOut, minOut, adapter, dexData, dstChainId)
    (
      address user,
      address tokenOut,
      uint256 minOut,
      address adapter,
      bytes memory dexData,
      uint32 dstChainId
    ) = abi.decode(payload, (address, address, uint256, address, bytes, uint32));

    // re-encode for the next hop, appending the same user+swap info
    bytes memory nextPayload = abi.encode(
      user, tokenOut, minOut, adapter, dexData
    );

    if (dstChainId == /* Avalanche’s Teleporter chainId */) {
      // send back via Teleporter to AvalancheRouter
      IERC20(token).approve(address(teleporter), amount);
      teleporter.deposit(
        amount,
        token,
        dstChainId,
        abi.encodePacked(user),   // they’ll catch it in their teleporter_receive
        nextPayload
      );
    } else {
      // send via CCIP to ArbitrumRouter
      IERC20(token).approve(ccipRouter, amount);
      ICCIP.EVM2AnyMessage memory msgCCIP = ICCIP.EVM2AnyMessage({
        to           : user,     // they catch it in ccipReceive()
        data         : nextPayload,
        tokenAddress : token,
        tokenValue   : amount
      });
      ccip.send(msgCCIP, ccipRouter, "");
    }
  }
}
