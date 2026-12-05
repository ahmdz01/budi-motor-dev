import { describe, expect, it } from 'vitest';
import {
  findMasterDataMatch,
  normalizeMasterDataName,
} from '@/features/master-data/utils/masterDataMatching';

const categories = [
  { id: 'cat-1', name: 'Oli Mesin' },
  { id: 'cat-2', name: 'Oli Gardan' },
  { id: 'cat-3', name: 'Filter Oli' },
  { id: 'cat-4', name: 'Filter Udara' },
  { id: 'cat-5', name: 'Busi' },
  { id: 'cat-6', name: 'Kampas Rem' },
  { id: 'cat-7', name: 'Bearing' },
  { id: 'cat-8', name: 'Rantai & Gir' },
  { id: 'cat-9', name: 'Ban' },
  { id: 'cat-10', name: 'Shockbreaker' },
];

const brands = [
  { id: 'brand-1', name: 'Federal Oil' },
  { id: 'brand-2', name: 'Federal Parts' },
  { id: 'brand-3', name: 'Yamalube' },
  { id: 'brand-4', name: 'NGK' },
  { id: 'brand-5', name: 'Denso' },
  { id: 'brand-6', name: 'Bosch' },
  { id: 'brand-7', name: 'SKF' },
  { id: 'brand-8', name: 'FDR' },
  { id: 'brand-9', name: 'YSS' },
  { id: 'brand-10', name: 'GS Astra' },
  { id: 'brand-11', name: 'Aspira' },
];

describe('normalizeMasterDataName', () => {
  it('menormalkan kapitalisasi dan spasi', () => {
    expect(normalizeMasterDataName('  FEDERAL   OIL  ')).toBe('federal oil');
  });

  it('menormalkan tanda baca', () => {
    expect(normalizeMasterDataName('Rantai & Gir')).toBe('rantai gir');
  });
});

describe('findMasterDataMatch', () => {
  it('menemukan kategori berdasarkan nama yang dinormalisasi', () => {
    const result = findMasterDataMatch('category', 'OLI MESIN', categories);

    expect(result.option?.id).toBe('cat-1');
    expect(result.matchType).toBe('exact');
  });

  it('mencocokkan alias Engine Oil ke Oli Mesin', () => {
    const result = findMasterDataMatch('category', 'Engine Oil', categories);

    expect(result.option?.name).toBe('Oli Mesin');
    expect(result.matchType).toBe('alias');
  });

  it('mencocokkan Oil Filter ke Filter Oli', () => {
    const result = findMasterDataMatch('category', 'Oil Filter', categories);

    expect(result.option?.name).toBe('Filter Oli');
    expect(result.matchType).toBe('alias');
  });

  it('mencocokkan Spark Plug ke Busi', () => {
    const result = findMasterDataMatch('category', 'Spark Plug', categories);

    expect(result.option?.name).toBe('Busi');
    expect(result.matchType).toBe('alias');
  });

  it('tidak menebak kategori untuk istilah Oli Motor yang ambigu', () => {
    const result = findMasterDataMatch('category', 'Oli Motor', categories);

    expect(result.option).toBeNull();
    expect(result.matchType).toBe('unmatched');
  });

  it('mencocokkan Yamaha Yamalube ke Yamalube', () => {
    const result = findMasterDataMatch('brand', 'Yamaha Yamalube', brands);

    expect(result.option?.name).toBe('Yamalube');
    expect(result.matchType).toBe('alias');
  });

  it('mencocokkan NGK Spark Plug ke NGK', () => {
    const result = findMasterDataMatch('brand', 'NGK Spark Plug', brands);

    expect(result.option?.name).toBe('NGK');
    expect(result.matchType).toBe('alias');
  });

  it('tidak menyamakan Federal dengan Federal Oil atau Federal Parts', () => {
    const result = findMasterDataMatch('brand', 'Federal', brands);

    expect(result.option).toBeNull();
    expect(result.matchType).toBe('unmatched');
  });

  it('tidak mencocokkan alias jika kategori tujuan belum tersedia', () => {
    const result = findMasterDataMatch(
      'category',
      'Engine Oil',
      categories.filter((item) => item.id !== 'cat-1'),
    );

    expect(result.option).toBeNull();
    expect(result.canonicalName).toBe('Oli Mesin');
  });

  it('mengembalikan unmatched untuk nilai kosong', () => {
    const result = findMasterDataMatch('brand', '', brands);

    expect(result.option).toBeNull();
    expect(result.matchType).toBe('unmatched');
  });
});
