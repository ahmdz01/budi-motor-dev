'use client';

import { useState } from 'react';
import { ProductForm } from '@/features/master-data/components/ProductForm';
import {
  AIProductEntry,
  type AIProductResult,
} from '@/features/master-data/components/AIProductEntry';
import { useCreateProduct } from '@/features/master-data/hooks/useProductMutations';
import { useCategories } from '@/features/master-data/hooks/useCategories';
import { useBrands } from '@/features/master-data/hooks/useBrands';
import type { ProductInput } from '@/features/master-data/validation/productSchema';

function normalizeText(value: string): string {
  return value.trim().replace(/\s+/g, ' ').toLocaleLowerCase('id-ID');
}

// Gabungkan nama, tipe, dan spesifikasi tanpa mengulang informasi
// yang sudah tercantum pada bagian sebelumnya.
function buildProductName(result: AIProductResult): string {
  const parts = [result.name, result.type, result.specification]
    .map((value) => value?.trim().replace(/\s+/g, ' ') ?? '')
    .filter((value) => value.length > 0);

  const acceptedParts: string[] = [];

  for (const part of parts) {
    const words = part.split(/\s+/);

    const normalizeToken = (word: string) =>
      word.toLocaleLowerCase('id-ID').replace(/[.,;:()[\]{}]/g, '');

    const currentWords = words.map(normalizeToken);

    const previousWords = acceptedParts.flatMap((value) => value.split(/\s+/)).map(normalizeToken);

    let overlap = 0;

    for (let size = Math.min(words.length, previousWords.length); size > 0; size--) {
      const prefix = currentWords.slice(0, size);

      const isDuplicate = previousWords.some(
        (_, startIndex) =>
          startIndex + size <= previousWords.length &&
          prefix.every(
            (word, offset) => word.length > 0 && word === previousWords[startIndex + offset]
          )
      );

      if (isDuplicate) {
        overlap = size;
        break;
      }
    }

    const remainingWords = words.slice(overlap);

    if (remainingWords.length > 0) {
      acceptedParts.push(remainingWords.join(' '));
    }
  }

  return acceptedParts.join(' — ');
}

export default function NewProductPage() {
  const createProduct = useCreateProduct();

  const { data: categories = [] } = useCategories();
  const { data: brands = [] } = useBrands();

  const [showAI, setShowAI] = useState(false);
  const [aiDraft, setAiDraft] = useState<Partial<ProductInput> | null>(null);
  const [aiMappingNotices, setAiMappingNotices] = useState<string[]>([]);

  function handleApplyAI(result: AIProductResult) {
    const categoryName = result.category?.trim() ?? '';
    const brandName = result.brand?.trim() ?? '';

    // Cocokkan kategori dengan data master.
    const matchedCategory = categoryName
      ? categories.find((category) => normalizeText(category.name) === normalizeText(categoryName))
      : undefined;

    // Cocokkan merek dengan data master.
    const matchedBrand = brandName
      ? brands.find((brand) => normalizeText(brand.name) === normalizeText(brandName))
      : undefined;

    // Gabungkan nama barang, tipe, dan spesifikasi.
    const productName = buildProductName(result);

    const notices: string[] = [];

    if (categoryName && !matchedCategory) {
      notices.push(
        `Kategori "${categoryName}" belum tersedia dalam data master. Silakan pilih atau buat kategori pada form.`
      );
    }

    if (brandName && !matchedBrand) {
      notices.push(
        `Merek "${brandName}" belum tersedia dalam data master. Silakan pilih atau buat merek pada form.`
      );
    }

    if (productName.length > 150) {
      notices.push(
        'Gabungan nama, tipe, dan spesifikasi melebihi 150 karakter. Ringkas nama barang sebelum menyimpan.'
      );
    }

    setAiMappingNotices(notices);

    setAiDraft({
      name: productName,
      categoryId: matchedCategory?.id ?? null,
      brandId: matchedBrand?.id ?? null,
      locationLabel: '',
      minStock: 0,
      priceGeneral: 0,
      priceService: 0,
      priceWorkshop: 0,
    });

    setShowAI(false);
  }

  if (showAI) {
    return (
      <div className="p-4">
        <h1 className="mb-4 text-xl font-semibold">Tambah Barang dengan AI</h1>

        <AIProductEntry onCancel={() => setShowAI(false)} onApply={handleApplyAI} />
      </div>
    );
  }

  return (
    <div className="p-4">
      <div className="mb-4 flex items-center justify-between gap-3">
        <h1 className="text-xl font-semibold">Tambah Barang</h1>

        <button
          type="button"
          onClick={() => {
            setAiMappingNotices([]);
            setShowAI(true);
          }}
          className="rounded-md bg-neutral-900 px-4 py-2 text-sm font-medium text-white hover:bg-neutral-800"
        >
          ✨ Tambah dengan AI
        </button>
      </div>

      {aiMappingNotices.length > 0 && (
        <div role="status" className="mb-4 rounded-lg border border-amber-200 bg-amber-50 p-4">
          <p className="mb-2 text-sm font-semibold text-amber-900">
            Periksa kembali hasil identifikasi AI
          </p>

          <ul className="list-inside list-disc space-y-1 text-sm text-amber-800">
            {aiMappingNotices.map((notice, index) => (
              <li key={index}>{notice}</li>
            ))}
          </ul>
        </div>
      )}

      <ProductForm
        defaultValues={aiDraft ?? undefined}
        onSubmit={(input) => createProduct.mutate(input)}
        isSubmitting={createProduct.isPending}
        submitError={createProduct.error?.message}
      />
    </div>
  );
}
