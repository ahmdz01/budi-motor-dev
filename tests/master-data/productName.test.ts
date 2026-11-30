
import { describe, expect, it } from 'vitest';
import { buildProductName } from '@/features/master-data/utils/productName';

describe('buildProductName', () => {
  it('mempertahankan kata yang berulang tetapi bukan pengulangan batas', () => {
    expect(
      buildProductName({
        name: 'Kampas Rem Honda',
        type: 'Rem Depan',
        specification: '110 mm',
      }),
    ).toBe('Kampas Rem Honda — Rem Depan — 110 mm');
  });

  it('menghapus kata yang benar-benar berulang di batas nama dan tipe', () => {
    expect(
      buildProductName({
        name: 'Federal Ultratec',
        type: 'Ultratec',
        specification: '20W-50',
      }),
    ).toBe('Federal Ultratec — 20W-50');
  });

  it('menghapus pengulangan berdasarkan huruf besar dan kecil', () => {
    expect(
      buildProductName({
        name: 'Federal Ultratec',
        type: 'ultratec 20W-50',
        specification: '20w-50 0.8L',
      }),
    ).toBe('Federal Ultratec — 20W-50 — 0.8L');
  });

  it('menangani nilai informasi yang kosong', () => {
    expect(
      buildProductName({
        name: 'Federal Ultratec',
        type: null,
        specification: null,
      }),
    ).toBe('Federal Ultratec');
  });
});
