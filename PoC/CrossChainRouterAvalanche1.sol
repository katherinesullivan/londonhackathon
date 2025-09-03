// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "./Interfaces.sol";
import "./SwapTypes.sol";

/**
 * @title CrossChainRouterAvalanche
 * @notice Router for Avalanche L1s and C-Chain that integrates Tesseract for intra-Avalanche routing
 * @dev Deployed on Avalanche L1s and Fuji C-Chain
 */
contract CrossChainRouterAvalanche is ICrossChainRouter, Ownable, ReentrancyGuard, Pausable {
    using SafeERC20 for IERC20;

    ITeleporterMessenger public immutable teleporter;
    ITesseractV2 public immutable tesseract;
    IFujiForwarder public fujiForwarder;
    
    uint256 public constant PROTOCOL_FEE_BPS = 10; // 0.1%
    uint256 public constant BPS_DENOMINATOR = 10000;
    uint256 public constant MAX_SLIPPAGE_BPS = 500; // 5%
    
    address public feeRecipient;
    mapping(bytes32 => bool) public supportedAvalancheChains;
    mapping(uint64 => bool) public supportedExternalChains;
    mapping(address => bool) public supportedTokens;
    mapping(bytes32 => SwapTypes.SwapParams) public pendingSwaps;
    
    // Testnet addresses
    bytes32 public constant FUJI_C_CHAIN_ID = 0x7fc93d85c6d62c5b2ac0b519c87010ea5294012d1e407030d6acd0021cac10d5;
    address public constant FUJI_USDC = 0x5425890298aed601595a70AB815c96711a31Bc65; // Fuji USDC
    address public constant FUJI_WAVAX = 0xd00ae08403B9bbb9124bB305C09058E32C39A48c; // Fuji WAVAX
    
    // Events
    event CrossChainSwapInitiated(
        bytes32 indexed swapId,
        address indexed user,
        SwapTypes.ChainPath chainPath,
        uint256 amountIn,
        uint256 estimatedAmountOut
    );
    
    event SwapExecuted(
        bytes32 indexed swapId,
        address indexed recipient,
        address tokenOut,
        uint256 amountOut
    );
    
    event TokensBridged(
        bytes32 indexed swapId,
        address token,
        uint256 amount,
        bytes32 destinationChain
    );

    constructor(
        address _teleporter,
        address _tesseract,
        address _feeRecipient
    ) Ownable(msg.sender) {
        teleporter = ITeleporterMessenger(_teleporter);
        tesseract = ITesseractV2(_tesseract);
        feeRecipient = _feeRecipient;
        
        // Add default supported tokens
        supportedTokens[FUJI_USDC] = true;
        supportedTokens[FUJI_WAVAX] = true;
    }

    /**
     * @notice Initiate a cross-chain swap
     * @param params Swap parameters including routing information
     */
    function initiateSwap(SwapTypes.SwapParams calldata params) 
        external 
        payable 
        nonReentrant 
        whenNotPaused 
        returns (bytes32 swapId) 
    {
        require(params.amountIn > 0, "Invalid amount");
        require(params.chainPath.chains.length >= 1, "Invalid chain path");
        require(supportedTokens[params.tokenIn], "Unsupported input token");
        require(block.timestamp <= params.deadline, "Deadline exceeded");
        
        // Generate unique swap ID
        swapId = keccak256(abi.encodePacked(
            msg.sender,
            block.timestamp,
            params.tokenIn,
            params.amountIn,
            block.chainid
        ));
        
        // Store swap params for later reference
        pendingSwaps[swapId] = params;
        
        // Transfer tokens from user
        IERC20(params.tokenIn).safeTransferFrom(msg.sender, address(this), params.amountIn);
        
        // Calculate and take protocol fee
        uint256 feeAmount = (params.amountIn * PROTOCOL_FEE_BPS) / BPS_DENOMINATOR;
        uint256 amountAfterFee = params.amountIn - feeAmount;
        
        if (feeAmount > 0) {
            IERC20(params.tokenIn).safeTransfer(feeRecipient, feeAmount);
        }
        
        // Determine routing strategy based on destination
        if (_isIntraAvalancheSwap(params.chainPath)) {
            _executeIntraAvalancheSwap(swapId, params, amountAfterFee);
        } else if (_requiresExternalBridge(params.chainPath)) {
            _initiateExternalChainSwap(swapId, params, amountAfterFee);
        } else {
            _executeLocalSwap(swapId, params, amountAfterFee);
        }
        
        emit CrossChainSwapInitiated(
            swapId,
            msg.sender,
            params.chainPath,
            params.amountIn,
            params.minAmountOut
        );
    }

    /**
     * @notice Execute intra-Avalanche swap using Tesseract
     */
    function _executeIntraAvalancheSwap(
        bytes32 swapId,
        SwapTypes.SwapParams calldata params,
        uint256 amountIn
    ) private {
        // If on same chain, just do local swap
        if (params.chainPath.chains.length == 1) {
            _executeLocalSwap(swapId, params, amountIn);
            return;
        }
        
        // For multi-chain Avalanche swaps, bridge to destination chain
        SwapTypes.ChainInfo memory destinationChain = params.chainPath.chains[params.chainPath.chains.length - 1];
        
        // First, swap to bridgeable token if needed using Tesseract
        address bridgeToken = params.tokenIn;
        uint256 bridgeAmount = amountIn;
        
        if (!_isBridgeableToken(params.tokenIn)) {
            bridgeToken = _getBridgeToken();
            bridgeAmount = _swapViaTesseract(params.tokenIn, bridgeToken, amountIn, 0);
        }
        
        // Bridge to destination chain
        _bridgeToAvalancheChain(swapId, destinationChain.avalancheBlockchainID, bridgeToken, bridgeAmount, params);
    }

    /**
     * @notice Initiate swap to external chain via FujiForwarder
     */
    function _initiateExternalChainSwap(
        bytes32 swapId,
        SwapTypes.SwapParams calldata params,
        uint256 amountIn
    ) private {
        // If we're not on Fuji C-Chain, first bridge there
        if (block.chainid != 43113) { // Not on Fuji C-Chain
            _bridgeToFujiForwarder(swapId, params, amountIn);
        } else {
            // We're on C-Chain, send directly to FujiForwarder
            _sendToFujiForwarder(swapId, params, amountIn);
        }
    }

    /**
     * @notice Bridge tokens to Fuji C-Chain via Teleporter
     */
    function _bridgeToFujiForwarder(
        bytes32 swapId,
        SwapTypes.SwapParams calldata params,
        uint256 amountIn
    ) private {
        // Swap to bridgeable token if needed
        address bridgeToken = params.tokenIn;
        uint256 bridgeAmount = amountIn;
        
        if (!_isBridgeableToken(params.tokenIn)) {
            bridgeToken = _getBridgeToken();
            bridgeAmount = _swapViaTesseract(params.tokenIn, bridgeToken, amountIn, 0);
        }
        
        // Prepare message for FujiForwarder
        bytes memory message = abi.encode(
            swapId,
            params,
            bridgeToken,
            bridgeAmount
        );
        
        // Approve teleporter for bridge token
        IERC20(bridgeToken).safeApprove(address(teleporter), bridgeAmount);
        
        // Send via Teleporter to FujiForwarder on C-Chain
        ITeleporterMessenger.TeleporterMessageInput memory teleporterMsg = 
            ITeleporterMessenger.TeleporterMessageInput({
                destinationBlockchainID: FUJI_C_CHAIN_ID,
                destinationAddress: address(fujiForwarder),
                feeInfo: ITeleporterMessenger.TeleporterFeeInfo({
                    feeTokenAddress: address(0), // Pay with native token
                    amount: msg.value
                }),
                requiredGasLimit: 500000,
                allowedRelayerAddresses: new address[](0),
                message: message
            });
            
        teleporter.sendCrossChainMessage(teleporterMsg);
        
        emit TokensBridged(swapId, bridgeToken, bridgeAmount, FUJI_C_CHAIN_ID);
    }

    /**
     * @notice Send tokens directly to FujiForwarder (when already on C-Chain)
     */
    function _sendToFujiForwarder(
        bytes32 swapId,
        SwapTypes.SwapParams calldata params,
        uint256 amountIn
    ) private {
        IERC20(params.tokenIn).safeTransfer(address(fujiForwarder), amountIn);
        fujiForwarder.forwardToExternalChain(swapId, params, params.tokenIn, amountIn);
    }

    /**
     * @notice Execute local swap on current chain using Tesseract
     */
    function _executeLocalSwap(
        bytes32 swapId,
        SwapTypes.SwapParams calldata params,
        uint256 amountIn
    ) private {
        uint256 amountOut;
        
        if (params.tokenIn == params.tokenOut) {
            // Same token, just transfer
            amountOut = amountIn;
        } else {
            // Use Tesseract for swap
            amountOut = _swapViaTesseract(
                params.tokenIn, 
                params.tokenOut, 
                amountIn, 
                params.minAmountOut
            );
        }
        
        // Transfer to recipient
        IERC20(params.tokenOut).safeTransfer(
            params.recipient == address(0) ? msg.sender : params.recipient, 
            amountOut
        );
        
        emit SwapExecuted(swapId, params.recipient, params.tokenOut, amountOut);
    }

    /**
     * @notice Execute swap using Tesseract protocol
     */
    function _swapViaTesseract(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut
    ) private returns (uint256 amountOut) {
        // Approve Tesseract
        IERC20(tokenIn).safeApprove(address(tesseract), amountIn);
        
        // Prepare Tesseract swap description
        ITesseractV2.SwapDescription memory desc = ITesseractV2.SwapDescription({
            srcToken: tokenIn,
            dstToken: tokenOut,
            srcReceiver: address(this),
            dstReceiver: address(this),
            amount: amountIn,
            minReturnAmount: minAmountOut,
            flags: 0 // Default flags
        });
        
        // Execute swap via Tesseract
        (amountOut,) = tesseract.swap(desc, "");
        
        require(amountOut >= minAmountOut, "Insufficient output amount");
    }

    /**
     * @notice Bridge tokens to another Avalanche chain
     */
    function _bridgeToAvalancheChain(
        bytes32 swapId,
        bytes32 destinationChainId,
        address token,
        uint256 amount,
        SwapTypes.SwapParams calldata originalParams
    ) private {
        require(supportedAvalancheChains[destinationChainId], "Unsupported destination chain");
        
        // Prepare cross-chain message
        bytes memory message = abi.encode(
            swapId,
            originalParams,
            token,
            amount
        );
        
        // Approve teleporter
        IERC20(token).safeApprove(address(teleporter), amount);
        
        // Send via Teleporter
        ITeleporterMessenger.TeleporterMessageInput memory teleporterMsg = 
            ITeleporterMessenger.TeleporterMessageInput({
                destinationBlockchainID: destinationChainId,
                destinationAddress: address(this), // Send to same contract on destination
                feeInfo: ITeleporterMessenger.TeleporterFeeInfo({
                    feeTokenAddress: address(0),
                    amount: msg.value
                }),
                requiredGasLimit: 300000,
                allowedRelayerAddresses: new address[](0),
                message: message
            });
            
        teleporter.sendCrossChainMessage(teleporterMsg);
        
        emit TokensBridged(swapId, token, amount, destinationChainId);
    }

    /**
     * @notice Receive tokens from external chain via FujiForwarder
     */
    function receiveFromExternal(
        bytes32 swapId,
        address tokenIn,
        uint256 amountIn,
        SwapTypes.SwapParams calldata originalParams
    ) external {
        require(msg.sender == address(fujiForwarder), "Unauthorized caller");
        
        uint256 amountOut = amountIn;
        
        // Execute final swap to desired token if needed
        if (tokenIn != originalParams.tokenOut) {
            amountOut = _swapViaTesseract(
                tokenIn,
                originalParams.tokenOut,
                amountIn,
                originalParams.minAmountOut
            );
        }
        
        // Transfer to recipient
        IERC20(originalParams.tokenOut).safeTransfer(originalParams.recipient, amountOut);
        
        emit SwapExecuted(swapId, originalParams.recipient, originalParams.tokenOut, amountOut);
    }

    /**
     * @notice Receive message from Teleporter
     */
    function receiveTeleporterMessage(
        bytes32 sourceBlockchainID,
        address originSenderAddress,
        bytes calldata message
    ) external {
        require(msg.sender == address(teleporter), "Unauthorized caller");
        
        (
            bytes32 swapId,
            SwapTypes.SwapParams memory params,
            address tokenIn,
            uint256 amountIn
        ) = abi.decode(message, (bytes32, SwapTypes.SwapParams, address, uint256));
        
        // Execute final swap
        _executeLocalSwap(swapId, params, amountIn);
    }

    // ============ View Functions ============

    /**
     * @notice Get expected output for a swap
     */
    function getExpectedOutput(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        SwapTypes.ChainPath calldata path
    ) external view override returns (uint256 expectedOut) {
        // Simplified estimation - in production, integrate with Tesseract's quote function
        if (tokenIn == tokenOut) {
            return amountIn;
        }
        
        // Apply protocol fee
        uint256 amountAfterFee = amountIn - (amountIn * PROTOCOL_FEE_BPS / BPS_DENOMINATOR);
        
        // Estimate 0.3% swap fee (typical for DEXs)
        expectedOut = amountAfterFee - (amountAfterFee * 30 / BPS_DENOMINATOR);
    }

    function getSupportedTokens() external view override returns (address[] memory) {
        // Return list of supported tokens
        address[] memory tokens = new address[](2);
        tokens[0] = FUJI_USDC;
        tokens[1] = FUJI_WAVAX;
        return tokens;
    }

    function getSupportedChains() external view override returns (SwapTypes.ChainInfo[] memory) {
        // Return supported chain information
        SwapTypes.ChainInfo[] memory chains = new SwapTypes.ChainInfo[](1);
        chains[0] = SwapTypes.ChainInfo({
            chainId: 43113,
            avalancheBlockchainID: FUJI_C_CHAIN_ID,
            chainlinkChainSelector: 0,
            isAvalancheChain: true,
            routerAddress: address(this),
            name: "Avalanche Fuji C-Chain"
        });
        return chains;
    }

    // ============ Helper Functions ============

    function _isIntraAvalancheSwap(SwapTypes.ChainPath memory chainPath) private view returns (bool) {
        for (uint i = 0; i < chainPath.chains.length; i++) {
            if (!chainPath.chains[i].isAvalancheChain) {
                return false;
            }
        }
        return true;
    }

    function _requiresExternalBridge(SwapTypes.ChainPath memory chainPath) private view returns (bool) {
        for (uint i = 0; i < chainPath.chains.length; i++) {
            if (!chainPath.chains[i].isAvalancheChain) {
                return true;
            }
        }
        return false;
    }

    function _isBridgeableToken(address token) private pure returns (bool) {
        return token == FUJI_USDC || token == FUJI_WAVAX;
    }

    function _getBridgeToken() private pure returns (address) {
        return FUJI_USDC; // Default to USDC for bridging
    }

    // ============ Admin Functions ============

    function setFujiForwarder(address _fujiForwarder) external onlyOwner {
        fujiForwarder = IFujiForwarder(_fujiForwarder);
    }

    function setFeeRecipient(address _feeRecipient) external onlyOwner {
        feeRecipient = _feeRecipient;
    }

    function addSupportedToken(address token) external onlyOwner {
        supportedTokens[token] = true;
    }

    function addSupportedAvalancheChain(bytes32 blockchainID) external onlyOwner {
        supportedAvalancheChains[blockchainID] = true;
    }

    function addSupportedExternalChain(uint64 chainSelector) external onlyOwner {
        supportedExternalChains[chainSelector] = true;
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    function rescueTokens(address token, uint256 amount) external onlyOwner {
        IERC20(token).safeTransfer(owner(), amount);
    }

    function rescueETH() external onlyOwner {
        payable(owner()).transfer(address(this).balance);
    }

    receive() external payable {}
}