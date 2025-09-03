# 🧠 Cross-Chain Swaps: Grant Proposal — Milestones & Roadmap

## ✅ Grant Milestones

---

### 🎯 Milestone 1: Architecture Research & Messaging Prototype

**Description:**  
Conduct an in-depth evaluation of cross-chain messaging protocols and swap design patterns. Choose a messaging layer compatible with Avalanche and an Ethereum L2 (e.g., Arbitrum or Optimism), and build a prototype that demonstrates successful message transmission between the two environments.

**Deliverables & KPIs:**
- 📘 Comparative report on at least three messaging protocols (LayerZero, CCIP, Hyperlane, etc.)
- Report on the highest volume DEXes on all the chains we are going to cover
Aerodrome, Camelot, Uniswap, Sushi, etc.
- 🛠️ Initial smart contracts to emit/receive messages across testnets (e.g., Fuji ↔ Arbitrum testnet)
- 📄 Architecture document and diagrams
- ✅ Message logs and tx hashes proving testnet communication
- 📺 Short CLI script or UI trigger for demoing the message flow
- 💡 KPIs: not really sure what they should be
  - Messaging protocol chosen and justified with technical report
  - Minimum of one successful cross-chain message with decoded payload
  - Repository with working dev environment and deployment instructions

**Estimated Completion Date:**  
📅 Week 4 (End of Month 1)


---

### 🎯 Milestone 2: Swap MVP Across Avalanche and Ethereum L2 (Testnet)

**Description:**  
Develop a minimum viable product (MVP) that performs a basic token swap between Avalanche and an Ethereum L2 using the selected messaging layer. Includes frontend, core contracts, and testing. Final goal is a testnet demo with simulated liquidity.

**Deliverables & KPIs:**
- 🔁 Smart contracts implementing basic swap logic using cross-chain messaging
- 🧪 End-to-end tests showing successful simulated swaps between chains
- 💻 Frontend UI to initiate swaps, view status, and verify results
- 📄 Technical documentation and testnet deployment guide
- 🎥 Demo video or walkthrough screenshots
- Report on security measures we took into account and concerns we might have [Security measures: Just keep track of certain DEXes that have a minimum liquidity depth, to not let people easily manipulate the DEX price when we swap. For instance if there is very little liquidity and a huge bin jump it could end up in a huge loss for the swap - Contracts with multisig] - Tests we did on our contracts, fuzz test, stateful fuzz tests 
- 💡 KPIs:
  - Successful simulated swap on testnets with wallet A on chain 1, wallet B on chain 2
  - Swap confirmation displayed on UI
  - Full repo with frontend, backend, and instructions

**Estimated Completion Date:**  
📅 Week 8 (End of Month 2)

---

## 🗺️ Technical Roadmap

| Phase | Weeks | Description | Key Activities |
|-------|-------|-------------|----------------|
| 🧪 **1. Tooling & Protocol Research** | Week 1–2 | Compare messaging layers, swap designs, dev stacks | - Evaluate LayerZero, CCIP, Hyperlane <br> - Choose architecture <br> - Write comparison report |
| 🛠️ **2. Dev Setup & Scaffolding** | Week 2–3 | Create testnet environments and base contracts | - Hardhat + testnet config <br> - Deploy initial emitter/receiver contracts |
| 📬 **3. Messaging Integration** | Week 3–4 | Prototype sending messages with real or mock protocol | - Setup protocol endpoints <br> - Pass and decode payloads |
| 🔁 **4. Swap Logic Development** | Week 4–6 | Implement core logic for cross-chain swaps | - Design swap payload <br> - Process messages into token movements |
| 💻 **5. Frontend UI** | Week 5–7 | Build testnet UI for sending and tracking swaps | - Wallet connect <br> - Submit swap <br> - Display results |
| 🧪 **6. Testing, Docs & Final Demo** | Week 7–8 | End-to-end QA and presentation | - Write integration tests <br> - Finalize frontend <br> - Record demo or walkthrough |

---

📌 _This roadmap covers the expected two-month development window. All work will take place on testnets (e.g., Fuji and Arbitrum Sepolia) and focus on a secure, demonstrable proof of concept._


---

## 🧩 Step-by-Step Execution Plan

This outlines the logical and temporal order of tasks, dependencies between them, and the suggested division of work across the team.

### Phase 1 — Research & Design (Week 1–2)
-   Read docs and audit reports for LayerZero, CCIP, Hyperlane, Tesseract.
- Draft swap design proposal (lock-and-mint, intent-based, etc.). Research Paraswap -> DEX Agg
- Set up shared dev environment (Hardhat/Foundry, testnets, Prettier/Linting).

### Phase 2 — Messaging Prototype (Week 2–4)
- Implement and deploy test contracts to send and receive messages (Fuji ↔ Sepolia).
- Create helper scripts or CLI for debugging message flow.
- Log messages and verify tx hash and decoding.

### Phase 3 — MVP Swap Logic (Week 4–6)
- Extend contracts with simple swap functions and simulated liquidity.
- Integrate payload parsing and state updates on destination chain.
- Write unit and integration tests for swap lifecycle.

### Phase 4 — Frontend UI & UX (Week 5–7)
- Build minimal UI with WalletConnect, chain selector, token input.
- Connect UI to backend contracts and testnet deployments.
-   Test flow manually and log bugs.

### Phase 5 — Final QA & Submission (Week 7–8)
- Run end-to-end tests across two chains.
- Write final documentation and setup guide.
- Record video demo and submit deliverables to the grant committee.

