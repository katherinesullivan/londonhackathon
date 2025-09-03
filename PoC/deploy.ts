import { ethers } from 'hardhat';
import { Contract } from 'ethers';

interface DeploymentConfig {
  chainId: number;
  name: string;
  rpc: string;
  contracts: {
    teleporter?: string;
    tesseract?: string;
    ccipRouter?: string;
    fujiForwarder?: string;
  };
  tokens: {
    [key: string]: string;
  };
  dexRouters: string[];
}

// Testnet configuration
const DEPLOYMENT_CONFIG: Record<number, DeploymentConfig> = {
  // Avalanche Fuji C-Chain
  43113: {
    chainId: 43113,
    name: 'Avalanche Fuji C-Chain',
    rpc: 'https://api.avax-test.network/ext/bc/C/rpc',
    contracts: {
      teleporter: '0x253b2784c75e510dD0fF1da844684a1aC0aa5fcf', // Fuji Teleporter
      tesseract: '0x0000000000000000000000000000000000000000', // Mock for demo
      ccipRouter: '0xF694E193200268f9a4868e4Aa017A0118C9a8177' // Fuji CCIP Router
    },
    tokens: {
      USDC: '0x5425890298aed601595a70AB815c96711a31Bc65',
      WAVAX: '0xd00ae08403B9bbb9124bB305C09058E32C39A48c'
    },
    dexRouters: [
      '0x2D99ABD9008Dc933ff5c0CD271B88309593aB921', // TraderJoe V2
      '0x60aE616a2155Ee3d9A68541Ba4544862310933d4'  // Pangolin
    ]
  },
  // Arbitrum Sepolia
  421614: {
    chainId: 421614,
    name: 'Arbitrum Sepolia',
    rpc: 'https://sepolia-rollup.arbitrum.io/rpc',
    contracts: {
      ccipRouter: '0x2a9C5afB0d0e4BAb2BCdaE109EC4b0c4Be15a165' // Arbitrum Sepolia CCIP Router
    },
    tokens: {
      USDC: '0x75faf114eafb1BDbe2F0316DF893fd58CE46AA4d',
      WETH: '0xE591bf0A0CF924A0674d7792db046B23CEbF5f34'
    },
    dexRouters: [
      '0x7a250d5630B4cF539739dF2C5dAcb4c659F2488D', // Uniswap V2 (example)
      '0xd9e1cE17f2641f24aE83637ab66a2cca9C378B9F'  // SushiSwap (example)
    ]
  }
};

class ContractDeployer {
  private deployedContracts: Map<string, Contract> = new Map();
  private signer: any;
  private chainId: number;

  constructor(signer: any, chainId: number) {
    this.signer = signer;
    this.chainId = chainId;
  }

  /**
   * Deploy all contracts for cross-chain routing system
   */
  async deployAll(): Promise<void> {
    console.log(`🚀 Starting deployment on chain ${this.chainId}`);
    
    const config = DEPLOYMENT_CONFIG[this.chainId];
    if (!config) {
      throw new Error(`No configuration found for chain ${this.chainId}`);
    }

    console.log(`📍 Deploying on ${config.name}`);

    try {
      // Deploy contracts based on chain type
      if (this.chainId === 43113) {
        // Fuji C-Chain: Deploy hub contracts
        await this.deployFujiContracts(config);
      } else if (config.contracts.ccipRouter) {
        // External chain: Deploy external router
        await this.deployExternalChainContracts(config);
      } else {
        // Avalanche L1: Deploy L1 router
        await this.deployAvalancheL1Contracts(config);
      }

      // Deploy common contracts
      await this.deployRouteExecutor();

      console.log('✅ All contracts deployed successfully!');
      this.printDeploymentSummary();

    } catch (error) {
      console.error('❌ Deployment failed:', error);
      throw error;
    }
  }

