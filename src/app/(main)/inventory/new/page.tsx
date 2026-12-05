'use client';
import Link from 'next/link';
import { useProducts } from '@/features/master-data/hooks/useProducts';
import {
  findPotentialDuplicates,
  type ProductDuplicateCandidate,
} from '@/features/master-data/utils/productDuplicate';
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
import { buildProductName } from '@/features/master-data/utils/productName';
import { findMasterDataMatch } from '@/features/master-data/utils/masterDataMatching';

// Gabungkan nama, tipe, dan spesifikasi tanpa mengulang informasi
// yang sudah tercantum pada bagian sebelumnya.

export default function NewProductPage() {
  const createProduct = useCreateProduct();

  const { data: categories = [] } = useCategories();
  const { data: brands = [] } = useBrands();
  const {
    data: products = [],
    isLoading: isProductsLoading,
    isError: isProductsError,
  } = useProducts();

  const [showAI, setShowAI] = useState(false);
  const [aiDraft, setAiDraft] = useState<Partial<ProductInput> | null>(null);
  const [aiMappingNotices, setAiMappingNotices] = useState<string[]>([]);
  const [potentialDuplicates, setPotentialDuplicates] = useState<ProductDuplicateCandidate[]>([]);
  const [duplicateCheckCompleted, setDuplicateCheckCompleted] = useState(false);

  function handleApplyAI(result: AIProductResult) {
    const categoryName = result.category?.trim() ?? '';
    const brandName = result.brand?.trim() ?? '';

    // Smart Matching kategori.
    const categoryMatch = findMasterDataMatch('category', categoryName, categories);

    const matchedCategory = categoryMatch.option;

    // Smart Matching merek.
    const brandMatch = findMasterDataMatch('brand', brandName, brands);

    const matchedBrand = brandMatch.option;

    // Gabungkan nama barang, tipe, dan spesifikasi.
    const productName = buildProductName(result);

    const notices: string[] = [];

    if (categoryMatch.matchType === 'alias' && matchedCategory) {
      notices.push(
        `Kategori "${categoryName}" dicocokkan dengan "${matchedCategory.name}" dari Data Master.`
      );
    }

    if (brandMatch.matchType === 'alias' && matchedBrand) {
      notices.push(
        `Merek "${brandName}" dicocokkan dengan "${matchedBrand.name}" dari Data Master.`
      );
    }

    if (isProductsLoading || isProductsError) {
      notices.push(
        isProductsLoading
          ? 'Data inventori masih dimuat. Pemeriksaan kemungkinan barang duplikat belum dapat dilakukan. Periksa daftar barang sebelum menyimpan.'
          : 'Data inventori gagal dimuat. Pemeriksaan kemungkinan barang duplikat tidak dapat dilakukan. Periksa daftar barang sebelum menyimpan.'
      );

      setPotentialDuplicates([]);
      setDuplicateCheckCompleted(false);
    } else {
      const candidates = findPotentialDuplicates({
        name: productName,
        products,
        brandId: matchedBrand?.id ?? null,
        categoryId: matchedCategory?.id ?? null,
        limit: 5,
      });

      setPotentialDuplicates(candidates);
      setDuplicateCheckCompleted(true);
    }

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
            setPotentialDuplicates([]);
            setDuplicateCheckCompleted(false);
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

      {duplicateCheckCompleted && potentialDuplicates.length === 0 && (
        <div role="status" className="mb-4 rounded-lg border border-green-200 bg-green-50 p-4">
          <p className="text-sm font-semibold text-green-900">
            Tidak ditemukan kandidat barang yang mirip.
          </p>
          <p className="mt-1 text-sm text-green-800">
            Tetap periksa kembali nama dan spesifikasi barang sebelum menyimpan.
          </p>
        </div>
      )}

      {potentialDuplicates.length > 0 && (
        <div role="alert" className="mb-4 rounded-lg border border-amber-200 bg-amber-50 p-4">
          <h2 className="text-sm font-semibold text-amber-900">
            Ditemukan barang yang mungkin sama
          </h2>

          <p className="mt-1 text-sm text-amber-800">
            Bandingkan kandidat berikut sebelum menyimpan. Kemiripan nama bukan berarti barang
            tersebut pasti sama.
          </p>

          <ul className="mt-3 space-y-3">
            {potentialDuplicates.map((product) => (
              <li key={product.id} className="rounded-lg border border-amber-200 bg-white p-3">
                <p className="font-semibold text-neutral-900">{product.name}</p>

                <p className="mt-1 text-xs text-neutral-600">SKU: {product.sku}</p>

                <p className="text-xs text-neutral-600">
                  Merek: {product.brand_name ?? 'Belum diatur'}
                </p>

                <p className="text-xs text-neutral-600">
                  Kategori: {product.category_name ?? 'Belum diatur'}
                </p>

                <p className="text-xs text-neutral-600">Stok tercatat: {product.total_stock}</p>

                <div className="mt-2 flex items-center justify-between gap-3">
                  <span className="text-xs font-medium text-amber-700">
                    Kemiripan nama: {product.similarity}%
                  </span>

                  <Link
                    href={`/inventory/${product.id}`}
                    target="_blank"
                    rel="noreferrer"
                    className="text-sm font-medium text-blue-600 hover:underline"
                  >
                    Lihat detail
                  </Link>
                </div>
              </li>
            ))}
          </ul>

          <p className="mt-3 text-xs text-amber-800">
            Kamu tetap bisa menyimpan barang baru apabila sudah memastikan bahwa barang tersebut
            memang berbeda.
          </p>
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
