const { expect } = require("chai");
const { ethers } = require("hardhat");
const { time, loadFixture } = require("@nomicfoundation/hardhat-network-helpers");
const { GAS_DEFAULTS } = require("../scripts/config");

const DAY = 24 * 60 * 60;
const U = (n) => ethers.parseUnits(String(n), 6);
const oid = (s) => ethers.keccak256(ethers.toUtf8Bytes(s));
const Status = { None: 0, Funded: 1, Shipped: 2, Completed: 3, Refunded: 4, Cancelled: 5 };

const GAS = {
  base: GAS_DEFAULTS.baseGasUnits,
  perItem: GAS_DEFAULTS.perItemGasUnits,
  priceWei: GAS_DEFAULTS.gasPriceRefWei,
  musdtPerEth: GAS_DEFAULTS.musdtPerEth,
};

function makeItems(count, basePrice = 12.5) {
  return Array.from({ length: count }, (_, i) => ({
    name: `Produk B2B Industri Grade-A Spesifikasi Panjang Batch #${i + 1}`,
    qty: BigInt((i % 5) + 1),
    unitPrice: U(basePrice + i),
  }));
}

function sumItems(items) {
  return items.reduce((acc, it) => acc + it.qty * it.unitPrice, 0n);
}

async function signAcceptance(escrow, signer, orderId) {
  const o = await escrow.getOrder(orderId);
  const { chainId } = await ethers.provider.getNetwork();
  const domain = { name: "ChainShopEscrow", version: "1", chainId, verifyingContract: await escrow.getAddress() };
  const types = {
    Acceptance: [
      { name: "orderId", type: "bytes32" },
      { name: "buyer", type: "address" },
      { name: "seller", type: "address" },
      { name: "amount", type: "uint256" },
    ],
  };
  return signer.signTypedData(domain, types, {
    orderId,
    buyer: o.buyer,
    seller: o.seller,
    amount: o.itemsTotal + o.shippingFee + o.gasFee,
  });
}

async function deployStressFixture() {
  const signers = await ethers.getSigners();
  const [admin, operator, ...rest] = signers;
  const buyers = rest.slice(0, 4);
  const sellers = rest.slice(4, 8);

  const token = await ethers.deployContract("MockUSDT");
  const escrow = await ethers.deployContract("ChainShopEscrow", [
    await token.getAddress(),
    admin.address,
    operator.address,
    GAS.base,
    GAS.perItem,
    GAS.priceWei,
    GAS.musdtPerEth,
  ]);

  const escrowAddr = await escrow.getAddress();
  const initialPerBuyer = U(10_000_000);
  for (const b of buyers) {
    await token.connect(admin).mint(b.address, initialPerBuyer);
    await token.connect(b).approve(escrowAddr, ethers.MaxUint256);
  }

  return { admin, operator, buyers, sellers, token, escrow, escrowAddr, initialPerBuyer };
}