  /**
   * Deploy contracts for Fuji C-Chain (hub)
   */
  private async deployFujiContracts(config: DeploymentConfig): Promise<void> {
    console.log('📦 Deploying Fuji hub contracts...');

    // Deploy FujiForwarder first
    const fujiForwarder = await this.deployFujiForwarder(
      config.contracts.teleporter!,
      this.signer.address // Fee recipient
    );

    // Deploy Avalanche router for C-Chain
    const avaxRouter = await this.deployAvalancheRouter(
      config.contracts.teleporter!,
      config.contracts.tesseract || ethers.ZeroAddress, // Mock tesseract
      this.signer.address, // Fee recipient
      fujiForwarder.target
    );

    // Configure FujiForwarder
    await this.configureFujiForwarder(fujiForwarder, config);

    console.log('✅ Fuji contracts deployed');
  }

  /**
   * Deploy contracts for external chains
   */
  private async deployExternalChainContracts(config: DeploymentConfig): Promise<void> {
    console.log('📦 Deploying external chain contracts...');

    // Get chain selector for this chain
    const chainSelector = this.getChainSelector(this.chainId);
    const fujiForwarderAddress = await this.getFujiForwarderAddress();

    const externalRouter = await this.deployExternalRouter(
      config.contracts.ccipRouter!,
      chainSelector,
      this.signer.address, // Fee recipient
      fujiForwarderAddress
    );

    // Configure external router
    await this.configureExternalRouter(externalRouter, config);

    console.log('✅ External chain contracts deployed');
  }

  /**
   * Deploy contracts for Avalanche L1s
   */
  private async deployAvalancheL1Contracts(config: DeploymentConfig): Promise<void> {
    console.log('📦 Deploying Avalanche L1 contracts...');

    const fujiForwarderAddress = await this.getFujiForwarderAddress();

    const avaxRouter = await this.deployAvalancheRouter(
      config.contracts.teleporter!,
      config.contracts.tesseract || ethers.ZeroAddress,
      this.signer.address, // Fee recipient
      fujiForwarderAddress
    );

    // Configure Avalanche router
    await this.configureAvalancheRouter(avaxRouter, config);

    console.log('✅ Avalanche L1 contracts deployed');
  }

  /**
   * Deploy FujiForwarder contract
   */
  private async deployFujiForwarder(
    teleporterAddress: string,
    feeRecipient: string
  ): Promise<Contract> {
    console.log('📄 Deploying FujiForwarder...');

    const FujiForwarder = await ethers.getContractFactory('FujiForwarder');
    const fujiForwarder = await FujiForwarder.deploy(
      teleporterAddress,
      feeRecipient
    );

    await fujiForwarder.waitForDeployment();
    
    this.deployedContracts.set('FujiForwarder', fujiForwarder);
    console.log(`✅ FujiForwarder deployed at: ${fujiForwarder.target}`);
    
    return fujiForwarder;
  }

  /**
   * Deploy CrossChainRouterAvalanche contract
   */
  private async deployAvalancheRouter(
    teleporterAddress: string,
    tesseractAddress: string,
    feeRecipient: string,
    fujiForwarderAddress: string
  ): Promise<Contract> {
    console.log('📄 Deploying CrossChainRouterAvalanche...');

    const CrossChainRouterAvalanche = await ethers.getContractFactory('CrossChainRouterAvalanche');
    const router = await CrossChainRouterAvalanche.deploy(
      teleporterAddress,
      tesseractAddress,
      feeRecipient
    );

    await router.waitForDeployment();

    // Set FujiForwarder address
    if (fujiForwarderAddress && fujiForwarderAddress !== ethers.ZeroAddress) {
      await router.setFujiForwarder(fujiForwarderAddress);
    }

    this.deployedContracts.set('CrossChainRouterAvalanche', router);
    console.log(`✅ CrossChainRouterAvalanche deployed at: ${router.target}`);
    
    return router;
  }

  /**
   * Deploy CrossChainRouterExternal contract
   */
  private async deployExternalRouter(
    ccipRouterAddress: string,
    chainSelector: string,
    feeRecipient: string,
    fujiForwarderAddress: string
  ): Promise<Contract> {
    console.log('📄 Deploying CrossChainRouterExternal...');

    const CrossChainRouterExternal = await ethers.getContractFactory('CrossChainRouterExternal');
    const router = await CrossChainRouterExternal.deploy(
      ccipRouterAddress,
      chainSelector,
      feeRecipient,
      fujiForwarderAddress
    );

    await router.waitForDeployment();

    this.deployedContracts.set('CrossChainRouterExternal', router);
    console.log(`✅ CrossChainRouterExternal deployed at: ${router.target}`);
    
    return router;
  }

