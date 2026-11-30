import type { ProductListItem } from '../types';

export interface ProductDuplicateCandidate extends ProductListItem {
  similarity: number;
}

interface FindPotentialDuplicatesParams {
  name: string;
  products: ProductListItem[];
  brandId?: string | null;
  categoryId?: string | null;
  limit?: number;
}

function normalizeForSimilarity(value: string): string {
  return value
    .normalize('NFKD')
    .replace(/[\u0300-\u036f]/g, '')
    .toLocaleLowerCase('id-ID')
    .replace(/[^a-z0-9]+/g, ' ')
    .trim()
    .replace(/\s+/g, ' ');
}

function createTrigrams(value: string): Set<string> {
  const normalized = normalizeForSimilarity(value);

  if (!normalized) return new Set();

  const padded = `  ${normalized} `;
  const trigrams = new Set<string>();

  for (let i = 0; i <= padded.length - 3; i++) {
    trigrams.add(padded.slice(i, i + 3));
  }

  return trigrams;
}

function trigramSimilarity(a: string, b: string): number {
  const left = createTrigrams(a);
  const right = createTrigrams(b);

  if (left.size === 0 || right.size === 0) return 0;

  let intersection = 0;

  for (const item of left) {
    if (right.has(item)) intersection++;
  }

  return (2 * intersection) / (left.size + right.size);
}

function tokenSimilarity(a: string, b: string): number {
  const left = new Set(normalizeForSimilarity(a).split(' ').filter(Boolean));
  const right = new Set(normalizeForSimilarity(b).split(' ').filter(Boolean));

  if (left.size === 0 || right.size === 0) return 0;

  let intersection = 0;

  for (const token of left) {
    if (right.has(token)) intersection++;
  }

  return (2 * intersection) / (left.size + right.size);
}

export function findPotentialDuplicates({
  name,
  products,
  brandId = null,
  categoryId = null,
  limit = 5,
}: FindPotentialDuplicatesParams): ProductDuplicateCandidate[] {
  if (!name.trim()) return [];

  return (
    products
      .map((product) => {
        const nameSimilarity = Math.max(
          trigramSimilarity(name, product.name),
          tokenSimilarity(name, product.name) * 0.85
        );

        const brandBonus = brandId && product.brand_id === brandId ? 0.08 : 0;

        const categoryBonus = categoryId && product.category_id === categoryId ? 0.04 : 0;

        const rankingScore = nameSimilarity + brandBonus + categoryBonus;

        return {
          product,
          nameSimilarity,
          rankingScore,
          similarity: Math.round(nameSimilarity * 100),
        };
      })
      // Nama harus cukup mirip. Merek dan kategori hanya membantu
      // mengurutkan kandidat, bukan membuat nama yang berbeda dianggap duplikat.
      .filter((item) => item.nameSimilarity >= 0.32)
      .sort((a, b) => b.rankingScore - a.rankingScore || b.nameSimilarity - a.nameSimilarity)
      .slice(0, Math.max(1, limit))
      .map(({ product, similarity }) => ({
        ...product,
        similarity,
      }))
  );
}
