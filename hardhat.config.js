require("@nomicfoundation/hardhat-chai-matchers");
require("@nomicfoundation/hardhat-ethers");

/** @type import('hardhat/config').HardhatUserConfig */
module.exports = {
  solidity: "0.8.24",
  networks: {
    hardhat: {},
    localhost: { url: "http://127.0.0.1:8545" },
    // Sepolia only. Credentials come from env vars — never commit them.
    // SEPOLIA_RPC_URL and SEPOLIA_PRIVATE_KEY must be set by the deployer.
    // The deploy script refuses every chain except Sepolia (11155111)
    // and local Hardhat (31337); mainnet (1) is always refused.
    sepolia: {
      url: process.env.SEPOLIA_RPC_URL || "",
      accounts: process.env.SEPOLIA_PRIVATE_KEY ? [process.env.SEPOLIA_PRIVATE_KEY] : [],
      chainId: 11155111,
    },
  },
};