  /**
   * Deploy RouteExecutor contract
   */
  private async deployRouteExecutor(): Promise<Contract> {
    console.log('📄 Deploying RouteExecutor...');

    const RouteExecutor = await ethers.getContractFactory('RouteExecutor');
    const executor = await RouteExecutor.deploy(this.signer.address); // Fee recipient

    await executor.waitForDeployment();

    // Add this signer as authorized signer
    await executor.addAuthorizedSigner(this.signer.address);

    this.deployedContracts.set('RouteExecutor', executor);
    console.log(`✅ RouteExecutor deployed at: ${executor.target}`);
    
    return executor;
  }

  /**
   * Configure FujiForwarder with supported chains and tokens
   */
  private async configureFujiForwarder(forwarder: Contract, config: DeploymentConfig): Promise<void> {
    console.log('⚙️ Configuring FujiForwarder...');

    // Add supported external chains
    const externalChains = [
      3478487238524512106n, // Arbitrum Sepolia
      12532609583862916517n  // Polygon Mumbai (example)
    ];

    for (const chainSelector of externalChains) {
      try {
        await forwarder.addSupportedCCIPChain(chainSelector);
        console.log(`✅ Added CCIP chain: ${chainSelector}`);
      } catch (error) {
        console.log(`⚠️ Failed to add CCIP chain ${chainSelector}:`, error);
      }
    }

    // Add supported tokens
    for (const [symbol, address] of Object.entries(config.tokens)) {
      try {
        await forwarder.addSupportedToken(address);
        console.log(`✅ Added token ${symbol}: ${address}`);
      } catch (error) {
        console.log(`⚠️ Failed to add token ${symbol}:`, error);
      }
    }
  }

  /**
   * Configure Avalanche router
   */
  private async configureAvalancheRouter(router: Contract, config: DeploymentConfig): Promise<void> {
    console.log('⚙️ Configuring Avalanche router...');

    // Add supported tokens
    for (const [symbol, address] of Object.entries(config.tokens)) {
      try {
        await router.addSupportedToken(address);
        console.log(`✅ Added token ${symbol}: ${address}`);
      } catch (error) {
        console.log(`⚠️ Failed to add token ${symbol}:`, error);
      }
    }

    // Add supported Avalanche chains (example L1 blockchain IDs)
    const avalancheChains = [
      '0x7fc93d85c6d62c5b2ac0b519c87010ea5294012d1e407030d6acd0021cac10d5' // Fuji C-Chain
    ];

    for (const chainId of avalancheChains) {
      try {
        await router.addSupportedAvalancheChain(chainId);
        console.log(`✅ Added Avalanche chain: ${chainId}`);
      } catch (error) {
        console.log(`⚠️ Failed to add Avalanche chain:`, error);
      }
    }
  }

  /**
   * Configure external router
   */
  private async configureExternalRouter(router: Contract, config: DeploymentConfig): Promise<void> {
    console.log('⚙️ Configuring external router...');

    // Add supported DEXs
    for (const dexRouter of config.dexRouters) {
      try {
        await router.addSupportedDEX(dexRouter);
        console.log(`✅ Added DEX: ${dexRouter}`);
      } catch (error) {
        console.log(`⚠️ Failed to add DEX ${dexRouter}:`, error);
      }
    }

    // Add supported tokens
    for (const [symbol, address] of Object.entries(config.tokens)) {
      try {
        await router.addSupportedToken(address);
        console.log(`✅ Added token ${symbol}: ${address}`);
      } catch (error) {
        console.log(`⚠️ Failed to add token ${symbol}:`, error);
      }
    }
  }

