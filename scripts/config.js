// Nilai default parameter estimasi gas.
// v3.1: dikalibrasi ulang setelah optimasi ReentrancyGuardTransient + PackedOrder (3 slot).
// Estimasi menanggung 2 transaksi seller: markShipped (invoice) + releaseWithAcceptance (klaim dana).
// Diukur dari test (npx hardhat test):
//   markShipped ≈ 43.500 gas + ±4.560 gas per baris barang
//   klaim dana  ≈ 55.000 gas (≈ 72.150 jika wallet seller belum pernah menerima mUSDT / cold slot)
// lalu diberi buffer tipis (~4–5%) agar buyer hemat dan tidak ada celah margin berlebih.
module.exports = {
  GAS_DEFAULTS: {
    baseGasUnits: 120_000n,
    perItemGasUnits: 4_800n,
    gasPriceRefWei: 2_000_000_000n, // 2 gwei
    musdtPerEth: 3_000n * 10n ** 6n, // kurs fixed: 1 ETH = 3.000 mUSDT
  },
};
