import { describe, expect, it } from 'vitest';
import { findPotentialDuplicates } from '@/features/master-data/utils/productDuplicate';
import type { ProductListItem } from '@/features/master-data/types';

function createProduct(
  id: string,
  name: string,
  brandId: string | null = null,
  categoryId: string | null = null
): ProductListItem {
  return {
    id,
    sku: `PRD-${id}`,
    barcode: null,
    name,
    category_id: categoryId,
    category_name: categoryId ? 'Oli' : null,
    brand_id: brandId,
    brand_name: brandId ? 'Federal' : null,
    location_label: null,
    min_stock: 0,
    status: 'active',
    total_stock: 10,
  };
}

describe('findPotentialDuplicates', () => {
  it('menemukan nama produk yang sama meskipun beda kapitalisasi', () => {
    const products = [createProduct('001', 'Federal Ultratec 20W-50')];

    const result = findPotentialDuplicates({
      name: 'FEDERAL ULTRATEC 20W-50',
      products,
    });

    expect(result).toHaveLength(1);
    expect(result[0].similarity).toBe(100);
  });

  it('menemukan nama produk yang memiliki kemiripan tinggi', () => {
    const products = [createProduct('001', 'Oli Federal Ultratec 20W-50 0.8L', 'brand-1')];

    const result = findPotentialDuplicates({
      name: 'Federal Ultratec 20W 50 0.8L',
      products,
      brandId: 'brand-1',
    });

    expect(result.length).toBeGreaterThan(0);
    expect(result[0].similarity).toBeGreaterThanOrEqual(32);
  });

  it('tidak menampilkan produk yang tidak relevan', () => {
    const products = [
      createProduct('001', 'Kampas Rem Honda'),
      createProduct('002', 'Oli Yamalube Super Matic'),
    ];

    const result = findPotentialDuplicates({
      name: 'Federal Ultratec 20W-50',
      products,
    });

    expect(result).toHaveLength(0);
  });

  it('mengutamakan kandidat dengan merek dan kategori yang sama', () => {
    const products = [
      createProduct('002', 'Federal Ultratec 20W-50', 'brand-2', 'category-2'),
      createProduct('001', 'Federal Ultratec 20W-50', 'brand-1', 'category-1'),
    ];

    const result = findPotentialDuplicates({
      name: 'Federal Ultratec 20W-50',
      products,
      brandId: 'brand-1',
      categoryId: 'category-1',
    });

    expect(result[0].id).toBe('001');
    expect(result[0].similarity).toBe(100);
    expect(result[1].similarity).toBe(100);
  });

  it('membatasi jumlah kandidat sesuai limit', () => {
    const products = [
      createProduct('001', 'Federal Ultratec 20W-50'),
      createProduct('002', 'Federal Ultratec 20W-50'),
      createProduct('003', 'Federal Ultratec 20W-50'),
    ];

    const result = findPotentialDuplicates({
      name: 'Federal Ultratec 20W-50',
      products,
      limit: 2,
    });

    expect(result).toHaveLength(2);
  });
});