  /**
   * Get chain selector for CCIP
   */
  private getChainSelector(chainId: number): string {
    const selectors: Record<number, string> = {
      43113: '14767482510784806043',  // Fuji
      421614: '3478487238524512106',  // Arbitrum Sepolia
      80001: '12532609583862916517'   // Polygon Mumbai
    };
    
    return selectors[chainId] || '0';
  }

  /**
   * Get FujiForwarder address (would be stored/retrieved from previous deployment)
   */
  private async getFujiForwarderAddress(): Promise<string> {
    // In a real deployment, this would be retrieved from a deployment registry
    // For now, return zero address and it will be set manually
    return ethers.ZeroAddress;
  }

  /**
   * Print deployment summary
   */
  private printDeploymentSummary(): void {
    console.log('\n📋 DEPLOYMENT SUMMARY');
    console.log('='.repeat(50));
    console.log(`Chain ID: ${this.chainId}`);
    console.log(`Deployer: ${this.signer.address}`);
    console.log('\n📄 Deployed Contracts:');
    
    for (const [name, contract] of this.deployedContracts) {
      console.log(`${name}: ${contract.target}`);
    }
    
    console.log('\n💾 Save these addresses for frontend integration!');
    console.log('='.repeat(50));
  }

  /**
   * Export deployment addresses to JSON
   */
  async exportDeployment(): Promise<void> {
    const deployment = {
      chainId: this.chainId,
      timestamp: new Date().toISOString(),
      deployer: this.signer.address,
      contracts: Object.fromEntries(
        Array.from(this.deployedContracts.entries()).map(([name, contract]) => [
          name,
          contract.target
        ])
      )
    };

    const fs = await import('fs');
    const filename = `deployment-${this.chainId}-${Date.now()}.json`;
    fs.writeFileSync(filename, JSON.stringify(deployment, null, 2));
    console.log(`💾 Deployment saved to ${filename}`);
  }
}

/**
 * Main deployment function
 */
async function main() {
  const [deployer] = await ethers.getSigners();
  const network = await ethers.provider.getNetwork();
  const chainId = Number(network.chainId);

  console.log(`🔑 Deploying with account: ${deployer.address}`);
  console.log(`💰 Account balance: ${ethers.formatEther(await deployer.provider.getBalance(deployer.address))} ETH`);

  const deployerInstance = new ContractDeployer(deployer, chainId);
  
  try {
    await deployerInstance.deployAll();
    await deployerInstance.exportDeployment();
  } catch (error) {
    console.error('Deployment failed:', error);
    process.exit(1);
  }
}

/**
 * Deploy to specific chain
 */
async function deployToChain(chainId: number) {
  const config = DEPLOYMENT_CONFIG[chainId];
  if (!config) {
    throw new Error(`No configuration for chain ${chainId}`);
  }

  // Set up provider for specific chain
  const provider = new ethers.JsonRpcProvider(config.rpc);
  const privateKey = process.env.PRIVATE_KEY;
  
  if (!privateKey) {
    throw new Error('PRIVATE_KEY environment variable is required');
  }

  const signer = new ethers.Wallet(privateKey, provider);
  const deployerInstance = new ContractDeployer(signer, chainId);
  
  await deployerInstance.deployAll();
  await deployerInstance.exportDeployment();
}

/**
 * Deploy to all supported chains
 */
async function deployToAllChains() {
  const chains = Object.keys(DEPLOYMENT_CONFIG).map(Number);
  
  for (const chainId of chains) {
    console.log(`\n🌐 Deploying to chain ${chainId}...`);
    try {
      await deployToChain(chainId);
      console.log(`✅ Successfully deployed to chain ${chainId}`);
    } catch (error) {
      console.error(`❌ Failed to deploy to chain ${chainId}:`, error);
    }
  }
}

// CLI usage
if (require.main === module) {
  const args = process.argv.slice(2);
  
  if (args.includes('--all')) {
    deployToAllChains().catch(console.error);
  } else if (args.includes('--chain')) {
    const chainIndex = args.indexOf('--chain');
    const chainId = parseInt(args[chainIndex + 1]);
    deployToChain(chainId).catch(console.error);
  } else {
    main().catch(console.error);
  }
}

export { ContractDeployer, DEPLOYMENT_CONFIG };