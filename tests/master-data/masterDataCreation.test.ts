import { describe, expect, it, vi } from 'vitest';
import { createOrReuseMasterData } from '@/features/master-data/utils/masterDataMatching';

function isUniqueViolation(error: unknown): boolean {
  return typeof error === 'object' && error !== null && 'code' in error && error.code === '23505';
}

describe('createOrReuseMasterData', () => {
  it('menggunakan data yang sudah tersedia tanpa insert ulang', async () => {
    const existing = [{ id: 'brand-1', name: 'NGK' }];
    const fetchOptions = vi.fn().mockResolvedValue(existing);
    const insert = vi.fn();

    const result = await createOrReuseMasterData({
      kind: 'brand',
      name: ' ngk ',
      fetchOptions,
      insert,
      isDuplicateError: isUniqueViolation,
    });

    expect(result.id).toBe('brand-1');
    expect(result.reused).toBe(true);
    expect(insert).not.toHaveBeenCalled();
  });

  it('menggunakan data alias yang sudah tersedia', async () => {
    const existing = [{ id: 'category-1', name: 'Oli Mesin' }];
    const fetchOptions = vi.fn().mockResolvedValue(existing);
    const insert = vi.fn();

    const result = await createOrReuseMasterData({
      kind: 'category',
      name: 'Engine Oil',
      fetchOptions,
      insert,
      isDuplicateError: isUniqueViolation,
    });

    expect(result.id).toBe('category-1');
    expect(result.name).toBe('Oli Mesin');
    expect(result.reused).toBe(true);
    expect(insert).not.toHaveBeenCalled();
  });

  it('membuat data baru jika belum tersedia', async () => {
    const created = { id: 'brand-new', name: 'Jumbo' };
    const fetchOptions = vi.fn().mockResolvedValue([]);
    const insert = vi.fn().mockResolvedValue(created);

    const result = await createOrReuseMasterData({
      kind: 'brand',
      name: '  Jumbo   ',
      fetchOptions,
      insert,
      isDuplicateError: isUniqueViolation,
    });

    expect(insert).toHaveBeenCalledWith('Jumbo');
    expect(result.id).toBe('brand-new');
    expect(result.reused).toBe(false);
  });

  it('menangani dua pengguna yang menambahkan nama sama bersamaan', async () => {
    const existing = { id: 'brand-existing', name: 'Jumbo' };

    const fetchOptions = vi.fn().mockResolvedValueOnce([]).mockResolvedValueOnce([existing]);

    const insert = vi.fn().mockRejectedValue({
      code: '23505',
      message: 'duplicate key value',
    });

    const result = await createOrReuseMasterData({
      kind: 'brand',
      name: 'Jumbo',
      fetchOptions,
      insert,
      isDuplicateError: isUniqueViolation,
    });

    expect(result.id).toBe('brand-existing');
    expect(result.reused).toBe(true);
    expect(fetchOptions).toHaveBeenCalledTimes(2);
  });

  it('tidak menyembunyikan error database selain unique violation', async () => {
    const databaseError = {
      code: '42501',
      message: 'Permission denied',
    };

    const insert = vi.fn().mockRejectedValue(databaseError);

    await expect(
      createOrReuseMasterData({
        kind: 'brand',
        name: 'Jumbo',
        fetchOptions: async () => [],
        insert,
        isDuplicateError: isUniqueViolation,
      })
    ).rejects.toEqual(databaseError);
  });

  it('menolak nama kosong', async () => {
    const fetchOptions = vi.fn();
    const insert = vi.fn();

    await expect(
      createOrReuseMasterData({
        kind: 'brand',
        name: '   ',
        fetchOptions,
        insert,
        isDuplicateError: isUniqueViolation,
      })
    ).rejects.toThrow('Nama kategori atau merek tidak valid.');

    expect(fetchOptions).not.toHaveBeenCalled();
    expect(insert).not.toHaveBeenCalled();
  });

  it('menggunakan data yang sudah ada meskipun tanda bacanya berbeda', async () => {
    const existing = [{ id: 'category-1', name: 'Oli Gardan' }];
    const fetchOptions = vi.fn().mockResolvedValue(existing);
    const insert = vi.fn();

    const result = await createOrReuseMasterData({
      kind: 'category',
      name: 'Oli-Gardan',
      fetchOptions,
      insert,
      isDuplicateError: isUniqueViolation,
    });

    expect(result.id).toBe('category-1');
    expect(result.reused).toBe(true);
    expect(insert).not.toHaveBeenCalled();
  });

  it('menangani konflik bersamaan dengan variasi tanda baca', async () => {
    const existing = [{ id: 'brand-existing', name: 'Jumbo Parts' }];

    const fetchOptions = vi.fn().mockResolvedValueOnce([]).mockResolvedValueOnce(existing);

    const insert = vi.fn().mockRejectedValue({
      code: '23505',
      message: 'duplicate key value',
    });

    const result = await createOrReuseMasterData({
      kind: 'brand',
      name: 'Jumbo-Parts',
      fetchOptions,
      insert,
      isDuplicateError: isUniqueViolation,
    });

    expect(result.id).toBe('brand-existing');
    expect(result.reused).toBe(true);
    expect(fetchOptions).toHaveBeenCalledTimes(2);
  });
});
