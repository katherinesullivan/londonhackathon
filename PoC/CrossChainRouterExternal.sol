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
 * @title CrossChainRouterExternal
 * @notice Router for external chains (Arbitrum, Polygon, etc.) that connects to Avalanche via CCIP
 * @dev Deployed on external chains, uses local DEXs for swapping
 */
contract CrossChainRouterExternal is 
    ICrossChainRouter, 
    CCIPReceiver, 
    Ownable, 
    ReentrancyGuard, 
    Pausable 
{
    using SafeERC20 for IERC20;

    mapping(address => bool) public supportedDEXs;
    mapping(address => bool) public supportedTokens;
    mapping(bytes32 => SwapTypes.SwapParams) public pendingSwaps;
    
    uint256 public constant PROTOCOL_FEE_BPS = 10; // 0.1%
    uint256 public constant BPS_DENOMINATOR = 10000;
    uint256 public constant MIN_GAS_LIMIT = 200000;
    
    address public feeRecipient;
    address public fujiForwarderAddress;
    
    // Chain-specific configuration
    uint64 public immutable chainSelector;
    uint64 public constant FUJI_CHAIN_SELECTOR = 14767482510784806043;
    
    // Testnet token addresses (example for Arbitrum Sepolia)
    address public constant ARB_USDC = 0x75faf114eafb1BDbe2F0316DF893fd58CE46AA4d; // Arbitrum Sepolia USDC
    address public constant ARB_WETH = 0xE591bf0A0CF924A0674d7792db046B23CEbF5f34; // Arbitrum Sepolia WETH
    
    // Testnet DEX routers (example addresses - replace with actual)
    address public constant UNISWAP_V2_ROUTER = 0x7a250d5630B4cF539739dF2C5dAcb4c659F2488D; // Example
    address public constant SUSHISWAP_ROUTER = 0xd9e1cE17f2641f24aE83637ab66a2cca9C378B9F; // Example
    
    // Events
    event SwapInitiated(
        bytes32 indexed swapId,
        address indexed user,
        address tokenIn,
        address tokenOut,
        uint256 amountIn
    );
    
    event SwapCompleted(
        bytes32 indexed swapId,
        address indexed recipient,
        uint256 amountOut
    );
    
    event TokensBridgedToAvalanche(
        bytes32 indexed swapId,
        address token,
        uint256 amount
    );

    constructor(
        address _ccipRouter,
        uint64 _chainSelector,
        address _feeRecipient,
        address _fujiForwarder
    ) CCIPReceiver(_ccipRouter) Ownable(msg.sender) {
        chainSelector = _chainSelector;
        feeRecipient = _feeRecipient;
        fujiForwarderAddress = _fujiForwarder;
        
        // Add supported tokens
        supportedTokens[ARB_USDC] = true;
        supportedTokens[ARB_WETH] = true;
        
        // Add supported DEXs  
        supportedDEXs[UNISWAP_V2_ROUTER] = true;
        supportedDEXs[SUSHISWAP_ROUTER] = true;
    }

    /**
     * @notice Initiate a cross-chain swap from external chain
     */
    function initiateSwap(SwapTypes.SwapParams calldata params) 
        external 
        payable
        nonReentrant 
        whenNotPaused 
        returns (bytes32 swapId) 
    {
        require(params.amountIn > 0, "Invalid amount");
        require(supportedTokens[params.tokenIn], "Unsupported input token");
        require(block.timestamp <= params.deadline, "Deadline exceeded");
        
        // Generate swap ID
        swapId = keccak256(abi.encodePacked(
            msg.sender,
            block.timestamp,
            params.tokenIn,
            params.amountIn,
            block.chainid
        ));
        
        // Store swap params
        pendingSwaps[swapId] = params;
        
        // Transfer tokens from user
        IERC20(params.tokenIn).safeTransferFrom(msg.sender, address(this), params.amountIn);
        
        // Take protocol fee
        uint256 feeAmount = (params.amountIn * PROTOCOL_FEE_BPS) / BPS_DENOMINATOR;
        uint256 amountAfterFee = params.amountIn - feeAmount;
        
        if (feeAmount > 0) {
            IERC20(params.tokenIn).safeTransfer(feeRecipient, feeAmount);
        }
        
        // Determine if this is a cross-chain or local swap
        if (_requiresAvalancheBridge(params.chainPath)) {
            _initiateBridgeToAvalanche(swapId, params, amountAfterFee);
        } else {
            _executeLocalSwap(swapId, params, amountAfterFee);
        }
        
        emit SwapInitiated(swapId, msg.sender, params.tokenIn, params.tokenOut, params.amountIn);
    }

    /**
     * @notice Execute local swap on current chain
     */
    function _executeLocalSwap(
        bytes32 swapId,
        SwapTypes.SwapParams calldata params,
        uint256 amountIn
    ) private {
        uint256 amountOut = amountIn;
        
        if (params.tokenIn != params.tokenOut) {
            // Find best DEX route
            address bestDEX = _findBestDEX(params.tokenIn, params.tokenOut, amountIn);
            require(bestDEX != address(0), "No liquidity found");
            
            // Execute swap
            amountOut = _swapOnDEX(bestDEX, params.tokenIn, params.tokenOut, amountIn, params.minAmountOut);
        }
        
        // Transfer to recipient
        address recipient = params.recipient == address(0) ? msg.sender : params.recipient;
        IERC20(params.tokenOut).safeTransfer(recipient, amountOut);
        
        emit SwapCompleted(swapId, recipient, amountOut);
    }

    /**
     * @notice Initiate bridge to Avalanche via CCIP
     */
    function _initiateBridgeToAvalanche(
        bytes32 swapId,
        SwapTypes.SwapParams calldata params,
        uint256 amountIn
    ) private {
        // Swap to a bridgeable token if needed
        address bridgeToken = params.tokenIn;
        uint256 bridgeAmount = amountIn;
        
        if (!_isBridgeableToken(params.tokenIn)) {
            bridgeToken = _getBridgeToken();
            bridgeAmount = _swapOnDEX(
                _findBestDEX(params.tokenIn, bridgeToken, amountIn),
                params.tokenIn,
                bridgeToken,
                amountIn,
                0
            );
        }
        
        // Send to Fuji Forwarder via CCIP
        _sendViaCCIP(swapId, bridgeToken, bridgeAmount, params);
        
        emit TokensBridgedToAvalanche(swapId, bridgeToken, bridgeAmount);
    }

    /**
     * @notice Send tokens to Avalanche via CCIP
     */
    function _sendViaCCIP(
        bytes32 swapId,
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
        
        // Encode swap data
        bytes memory data = abi.encode(
            swapId,
            params.tokenOut,
            params.minAmountOut,
            params.recipient,
            params.deadline
        );
        
        // Create CCIP message
        Client.EVM2AnyMessage memory message = Client.EVM2AnyMessage({
            receiver: abi.encode(fujiForwarderAddress),
            data: data,
            tokenAmounts: tokenAmounts,
            extraArgs: Client._argsToBytes(
                Client.EVMExtraArgsV1({gasLimit: MIN_GAS_LIMIT})
            ),
            feeToken: address(0) // Pay in native token
        });
        
        // Calculate fees
        uint256 fees = IRouterClient(i_ccipRouter).getFee(FUJI_CHAIN_SELECTOR, message);
        require(msg.value >= fees, "Insufficient fee");
        
        // Approve router
        IERC20(token).safeApprove(i_ccipRouter, amount);
        
        // Send via CCIP
        IRouterClient(i_ccipRouter).ccipSend{value: fees}(FUJI_CHAIN_SELECTOR, message);
    }

    /**
     * @notice Receive tokens from Avalanche via CCIP
     */
    function _ccipReceive(Client.Any2EVMMessage memory message) internal override {
        require(message.sourceChainSelector == FUJI_CHAIN_SELECTOR, "Invalid source chain");
        
        // Decode message
        (
            bytes32 swapId,
            address tokenOut,
            uint256 minAmountOut,
            address recipient,
            uint256 deadline
        ) = abi.decode(message.data, (bytes32, address, uint256, address, uint256));
        
        require(block.timestamp <= deadline, "Swap expired");
        
        // Get received token and amount
        require(message.destTokenAmounts.length > 0, "No tokens received");
        address receivedToken = message.destTokenAmounts[0].token;
        uint256 receivedAmount = message.destTokenAmounts[0].amount;
        
        uint256 amountOut = receivedAmount;
        
        // Execute final swap if needed
        if (receivedToken != tokenOut) {
            amountOut = _swapOnDEX(
                _findBestDEX(receivedToken, tokenOut, receivedAmount),
                receivedToken,
                tokenOut,
                receivedAmount,
                minAmountOut
            );
        }
        
        require(amountOut >= minAmountOut, "Insufficient output");
        
        // Transfer to recipient
        IERC20(tokenOut).safeTransfer(recipient, amountOut);
        
        emit SwapCompleted(swapId, recipient, amountOut);
    }

    /**
     * @notice Swap tokens on specified DEX
     */
    function _swapOnDEX(
        address dexRouter,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut
    ) private returns (uint256 amountOut) {
        require(supportedDEXs[dexRouter], "Unsupported DEX");
        
        // Approve DEX
        IERC20(tokenIn).safeApprove(dexRouter, amountIn);
        
        // Create path
        address[] memory path = new address[](2);
        path[0] = tokenIn;
        path[1] = tokenOut;
        
        // Execute swap
        uint[] memory amounts = IDEXRouter(dexRouter).swapExactTokensForTokens(
            amountIn,
            minAmountOut,
            path,
            address(this),
            block.timestamp + 300
        );
        
        amountOut = amounts[amounts.length - 1];
    }

    /**
     * @notice Find best DEX for token pair
     */
    function _findBestDEX(
        address tokenIn,
        address tokenOut,
        uint256 amountIn
    ) private view returns (address bestDEX) {
        uint256 bestOutput = 0;
        
        // Check Uniswap V2
        if (supportedDEXs[UNISWAP_V2_ROUTER]) {
            uint256 output = _getOutputFromDEX(UNISWAP_V2_ROUTER, tokenIn, tokenOut, amountIn);
            if (output > bestOutput) {
                bestOutput = output;
                bestDEX = UNISWAP_V2_ROUTER;
            }
        }
        
        // Check SushiSwap
        if (supportedDEXs[SUSHISWAP_ROUTER]) {
            uint256 output = _getOutputFromDEX(SUSHISWAP_ROUTER, tokenIn, tokenOut, amountIn);
            if (output > bestOutput) {
                bestOutput = output;
                bestDEX = SUSHISWAP_ROUTER;
            }
        }
    }

    /**
     * @notice Get expected output from DEX
     */
    function _getOutputFromDEX(
        address dexRouter,
        address tokenIn,
        address tokenOut,
        uint256 amountIn
    ) private view returns (uint256) {
        try IDEXRouter(dexRouter).getAmountsOut(
            amountIn,
            _createPath(tokenIn, tokenOut)
        ) returns (uint[] memory amounts) {
            return amounts[amounts.length - 1];
        } catch {
            return 0;
        }
    }

    function _createPath(address tokenA, address tokenB) private pure returns (address[] memory) {
        address[] memory path = new address[](2);
        path[0] = tokenA;
        path[1] = tokenB;
        return path;
    }

    // ============ View Functions ============

    function getExpectedOutput(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        SwapTypes.ChainPath calldata path
    ) external view override returns (uint256 expectedOut) {
        if (tokenIn == tokenOut) {
            return amountIn;
        }
        
        uint256 amountAfterFee = amountIn - (amountIn * PROTOCOL_FEE_BPS / BPS_DENOMINATOR);
        address bestDEX = _findBestDEX(tokenIn, tokenOut, amountAfterFee);
        
        if (bestDEX != address(0)) {
            expectedOut = _getOutputFromDEX(bestDEX, tokenIn, tokenOut, amountAfterFee);
        }
    }

    function getSupportedTokens() external view override returns (address[] memory) {
        address[] memory tokens = new address[](2);
        tokens[0] = ARB_USDC;
        tokens[1] = ARB_WETH;
        return tokens;
    }

    function getSupportedChains() external view override returns (SwapTypes.ChainInfo[] memory) {
        SwapTypes.ChainInfo[] memory chains = new SwapTypes.ChainInfo[](1);
        chains[0] = SwapTypes.ChainInfo({
            chainId: block.chainid,
            avalancheBlockchainID: bytes32(0),
            chainlinkChainSelector: chainSelector,
            isAvalancheChain: false,
            routerAddress: address(this),
            name: "External Chain"
        });
        return chains;
    }

    // ============ Helper Functions ============

    function _requiresAvalancheBridge(SwapTypes.ChainPath memory chainPath) private view returns (bool) {
        for (uint i = 0; i < chainPath.chains.length; i++) {
            if (chainPath.chains[i].isAvalancheChain) {
                return true;
            }
        }
        return false;
    }

    function _isBridgeableToken(address token) private pure returns (bool) {
        return token == ARB_USDC || token == ARB_WETH;
    }

    function _getBridgeToken() private pure returns (address) {
        return ARB_USDC; // Default to USDC for bridging
    }

    // ============ Admin Functions ============

    function addSupportedDEX(address dex) external onlyOwner {
        supportedDEXs[dex] = true;
    }

    function addSupportedToken(address token) external onlyOwner {
        supportedTokens[token] = true;
    }

    function setFeeRecipient(address _feeRecipient) external onlyOwner {
        feeRecipient = _feeRecipient;
    }

    function setFujiForwarder(address _fujiForwarder) external onlyOwner {
        fujiForwarderAddress = _fujiForwarder;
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

    receive() external payable {}
}