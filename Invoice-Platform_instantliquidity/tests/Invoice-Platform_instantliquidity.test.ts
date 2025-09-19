import { describe, it, expect, beforeEach } from 'vitest';
import { Clarinet, Tx, Chain, Account, types } from '@hirosystems/clarinet-sdk';

const CONTRACT_NAME = 'invoice-factoring';

describe('Invoice Factoring Platform', () => {
  let chain;
  let accounts;
  let deployer, business, factor, debtor;

  beforeEach(() => {
    chain = new Chain();
    accounts = chain.accounts;
    deployer = accounts.get('deployer');
    business = accounts.get('wallet_1');
    factor = accounts.get('wallet_2');
    debtor = accounts.get('wallet_3');
  });

  describe('Registration', () => {
    it('should allow business registration', () => {
      const block = chain.mineBlock([
        Tx.contractCall(
          CONTRACT_NAME,
          'register-business',
          [types.ascii('Test Business Corp')],
          business.address
        )
      ]);

      expect(block.receipts).toHaveLength(1);
      expect(block.receipts[0].result).toEqual(types.ok(types.bool(true)));
    });

    it('should allow factor registration with valid fee rate', () => {
      const block = chain.mineBlock([
        Tx.contractCall(
          CONTRACT_NAME,
          'register-factor',
          [
            types.ascii('Liquidity Provider LLC'),
            types.uint(1000), // min amount
            types.uint(100000), // max amount
            types.uint(500) // 5% fee rate
          ],
          factor.address
        )
      ]);

      expect(block.receipts).toHaveLength(1);
      expect(block.receipts[0].result).toEqual(types.ok(types.bool(true)));
    });

    it('should reject factor registration with invalid fee rate', () => {
      const block = chain.mineBlock([
        Tx.contractCall(
          CONTRACT_NAME,
          'register-factor',
          [
            types.ascii('Bad Factor'),
            types.uint(1000),
            types.uint(100000),
            types.uint(2500) // 25% fee rate - should fail
          ],
          factor.address
        )
      ]);

      expect(block.receipts[0].result).toEqual(types.err(types.uint(108))); // err-invalid-fee-rate
    });
  });

  describe('Invoice Management', () => {
    beforeEach(() => {
      // Register business first
      chain.mineBlock([
        Tx.contractCall(
          CONTRACT_NAME,
          'register-business',
          [types.ascii('Test Business')],
          business.address
        )
      ]);
    });

    it('should create invoice successfully', () => {
      const block = chain.mineBlock([
        Tx.contractCall(
          CONTRACT_NAME,
          'create-invoice',
          [
            types.principal(debtor.address),
            types.uint(50000), // 50k STX
            types.uint(2000000), // future due date
            types.ascii('Software development services')
          ],
          business.address
        )
      ]);

      expect(block.receipts).toHaveLength(1);
      expect(block.receipts[0].result).toEqual(types.ok(types.uint(1))); // first invoice ID
    });

    it('should reject invoice with invalid amount', () => {
      const block = chain.mineBlock([
        Tx.contractCall(
          CONTRACT_NAME,
          'create-invoice',
          [
            types.principal(debtor.address),
            types.uint(500), // Below minimum
            types.uint(2000000),
            types.ascii('Invalid invoice')
          ],
          business.address
        )
      ]);

      expect(block.receipts[0].result).toEqual(types.err(types.uint(103))); // err-invalid-amount
    });

    it('should retrieve invoice details', () => {
      // Create invoice first
      chain.mineBlock([
        Tx.contractCall(
          CONTRACT_NAME,
          'create-invoice',
          [
            types.principal(debtor.address),
            types.uint(50000),
            types.uint(2000000),
            types.ascii('Test invoice')
          ],
          business.address
        )
      ]);

      // Get invoice
      const invoice = chain.callReadOnlyFn(
        CONTRACT_NAME,
        'get-invoice',
        [types.uint(1)],
        business.address
      );

      expect(invoice.result).toBeSome();
      const invoiceData = invoice.result.expectSome();
      expect(invoiceData['amount']).toEqual(types.uint(50000));
      expect(invoiceData['status']).toEqual(types.ascii('pending'));
    });
  });

  describe('Invoice Factoring', () => {
    beforeEach(() => {
      // Setup: Register business and factor, create invoice
      chain.mineBlock([
        Tx.contractCall(CONTRACT_NAME, 'register-business', [types.ascii('Test Business')], business.address),
        Tx.contractCall(
          CONTRACT_NAME, 'register-factor', 
          [types.ascii('Test Factor'), types.uint(1000), types.uint(100000), types.uint(800)], 
          factor.address
        )
      ]);

      // Factor deposits capital
      chain.mineBlock([
        Tx.contractCall(CONTRACT_NAME, 'deposit-capital', [types.uint(100000)], factor.address)
      ]);

      // Business creates invoice
      chain.mineBlock([
        Tx.contractCall(
          CONTRACT_NAME,
          'create-invoice',
          [types.principal(debtor.address), types.uint(50000), types.uint(2000000), types.ascii('Test invoice')],
          business.address
        )
      ]);
    });

    it('should factor invoice successfully', () => {
      const block = chain.mineBlock([
        Tx.contractCall(
          CONTRACT_NAME,
          'factor-invoice',
          [types.uint(1)], // invoice ID
          factor.address
        )
      ]);

      expect(block.receipts).toHaveLength(1);
      expect(block.receipts[0].result).toBeSome();
      
      // Check invoice status updated
      const invoice = chain.callReadOnlyFn(CONTRACT_NAME, 'get-invoice', [types.uint(1)], business.address);
      const invoiceData = invoice.result.expectSome();
      expect(invoiceData['status']).toEqual(types.ascii('factored'));
    });

    it('should calculate net advance correctly', () => {
      const netAdvance = chain.callReadOnlyFn(
        CONTRACT_NAME,
        'calculate-net-advance',
        [types.uint(50000), types.uint(800)], // 8% factor fee
        business.address
      );

      // 50000 - (50000 * 8% + 50000 * 2.5%) = 50000 - 5250 = 44750
      expect(netAdvance.result).toEqual(types.uint(44750));
    });
  });

  describe('Invoice Payment', () => {
    beforeEach(() => {
      // Complete setup including factoring
      chain.mineBlock([
        Tx.contractCall(CONTRACT_NAME, 'register-business', [types.ascii('Test Business')], business.address),
        Tx.contractCall(
          CONTRACT_NAME, 'register-factor', 
          [types.ascii('Test Factor'), types.uint(1000), types.uint(100000), types.uint(800)], 
          factor.address
        )
      ]);

      chain.mineBlock([
        Tx.contractCall(CONTRACT_NAME, 'deposit-capital', [types.uint(100000)], factor.address)
      ]);

      chain.mineBlock([
        Tx.contractCall(
          CONTRACT_NAME, 'create-invoice',
          [types.principal(debtor.address), types.uint(50000), types.uint(2000000), types.ascii('Test invoice')],
          business.address
        )
      ]);

      chain.mineBlock([
        Tx.contractCall(CONTRACT_NAME, 'factor-invoice', [types.uint(1)], factor.address)
      ]);
    });

    it('should allow debtor to pay invoice', () => {
      const block = chain.mineBlock([
        Tx.contractCall(
          CONTRACT_NAME,
          'pay-invoice',
          [types.uint(1)],
          debtor.address
        )
      ]);

      expect(block.receipts).toHaveLength(1);
      expect(block.receipts[0].result).toEqual(types.ok(types.bool(true)));

      // Check invoice status
      const invoice = chain.callReadOnlyFn(CONTRACT_NAME, 'get-invoice', [types.uint(1)], business.address);
      const invoiceData = invoice.result.expectSome();
      expect(invoiceData['status']).toEqual(types.ascii('paid'));
    });

    it('should reject payment from unauthorized user', () => {
      const block = chain.mineBlock([
        Tx.contractCall(
          CONTRACT_NAME,
          'pay-invoice',
          [types.uint(1)],
          business.address // Wrong caller
        )
      ]);

      expect(block.receipts[0].result).toEqual(types.err(types.uint(102))); // err-unauthorized
    });
  });

  describe('Platform Administration', () => {
    it('should allow owner to set platform fee rate', () => {
      const block = chain.mineBlock([
        Tx.contractCall(
          CONTRACT_NAME,
          'set-platform-fee-rate',
          [types.uint(300)], // 3%
          deployer.address
        )
      ]);

      expect(block.receipts[0].result).toEqual(types.ok(types.bool(true)));

      // Verify fee rate updated
      const feeRate = chain.callReadOnlyFn(CONTRACT_NAME, 'get-platform-fee-rate', [], deployer.address);
      expect(feeRate.result).toEqual(types.uint(300));
    });

    it('should reject fee rate change from non-owner', () => {
      const block = chain.mineBlock([
        Tx.contractCall(
          CONTRACT_NAME,
          'set-platform-fee-rate',
          [types.uint(300)],
          business.address // Not owner
        )
      ]);

      expect(block.receipts[0].result).toEqual(types.err(types.uint(100))); // err-owner-only
    });
  });

  describe('Risk Assessment', () => {
    beforeEach(() => {
      chain.mineBlock([
        Tx.contractCall(CONTRACT_NAME, 'register-business', [types.ascii('Test Business')], business.address)
      ]);

      chain.mineBlock([
        Tx.contractCall(
          CONTRACT_NAME, 'create-invoice',
          [types.principal(debtor.address), types.uint(50000), types.uint(2000000), types.ascii('Test invoice')],
          business.address
        )
      ]);
    });

    it('should calculate invoice risk score', () => {
      const riskScore = chain.callReadOnlyFn(
        CONTRACT_NAME,
        'get-invoice-risk-score',
        [types.uint(1)],
        business.address
      );

      expect(riskScore.result).toBeSome();
      // Risk score should be calculated based on business credit score and history
    });
  });
});