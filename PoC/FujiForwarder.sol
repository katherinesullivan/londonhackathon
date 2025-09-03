// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "../lib/chainlink-contracts/src/v0.8/ccip/interfaces/IRouterClient.sol";
import "../lib/chainlink-contracts/src/v0.8/ccip/libraries/Client.sol";
import "../lib/chainlink-contracts/src/v0.8/ccip/applications/CCIPReceiver.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "./Interfaces.sol";
import "./SwapTypes.sol";

/**
 * @title FujiForwarder
 * @notice Hub contract on Fuji C-Chain that bridges between Avalanche ecosystem and external chains
 * @dev Implements both TeleporterReceiver and CCIPReceiver to handle bi-directional bridging
 */
contract FujiForwarder is 
    IFujiForwarder, 
    ITeleporterReceiver, 
    CCIPReceiver, 
    Ownable, 
    ReentrancyGuard, 
    Pausable 
{
    using SafeERC20 for IERC20;

    ITeleporterMessenger public immutable teleporter;
    mapping(uint64 => bool) public supportedCCIPChains;
    mapping(bytes32 => bool) public supportedAvalancheChains;
    mapping(address => bool) public supportedTokens;
    mapping(bytes32 => SwapInfo) public swapInfo;
    
    uint256 public constant PROTOCOL_FEE_BPS = 5; // 0.05% additional fee for hub
    uint256 public constant BPS_DENOMINATOR = 10000;
    uint256 public constant MIN_GAS_LIMIT = 200000;
    
    address public feeRecipient;
    
    // Testnet contract addresses
    address public constant FUJI_USDC = 0x5425890298aed601595a70AB815c96711a31Bc65;
    address public constant FUJI_WAVAX = 0xd00ae08403B9bbb9124bB305C09058E32C39A48c;
    
    // Testnet CCIP Router - Fuji
    address public constant CCIP_ROUTER_FUJI = 0xF694E193200268f9a4868e4Aa017A0118C9a8177;
    
    // Testnet chain selectors
    uint64 public constant ARBITRUM_SEPOLIA_SELECTOR = 3478487238524512106;
    uint64 public constant POLYGON_MUMBAI_SELECTOR = 12532609583862916517;
    
    struct SwapInfo {
        address user;
        address targetRouter;
        SwapTypes.SwapParams originalParams;
        uint256 timestamp;
        bool processed;
    }
    
    // Events
    event TokensReceivedFromAvalanche(
        bytes32 indexed swapId,
        bytes32 sourceChain,
        address token,
        uint256 amount
    );
    
    event TokensForwardedToExternal(
        bytes32 indexed swapId,
        uint64 destinationChain,
        address token,
        uint256 amount
    );
    
    event TokensReceivedFromExternal(
        bytes32 indexed swapId,
        uint64 sourceChain,
        address token,
        uint256 amount
    );
    
    event TokensForwardedToAvalanche(
        bytes32 indexed swapId,
        bytes32 destinationChain,
        address token,
        uint256 amount
    );

    constructor(
        address _teleporter,
        address _feeRecipient
    ) CCIPReceiver(CCIP_ROUTER_FUJI) Ownable(msg.sender) {
        teleporter = ITeleporterMessenger(_teleporter);
        feeRecipient = _feeRecipient;
        
        // Add supported tokens
        supportedTokens[FUJI_USDC] = true;
        supportedTokens[FUJI_WAVAX] = true;
        
        // Add supported external chains
        supportedCCIPChains[ARBITRUM_SEPOLIA_SELECTOR] = true;
        supportedCCIPChains[POLYGON_MUMBAI_SELECTOR] = true;
    }

    /**
     * @notice Forward tokens to external chain via CCIP
     * @dev Called by Avalanche routers when bridging to external chains
     */
    function forwardToExternalChain(
        bytes32 swapId,
        SwapTypes.SwapParams calldata params,
        address bridgeToken,
        uint256 amount
    ) external override nonReentrant whenNotPaused {
        require(supportedTokens[bridgeToken], "Unsupported bridge token");
        require(amount > 0, "Invalid amount");
        
        // Get destination chain info
        SwapTypes.ChainInfo memory destinationChain = _getExternalChainFromParams(params);
        require(supportedCCIPChains[destinationChain.chainlinkChainSelector], "Unsupported destination chain");
        
        // Take hub fee
        uint256 feeAmount = (amount * PROTOCOL_FEE_BPS) / BPS_DENOMINATOR;
        uint256 amountAfterFee = amount - feeAmount;
        
        if (feeAmount > 0) {
            IERC20(bridgeToken).safeTransfer(feeRecipient, feeAmount);
        }
        
        // Store swap info
        swapInfo[swapId] = SwapInfo({
            user: msg.sender,
            targetRouter: destinationChain.routerAddress,
            originalParams: params,
            timestamp: block.timestamp,
            processed: false
        });
        
        // Transfer tokens from sender
        IERC20(bridgeToken).safeTransferFrom(msg.sender, address(this), amount);
        
        // Forward via CCIP
        _forwardViaCCIP(swapId, destinationChain, bridgeToken, amountAfterFee, params);
        
        emit TokensForwardedToExternal(swapId, destinationChain.chainlinkChainSelector, bridgeToken, amountAfterFee);
    }

    /**
     * @notice Forward tokens to Avalanche L1 via Teleporter
     * @dev Called when receiving tokens from external chains
     */
    function forwardToAvalancheL1(
        bytes32 swapId,
        SwapTypes.SwapParams calldata params,
        address token,
        uint256 amount
    ) external override nonReentrant whenNotPaused {
        require(msg.sender == address(this), "Internal call only"); // Called internally from _ccipReceive
        
        // Get destination Avalanche chain
        SwapTypes.ChainInfo memory destinationChain = _getAvalancheChainFromParams(params);
        require(supportedAvalancheChains[destinationChain.avalancheBlockchainID], "Unsupported destination L1");
        
        // Prepare message for destination L1 router
        bytes memory message = abi.encode(
            swapId,
            token,
            amount,
            params
        );
        
        // Approve teleporter
        IERC20(token).safeApprove(address(teleporter), amount);
        
        // Send via Teleporter
        ITeleporterMessenger.TeleporterMessageInput memory teleporterMsg = 
            ITeleporterMessenger.TeleporterMessageInput({
                destinationBlockchainID: destinationChain.avalancheBlockchainID,
                destinationAddress: destinationChain.routerAddress,
                feeInfo: ITeleporterMessenger.TeleporterFeeInfo({
                    feeTokenAddress: address(0), // Pay with native AVAX
                    amount: 0 // No additional fee for internal forwarding
                }),
                requiredGasLimit: 300000,
                allowedRelayerAddresses: new address[](0),
                message: message
            });
            
        teleporter.sendCrossChainMessage(teleporterMsg);
        
        emit TokensForwardedToAvalanche(swapId, destinationChain.avalancheBlockchainID, token, amount);
    }

    /**
     * @notice Forward tokens via CCIP to external chain
     */
    function _forwardViaCCIP(
        bytes32 swapId,
        SwapTypes.ChainInfo memory destinationChain,
        address token,
        uint256 amount,
        SwapTypes.SwapParams calldata params
    ) private {
        // Create CCIP token transfer
        Client.EVMTokenAmount[] memory tokenAmounts = new Client.EVMTokenAmount[](1);
        tokenAmounts[0] = Client.EVMTokenAmount({
            token: token,
            amount: amount
        });
        
        // Encode swap parameters for destination
        bytes memory data = abi.encode(
            swapId,
            params.tokenOut,
            params.minAmountOut,
            params.recipient,
            params.deadline
        );
        
        // Create CCIP message
        Client.EVM2AnyMessage memory message = Client.EVM2AnyMessage({
            receiver: abi.encode(destinationChain.routerAddress),
            data: data,
            tokenAmounts: tokenAmounts,
            extraArgs: Client._argsToBytes(
                Client.EVMExtraArgsV1({gasLimit: MIN_GAS_LIMIT})
            ),
            feeToken: address(0) // Pay in native AVAX
        });
        
        // Calculate required fee
        uint256 fees = IRouterClient(i_ccipRouter).getFee(
            destinationChain.chainlinkChainSelector,
            message
        );
        
        require(address(this).balance >= fees, "Insufficient native token for fees");
        
        // Approve router for token transfer
        IERC20(token).safeApprove(i_ccipRouter, amount);
        
        // Send via CCIP
        IRouterClient(i_ccipRouter).ccipSend{value: fees}(
            destinationChain.chainlinkChainSelector,
            message
        );
    }

    /**
     * @notice Receive tokens from Avalanche L1s via Teleporter
     */
    function receiveTeleporterMessage(
        bytes32 sourceBlockchainID,
        address originSenderAddress,
        bytes calldata message
    ) external override {
        require(msg.sender == address(teleporter), "Unauthorized teleporter caller");
        require(supportedAvalancheChains[sourceBlockchainID], "Unsupported source chain");
        
        (
            bytes32 swapId,
            SwapTypes.SwapParams memory params,
            address bridgeToken,
            uint256 amount
        ) = abi.decode(message, (bytes32, SwapTypes.SwapParams, address, uint256));
        
        emit TokensReceivedFromAvalanche(swapId, sourceBlockchainID, bridgeToken, amount);
        
        // Forward to external chain
        forwardToExternalChain(swapId, params, bridgeToken, amount);
    }

    /**
     * @notice Receive tokens from external chains via CCIP
     */
    function _ccipReceive(
        Client.Any2EVMMessage memory message
    ) internal override {
        uint64 sourceChainSelector = message.sourceChainSelector;
        require(supportedCCIPChains[sourceChainSelector], "Unsupported source chain");
        
        // Decode message data
        (
            bytes32 swapId,
            address tokenOut,
            uint256 minAmountOut,
            address recipient,
            uint256 deadline
        ) = abi.decode(message.data, (bytes32, address, uint256, address, uint256));
        
        // Get received token and amount
        require(message.destTokenAmounts.length > 0, "No tokens received");
        address receivedToken = message.destTokenAmounts[0].token;
        uint256 receivedAmount = message.destTokenAmounts[0].amount;
        
        emit TokensReceivedFromExternal(swapId, sourceChainSelector, receivedToken, receivedAmount);
        
        // Check if we need to forward to Avalanche L1 or handle locally
        SwapInfo memory swapData = swapInfo[swapId];
        
        if (swapData.originalParams.chainPath.chains.length > 1) {
            // Multi-chain swap - forward to Avalanche L1
            SwapTypes.SwapParams memory forwardParams = SwapTypes.SwapParams({
                tokenIn: receivedToken,
                tokenOut: tokenOut,
                amountIn: receivedAmount,
                minAmountOut: minAmountOut,
                recipient: recipient,
                deadline: deadline,
                chainPath: swapData.originalParams.chainPath,
                route: new SwapTypes.RouteStep[](0),
                scoringModel: swapData.originalParams.scoringModel,
                extraData: ""
            });
            
            this.forwardToAvalancheL1(swapId, forwardParams, receivedToken, receivedAmount);
        } else {
            // Final destination is C-Chain - complete swap here
            if (receivedToken != tokenOut) {
                // Need to swap - would integrate with local DEX here
                // For now, assume 1:1 conversion for demo
                require(receivedAmount >= minAmountOut, "Insufficient output amount");
            }
            
            IERC20(receivedToken).safeTransfer(recipient, receivedAmount);
        }
        
        swapInfo[swapId].processed = true;
    }

    // ============ Helper Functions ============

    function _getExternalChainFromParams(SwapTypes.SwapParams calldata params) 
        private 
        pure 
        returns (SwapTypes.ChainInfo memory) 
    {
        // Find the first external chain in the path
        for (uint i = 0; i < params.chainPath.chains.length; i++) {
            if (!params.chainPath.chains[i].isAvalancheChain) {
                return params.chainPath.chains[i];
            }
        }
        revert("No external chain found");
    }

    function _getAvalancheChainFromParams(SwapTypes.SwapParams calldata params) 
        private 
        pure 
        returns (SwapTypes.ChainInfo memory) 
    {
        // Find the destination Avalanche chain
        for (uint i = params.chainPath.chains.length; i > 0; i--) {
            if (params.chainPath.chains[i-1].isAvalancheChain) {
                return params.chainPath.chains[i-1];
            }
        }
        revert("No Avalanche chain found");
    }

    // ============ Admin Functions ============

    function addSupportedCCIPChain(uint64 chainSelector) external onlyOwner {
        supportedCCIPChains[chainSelector] = true;
    }

    function addSupportedAvalancheChain(bytes32 blockchainID) external onlyOwner {
        supportedAvalancheChains[blockchainID] = true;
    }

    function addSupportedToken(address token) external onlyOwner {
        supportedTokens[token] = true;
    }

    function setFeeRecipient(address _feeRecipient) external onlyOwner {
        feeRecipient = _feeRecipient;
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    function withdrawToken(address token, uint256 amount) external onlyOwner {
        IERC20(token).safeTransfer(owner(), amount);
    }

    function withdrawETH() external onlyOwner {
        payable(owner()).transfer(address(this).balance);
    }

    // ============ View Functions ============

    function getSwapInfo(bytes32 swapId) external view returns (SwapInfo memory) {
        return swapInfo[swapId];
    }

    function isChainSupported(uint64 chainSelector) external view returns (bool) {
        return supportedCCIPChains[chainSelector];
    }

    function isTokenSupported(address token) external view returns (bool) {
        return supportedTokens[token];
    }

    receive() external payable {}
}