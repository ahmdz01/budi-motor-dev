export type MasterDataKind = 'category' | 'brand';

export type MasterDataMatchType = 'exact' | 'alias' | 'unmatched';

export interface MasterDataOption {
  id: string;
  name: string;
}

export interface MasterDataMatch<T extends MasterDataOption> {
  option: T | null;
  matchType: MasterDataMatchType;
  canonicalName: string | null;
}

/**
 * Normalisasi nama untuk pencocokan Data Master.
 * Tidak mengubah nama asli yang tersimpan di database.
 */
export function normalizeMasterDataName(value: string): string {
  return value
    .normalize('NFKD')
    .replace(/[\u0300-\u036f]/g, '')
    .toLocaleLowerCase('id-ID')
    .replace(/[^a-z0-9]+/g, ' ')
    .trim()
    .replace(/\s+/g, ' ');
}

/**
 * Alias dikurasi secara manual.
 * Hanya alias yang cukup spesifik yang boleh dicocokkan otomatis.
 *
 * Jangan menambahkan alias ambigu seperti:
 * - "oli motor" -> "Oli Mesin"
 * - "federal" -> "Federal Oil"
 */
const MASTER_DATA_ALIASES: Record<MasterDataKind, Readonly<Record<string, string>>> = {
  category: {
    'engine oil': 'Oli Mesin',
    'engine oil 4t': 'Oli Mesin',
    'motorcycle engine oil': 'Oli Mesin',
    'oli mesin 4t': 'Oli Mesin',

    'gear oil': 'Oli Gardan',
    'final gear oil': 'Oli Gardan',

    'oil filter': 'Filter Oli',
    'air filter': 'Filter Udara',

    'spark plug': 'Busi',
    'spark plugs': 'Busi',

    'brake pad': 'Kampas Rem',
    'brake pads': 'Kampas Rem',
    'brake shoe': 'Kampas Rem',
    'brake shoes': 'Kampas Rem',

    'ball bearing': 'Bearing',
    'wheel bearing': 'Bearing',

    'chain and sprocket': 'Rantai & Gir',
    'chain sprocket': 'Rantai & Gir',
    'drive chain and sprocket': 'Rantai & Gir',

    'motorcycle tire': 'Ban',
    'motorcycle tyre': 'Ban',

    'shock absorber': 'Shockbreaker',
    'rear shock absorber': 'Shockbreaker',
  },

  brand: {
    'yamaha yamalube': 'Yamalube',
    'yamalube by yamaha': 'Yamalube',

    'ngk spark plug': 'NGK',
    'ngk spark plugs': 'NGK',

    'denso spark plug': 'Denso',
    'bosch spark plug': 'Bosch',

    'skf bearing': 'SKF',

    'fdr tire': 'FDR',
    'fdr tyre': 'FDR',

    'yss shock absorber': 'YSS',
    'gs astra battery': 'GS Astra',
    'aspira spare parts': 'Aspira',
  },
};

/**
 * Mencari kecocokan kategori atau merek.
 *
 * Prioritas:
 * 1. Nama yang cocok setelah normalisasi.
 * 2. Alias yang telah diverifikasi.
 * 3. Tidak cocok jika belum ada referensi yang aman.
 */
export function findMasterDataMatch<T extends MasterDataOption>(
  kind: MasterDataKind,
  candidateName: string | null | undefined,
  options: readonly T[]
): MasterDataMatch<T> {
  const normalizedCandidate = normalizeMasterDataName(candidateName ?? '');

  if (!normalizedCandidate) {
    return {
      option: null,
      matchType: 'unmatched',
      canonicalName: null,
    };
  }

  const exactMatch = options.find(
    (option) => normalizeMasterDataName(option.name) === normalizedCandidate
  );

  if (exactMatch) {
    return {
      option: exactMatch,
      matchType: 'exact',
      canonicalName: exactMatch.name,
    };
  }

  const aliasTarget = MASTER_DATA_ALIASES[kind][normalizedCandidate];

  if (!aliasTarget) {
    return {
      option: null,
      matchType: 'unmatched',
      canonicalName: null,
    };
  }

  const normalizedTarget = normalizeMasterDataName(aliasTarget);

  const aliasMatch = options.find(
    (option) => normalizeMasterDataName(option.name) === normalizedTarget
  );

  if (!aliasMatch) {
    return {
      option: null,
      matchType: 'unmatched',
      canonicalName: aliasTarget,
    };
  }

  return {
    option: aliasMatch,
    matchType: 'alias',
    canonicalName: aliasMatch.name,
  };
}

export interface CreateOrReuseMasterDataParams<T extends MasterDataOption> {
  kind: MasterDataKind;
  name: string;
  fetchOptions: () => Promise<readonly T[]>;
  insert: (name: string) => Promise<T>;
  isDuplicateError: (error: unknown) => boolean;
}

/**
 * Cari data yang sudah ada sebelum insert.
 * Jika terjadi unique violation karena request bersamaan,
 * ambil kembali data yang berhasil dibuat oleh request lain.
 */
export async function createOrReuseMasterData<T extends MasterDataOption>({
  kind,
  name,
  fetchOptions,
  insert,
  isDuplicateError,
}: CreateOrReuseMasterDataParams<T>): Promise<T & { reused: boolean }> {
  const normalizedName = name.trim().replace(/\s+/g, ' ');

  if (!normalizedName || !normalizeMasterDataName(normalizedName)) {
    throw new Error('Nama kategori atau merek tidak valid.');
  }

  const existingOptions = await fetchOptions();
  const existingMatch = findMasterDataMatch(kind, normalizedName, existingOptions);

  if (existingMatch.option) {
    return { ...existingMatch.option, reused: true };
  }

  try {
    const created = await insert(normalizedName);
    return { ...created, reused: false };
  } catch (error) {
    if (!isDuplicateError(error)) {
      throw error;
    }

    // Periksa ulang jika data baru saja dibuat pengguna lain.
    const refreshedOptions = await fetchOptions();
    const concurrentMatch = findMasterDataMatch(kind, normalizedName, refreshedOptions);

    if (concurrentMatch.option) {
      return { ...concurrentMatch.option, reused: true };
    }

    throw error;
  }
}