describe("ChainShopEscrow — Stress Tests (Pre-Deploy Readiness)", function () {
  describe("1. Max-Payload Stress (MAX_ITEMS = 50)", function () {
    it("menangani deposit + markShipped 50 item + releaseWithAcceptance jauh di bawah block gas limit, dan menolak 51 item", async function () {
      const { escrow, token, buyers, sellers } = await loadFixture(deployStressFixture);
      const buyer = buyers[0];
      const seller = sellers[0];

      // 51 item harus ditolak
      await expect(
        escrow.connect(buyer).deposit(oid("too-many"), seller.address, U(500), U(1), 51, U(1000)),
      ).to.be.revertedWithCustomError(escrow, "InvalidInput");

      // 50 item (batas maksimum)
      const items50 = makeItems(50);
      const itemsTotal = sumItems(items50);
      const shipping = U(5);
      const gasFee = await escrow.quoteGasFee(50);
      const id = oid("max-50-items");

      const depTx = await escrow.connect(buyer).deposit(id, seller.address, itemsTotal, shipping, 50, gasFee);
      const depGas = (await depTx.wait()).gasUsed;

      const shipTx = await escrow
        .connect(seller)
        .markShipped(id, "INV-STRESS-0050", items50, "JNE Trucking Cargo", "JTR-2026-9999999999");
      const shipGas = (await shipTx.wait()).gasUsed;

      const sig = await signAcceptance(escrow, buyer, id);
      const claimTx = await escrow.connect(seller).releaseWithAcceptance(id, sig);
      const claimGas = (await claimTx.wait()).gasUsed;

      // jauh di bawah block limit Sepolia (30M gas)
      expect(depGas).to.be.lt(200_000n);
      expect(shipGas).to.be.lt(500_000n);
      expect(claimGas).to.be.lt(100_000n);
      expect(await token.balanceOf(seller.address)).to.equal(itemsTotal + shipping + gasFee);
      expect(await token.balanceOf(await escrow.getAddress())).to.equal(0n);

      // Uji juga refund pada 50 item
      const idRefund = oid("max-50-refund");
      await escrow.connect(buyer).deposit(idRefund, seller.address, itemsTotal, shipping, 50, gasFee);
      await escrow.connect(seller).markShipped(idRefund, "INV-STRESS-0050-R", items50, "JNE", "JTR-R");
      await escrow.connect(seller).refund(idRefund);
      expect((await escrow.getOrder(idRefund)).status).to.equal(Status.Refunded);
      expect(await token.balanceOf(await escrow.getAddress())).to.equal(0n);
    });
  });

  describe("2. High-Volume Multi-Order & Escrow Solvency Invariant (60 order)", function () {
    it("menjaga konservasi dana 100% di seluruh 60 order campuran lintas 4 buyer & 4 seller", async function () {
      const { admin, operator, buyers, sellers, token, escrow, escrowAddr, initialPerBuyer } =
        await loadFixture(deployStressFixture);

      const TOTAL_ORDERS = 60;
      const totalInitialSupply = initialPerBuyer * BigInt(buyers.length);
      let expectedEscrowBalance = 0n;

      const created = [];

      // Fase A: 60 order didepositkan bersamaan (campuran 1..10 item)
      for (let i = 0; i < TOTAL_ORDERS; i++) {
        const buyer = buyers[i % buyers.length];
        const seller = sellers[(i + 1) % sellers.length];
        const itemCount = (i % 10) + 1;
        const items = makeItems(itemCount, 10 + i);
        const itemsTotal = sumItems(items);
        const shipping = U((i % 5) + 1);
        const gasFee = await escrow.quoteGasFee(itemCount);
        const id = oid(`stress-order-${i}`);

        await escrow.connect(buyer).deposit(id, seller.address, itemsTotal, shipping, itemCount, gasFee);
        const total = itemsTotal + shipping + gasFee;
        expectedEscrowBalance += total;

        created.push({ i, id, buyer, seller, items, itemsTotal, shipping, gasFee, total });
      }

      // Checkpoint 1: saldo kontrak persis sama dengan total 60 deposit
      expect(await token.balanceOf(escrowAddr)).to.equal(expectedEscrowBalance);

      // Fase B: Bagi ke 6 jalur siklus hidup (masing-masing 10 order)
      //   mod 6 == 0: Funded -> seller refund (Cancelled)
      //   mod 6 == 1: Funded -> lewat deadline -> cancelExpired (Cancelled)
      //   mod 6 == 2: Funded -> Shipped -> buyer release (Completed)
      //   mod 6 == 3: Funded -> Shipped -> seller releaseWithAcceptance (Completed)
      //   mod 6 == 4: Funded -> Shipped -> refund (bergantian seller/admin/operator -> Refunded)
      //   mod 6 == 5: Funded -> Shipped -> lewat 30 hari -> claimStale (Completed)

      for (const o of created) {
        const branch = o.i % 6;
        if (branch === 0) {
          await escrow.connect(o.seller).refund(o.id);
          expectedEscrowBalance -= o.total;
        } else if (branch >= 2) {
          await escrow
            .connect(o.seller)
            .markShipped(o.id, `INV-${o.i}`, o.items, "SiCepat", `RESI-${o.i}`);
        }
      }

      // Checkpoint 2: saldo kontrak setelah 10 cancel + 40 shipped
      expect(await token.balanceOf(escrowAddr)).to.equal(expectedEscrowBalance);

      // Selesaikan cabang 2, 3, 4
      for (const o of created) {
        const branch = o.i % 6;
        if (branch === 2) {
          await escrow.connect(o.buyer).release(o.id);
          expectedEscrowBalance -= o.total;
        } else if (branch === 3) {
          const sig = await signAcceptance(escrow, o.buyer, o.id);
          await escrow.connect(o.seller).releaseWithAcceptance(o.id, sig);
          expectedEscrowBalance -= o.total;
        } else if (branch === 4) {
          const actor = o.i % 3 === 0 ? o.seller : o.i % 3 === 1 ? admin : operator;
          await escrow.connect(actor).refund(o.id);
          expectedEscrowBalance -= o.total;
        }
      }

      // Checkpoint 3: tinggal cabang 1 (10 Funded) + cabang 5 (10 Shipped)
      expect(await token.balanceOf(escrowAddr)).to.equal(expectedEscrowBalance);

      // Majukan waktu 3 hari + 1 detik -> selesaikan cabang 1 via cancelExpired
      await time.increase(3 * DAY + 1);
      for (const o of created) {
        if (o.i % 6 === 1) {
          await escrow.connect(o.buyer).cancelExpired(o.id);
          expectedEscrowBalance -= o.total;
        }
      }
      expect(await token.balanceOf(escrowAddr)).to.equal(expectedEscrowBalance);

      // Majukan waktu 30 hari -> selesaikan cabang 5 via claimStale
      await time.increase(30 * DAY);
      for (const o of created) {
        if (o.i % 6 === 5) {
          await escrow.connect(o.seller).claimStale(o.id);
          expectedEscrowBalance -= o.total;
        }
      }

      // Invariant final: escrow kosong (0 wei tertinggal) & total saldo semua peserta = total supply awal
      expect(expectedEscrowBalance).to.equal(0n);
      expect(await token.balanceOf(escrowAddr)).to.equal(0n);

      let totalHeldByParticipants = 0n;
      for (const b of buyers) totalHeldByParticipants += await token.balanceOf(b.address);
      for (const s of sellers) totalHeldByParticipants += await token.balanceOf(s.address);
      expect(totalHeldByParticipants).to.equal(totalInitialSupply);
    });
  });

  describe("3. Boundary & Extreme Value Stress (Anti-Overflow / Anti-Truncation)", function () {
    it("menangani batas minimum (1 wei, shipping 0) dan maksimum uint96/uint64 serta menolak max+1", async function () {
      const { admin, buyers, sellers, token, escrow } = await loadFixture(deployStressFixture);
      const buyer = buyers[0];
      const seller = sellers[0];

      const maxU96 = (1n << 96n) - 1n;
      const maxU64 = (1n << 64n) - 1n;
      const gasFee = await escrow.quoteGasFee(1);

      // Reject itemsTotal = uint96.max + 1 dan shippingFee = uint64.max + 1
      await expect(
        escrow.connect(buyer).deposit(oid("ovf-items"), seller.address, maxU96 + 1n, 0n, 1, gasFee),
      ).to.be.revertedWithCustomError(escrow, "InvalidInput");
      await expect(
        escrow.connect(buyer).deposit(oid("ovf-ship"), seller.address, U(1), maxU64 + 1n, 1, gasFee),
      ).to.be.revertedWithCustomError(escrow, "InvalidInput");

      // Minimum value: itemsTotal = 1, shippingFee = 0
      const minId = oid("min-val");
      await escrow.connect(buyer).deposit(minId, seller.address, 1n, 0n, 1, gasFee);
      await escrow
        .connect(seller)
        .markShipped(minId, "INV-MIN", [{ name: "Item 1 wei", qty: 1n, unitPrice: 1n }], "POS", "P1");
      await escrow.connect(buyer).release(minId);
      expect((await escrow.getOrder(minId)).itemsTotal).to.equal(1n);

      // Maximum value: itemsTotal = uint96.max, shippingFee = uint64.max (verifikasi zero truncation)
      const hugeTotal = maxU96 + maxU64 + gasFee;
      await token.connect(admin).mint(buyer.address, hugeTotal);
      const maxId = oid("max-val");
      await escrow.connect(buyer).deposit(maxId, seller.address, maxU96, maxU64, 1, gasFee);
      const o = await escrow.getOrder(maxId);
      expect(o.itemsTotal).to.equal(maxU96);
      expect(o.shippingFee).to.equal(maxU64);
      expect(o.gasFee).to.equal(gasFee);
      await escrow
        .connect(seller)
        .markShipped(maxId, "INV-MAX", [{ name: "Whale Order", qty: 1n, unitPrice: maxU96 }], "DHL", "D1");
      await escrow.connect(buyer).release(maxId);
      expect(await token.balanceOf(await escrow.getAddress())).to.equal(0n);
    });

    it("menegakkan batas timestamp tepat di detik deadline (== vs +1)", async function () {
      const { buyers, sellers, escrow } = await loadFixture(deployStressFixture);
      const buyer = buyers[0];
      const seller = sellers[0];
      const items = makeItems(1);
      const itemsTotal = sumItems(items);
      const gasFee = await escrow.quoteGasFee(1);

      // Kasus A: markShipped tepat pada detik shipDeadline -> HARUS berhasil
      const idExact = oid("exact-deadline");
      await escrow.connect(buyer).deposit(idExact, seller.address, itemsTotal, U(1), 1, gasFee);
      const o1 = await escrow.getOrder(idExact);
      await time.setNextBlockTimestamp(o1.shipDeadline);
      await expect(escrow.connect(seller).markShipped(idExact, "INV-EXACT", items, "JNE", "R-EXACT")).to.emit(
        escrow,
        "Shipped",
      );

      // Kasus B: claimStale tepat pada shippedAt + sellerClaimWindow -> HARUS revert; +1 detik -> HARUS berhasil
      const o1Shipped = await escrow.getOrder(idExact);
      const claimWindow = await escrow.sellerClaimWindow();
      const staleBoundary = o1Shipped.shippedAt + claimWindow;

      await time.setNextBlockTimestamp(staleBoundary);
      await expect(escrow.connect(seller).claimStale(idExact)).to.be.revertedWithCustomError(
        escrow,
        "DeadlineNotPassed",
      );

      await time.setNextBlockTimestamp(staleBoundary + 1n);
      await expect(escrow.connect(seller).claimStale(idExact)).to.emit(escrow, "Released");
    });
  });

  describe("4. Race Condition / Double-Spend Stress", function () {
    it("hanya satu aksi settlement yang dapat menang saat buyer, seller, admin, dan operator berlomba", async function () {
      const { admin, operator, buyers, sellers, token, escrow } = await loadFixture(deployStressFixture);
      const buyer = buyers[0];
      const seller = sellers[0];
      const items = makeItems(2);
      const itemsTotal = sumItems(items);
      const shipping = U(2);
      const gasFee = await escrow.quoteGasFee(2);

      const id = oid("race-1");
      await escrow.connect(buyer).deposit(id, seller.address, itemsTotal, shipping, 2, gasFee);
      await escrow.connect(seller).markShipped(id, "INV-RACE", items, "JNE", "R-RACE");
      const sig = await signAcceptance(escrow, buyer, id);

      // Seller menang lebih dulu via releaseWithAcceptance
      await expect(escrow.connect(seller).releaseWithAcceptance(id, sig)).to.emit(escrow, "Released");

      // Seluruh aksi pesaing wajib revert InvalidStatus
      await expect(escrow.connect(buyer).release(id)).to.be.revertedWithCustomError(escrow, "InvalidStatus");
      await expect(escrow.connect(operator).release(id)).to.be.revertedWithCustomError(escrow, "InvalidStatus");
      await expect(escrow.connect(admin).refund(id)).to.be.revertedWithCustomError(escrow, "InvalidStatus");
      await expect(escrow.connect(seller).refund(id)).to.be.revertedWithCustomError(escrow, "InvalidStatus");
      await expect(escrow.connect(seller).releaseWithAcceptance(id, sig)).to.be.revertedWithCustomError(
        escrow,
        "InvalidStatus",
      );

      await time.increase(31 * DAY);
      await expect(escrow.connect(seller).claimStale(id)).to.be.revertedWithCustomError(escrow, "InvalidStatus");

      // Tidak ada dana berlebih yang keluar
      expect(await token.balanceOf(seller.address)).to.equal(itemsTotal + shipping + gasFee);
      expect(await token.balanceOf(await escrow.getAddress())).to.equal(0n);
    });
  });

  describe("5. Tabel Kalibrasi Gas Lengkap (1, 2, 5, 10, 25, 50 item)", function () {
    it("mencetak gas aktual deposit, markShipped, releaseWithAcceptance vs estimasi untuk kalibrasi deploy", async function () {
      const { buyers, sellers, escrow } = await loadFixture(deployStressFixture);
      const buyer = buyers[0];

      console.log("      items | deposit  | markShipped | claim   | sellerTotal | estimate | margin");
      console.log("      ------+----------+-------------+---------+-------------+----------+-------");

      for (const [idx, n] of [1, 2, 5, 10, 25, 50].entries()) {
        // Gunakan seller baru untuk item=1 agar mencakup cold ERC-20 slot (wallet seller belum punya saldo)
        const seller = sellers[idx % sellers.length];
        const items = makeItems(n);
        const total = sumItems(items);
        const id = oid(`calib-${n}`);
        const gasFee = await escrow.quoteGasFee(n);

        const depTx = await escrow.connect(buyer).deposit(id, seller.address, total, U(1), n, gasFee);
        const depGas = (await depTx.wait()).gasUsed;

        const shipTx = await escrow
          .connect(seller)
          .markShipped(id, `INV-CAL-${n}`, items, "J&T Express", `JT261028000${n}`);
        const shipGas = (await shipTx.wait()).gasUsed;

        const sig = await signAcceptance(escrow, buyer, id);
        const claimTx = await escrow.connect(seller).releaseWithAcceptance(id, sig);
        const claimGas = (await claimTx.wait()).gasUsed;

        const sellerTotal = shipGas + claimGas;
        const estimate = GAS.base + GAS.perItem * BigInt(n);
        const margin = estimate - sellerTotal;

        console.log(
          `      ${String(n).padStart(5)} | ${String(depGas).padStart(8)} | ${String(shipGas).padStart(11)} | ${String(claimGas).padStart(7)} | ${String(sellerTotal).padStart(11)} | ${String(estimate).padStart(8)} | +${margin}`,
        );
        expect(estimate).to.be.gte(sellerTotal);
      }
    });
  });
});
