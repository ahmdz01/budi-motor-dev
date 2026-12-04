import { NextResponse } from 'next/server';
import { createClient } from '@/shared/lib/supabase/server';
import { createServiceRoleClient } from '@/shared/lib/supabase/serviceRole';
import OpenAI from 'openai';

const productSchema = {
  type: 'object',
  additionalProperties: false,
  properties: {
    name: {
      type: ['string', 'null'],
    },
    brand: {
      type: ['string', 'null'],
    },
    category: {
      type: ['string', 'null'],
    },
    type: {
      type: ['string', 'null'],
    },
    specification: {
      type: ['string', 'null'],
    },
    confidence: {
      type: 'number',
    },
  },
  required: ['name', 'brand', 'category', 'type', 'specification', 'confidence'],
};

type ProductIdentification = {
  name: string | null;
  brand: string | null;
  category: string | null;
  type: string | null;
  specification: string | null;
  confidence: number;
};

function isNullableString(value: unknown): value is string | null {
  return value === null || typeof value === 'string';
}

function isProductIdentification(value: unknown): value is ProductIdentification {
  if (typeof value !== 'object' || value === null || Array.isArray(value)) {
    return false;
  }

  const data = value as Record<string, unknown>;

  const requiredKeys = ['name', 'brand', 'category', 'type', 'specification', 'confidence'];

  const hasCorrectKeys =
    Object.keys(data).length === requiredKeys.length &&
    requiredKeys.every((key) => Object.prototype.hasOwnProperty.call(data, key));

  return (
    hasCorrectKeys &&
    isNullableString(data.name) &&
    (data.name === null || data.name.length <= 150) &&
    isNullableString(data.brand) &&
    isNullableString(data.category) &&
    isNullableString(data.type) &&
    isNullableString(data.specification) &&
    typeof data.confidence === 'number' &&
    Number.isFinite(data.confidence) &&
    data.confidence >= 0 &&
    data.confidence <= 1
  );
}

export async function POST(request: Request) {
  try {
    // 1. Verifikasi sesi pengguna
    const supabase = await createClient();

    const {
      data: { user },
      error: authError,
    } = await supabase.auth.getUser();

    if (authError || !user) {
      return NextResponse.json(
        { error: 'Sesi login tidak ditemukan. Silakan login kembali.' },
        { status: 401 }
      );
    }

    // 2. Batasi akses hanya untuk pengelola inventori
    const allowedRoles = ['owner', 'admin', 'super_admin'];
    const roleCode = user.app_metadata?.role_code;

    if (typeof roleCode !== 'string' || !allowedRoles.includes(roleCode)) {
      return NextResponse.json(
        { error: 'Anda tidak memiliki akses untuk menggunakan AI Vision.' },
        { status: 403 }
      );
    }

    // Rate limit: maksimal 10 request AI Vision per pengguna per menit.
    const serviceClient = createServiceRoleClient();

    const { data: rateLimitData, error: rateLimitError } = await serviceClient.rpc(
      'consume_ai_vision_rate_limit',
      {
        p_user_id: user.id,
      }
    );

    // Jika database gagal memeriksa limit, jangan lanjutkan ke AI.
    if (rateLimitError) {
      console.error('AI Vision rate limit error:', rateLimitError);

      return NextResponse.json(
        {
          error: 'Pembatasan penggunaan AI sedang tidak tersedia. Silakan coba lagi.',
        },
        { status: 503 }
      );
    }

    // RPC RETURNS TABLE menghasilkan array baris.
    const rateLimit = Array.isArray(rateLimitData) ? rateLimitData[0] : null;

    // Pastikan respons RPC valid.
    if (
      !rateLimit ||
      typeof rateLimit.allowed !== 'boolean' ||
      typeof rateLimit.retry_after_seconds !== 'number' ||
      !Number.isFinite(rateLimit.retry_after_seconds)
    ) {
      console.error('Respons RPC AI Vision rate limit tidak valid.');

      return NextResponse.json(
        {
          error: 'Tidak dapat memverifikasi batas penggunaan AI.',
        },
        { status: 503 }
      );
    }

    // Tolak request ke-11 dan seterusnya dalam periode satu menit.
    if (!rateLimit.allowed) {
      const retryAfter = Math.max(1, Math.ceil(rateLimit.retry_after_seconds));

      return NextResponse.json(
        {
          error: 'Batas penggunaan AI Vision tercapai. Silakan coba kembali setelah jeda.',
        },
        {
          status: 429,
          headers: {
            'Retry-After': String(retryAfter),
          },
        }
      );
    }

    const formData = await request.formData();

    const file = formData.get('image');

    if (!(file instanceof File)) {
      return NextResponse.json(
        {
          error: 'Foto barang tidak ditemukan.',
        },
        { status: 400 }
      );
    }

    const allowedImageTypes = ['image/jpeg', 'image/png', 'image/webp'];

    if (!allowedImageTypes.includes(file.type)) {
      return NextResponse.json(
        {
          error: 'Format gambar harus JPEG, PNG, atau WEBP.',
        },
        { status: 400 }
      );
    }

    if (file.size > 4 * 1024 * 1024) {
      return NextResponse.json(
        {
          error: 'Ukuran gambar maksimal 4 MB.',
        },
        { status: 413 }
      );
    }

    const arrayBuffer = await file.arrayBuffer();
    const imageBytes = new Uint8Array(arrayBuffer);

    // Validasi signature JPEG
    const isJpeg =
      imageBytes.length >= 3 &&
      imageBytes[0] === 0xff &&
      imageBytes[1] === 0xd8 &&
      imageBytes[2] === 0xff;

    // Validasi signature PNG
    const isPng =
      imageBytes.length >= 8 &&
      imageBytes[0] === 0x89 &&
      imageBytes[1] === 0x50 &&
      imageBytes[2] === 0x4e &&
      imageBytes[3] === 0x47 &&
      imageBytes[4] === 0x0d &&
      imageBytes[5] === 0x0a &&
      imageBytes[6] === 0x1a &&
      imageBytes[7] === 0x0a;

    // Validasi signature WEBP
    const isWebp =
      imageBytes.length >= 12 &&
      imageBytes[0] === 0x52 &&
      imageBytes[1] === 0x49 &&
      imageBytes[2] === 0x46 &&
      imageBytes[3] === 0x46 &&
      imageBytes[8] === 0x57 &&
      imageBytes[9] === 0x45 &&
      imageBytes[10] === 0x42 &&
      imageBytes[11] === 0x50;

    const detectedMimeType = isJpeg
      ? 'image/jpeg'
      : isPng
        ? 'image/png'
        : isWebp
          ? 'image/webp'
          : null;

    if (!detectedMimeType || detectedMimeType !== file.type) {
      return NextResponse.json(
        {
          error: 'Isi file tidak sesuai dengan format gambar yang dikirim.',
        },
        { status: 400 }
      );
    }

    const base64 = Buffer.from(arrayBuffer).toString('base64');
    const imageDataUrl = `data:${detectedMimeType};base64,${base64}`;

    // API key hanya dibutuhkan ketika endpoint benar-benar dipanggil.
    // Dengan cara ini, proses build Vercel tidak gagal jika
    // DEEPSEEK_API_KEY belum tersedia pada saat build.
    const apiKey = process.env.DEEPSEEK_API_KEY;

    if (!apiKey) {
      return NextResponse.json(
        {
          error: 'DEEPSEEK_API_KEY belum dikonfigurasi di server.',
        },
        { status: 503 }
      );
    }

    const deepseek = new OpenAI({
      apiKey,
      baseURL: 'https://api.deepseek.com',
    });

    const response = await deepseek.responses.create({
      model: 'deepseek-flash',
      reasoning: {
        effort: 'none',
      },
      max_output_tokens: 512,

      input: [
        {
          role: 'developer',
          content: [
            {
              type: 'input_text',
              text: `
Kamu adalah Vision AI untuk sistem inventori Bengkel BM Motor.

Tugas kamu adalah mengidentifikasi informasi barang dari foto.

Identifikasi hanya informasi yang benar-benar dapat didukung oleh
tampilan visual atau tulisan yang terlihat pada foto.

Field yang harus diidentifikasi:
- name
- brand
- category
- type
- specification

ATURAN PENTING:
1. Jangan mengarang informasi.
2. Jangan menebak harga beli.
3. Jangan menebak harga jual.
4. Jangan menebak stok.
5. Jangan membuat barcode.
6. Jika informasi tidak terlihat atau tidak yakin, gunakan null.
7. Confidence adalah tingkat keyakinan terhadap keseluruhan identifikasi,
   antara 0 dan 1.
8. Tulisan pada kemasan menjadi sumber utama identifikasi.
9. Jika hanya sebagian informasi terlihat, isi hanya bagian yang dapat
   diidentifikasi.
10. Gunakan Bahasa Indonesia untuk hasil identifikasi.
              `,
            },
          ],
        },
        {
          role: 'user',
          content: [
            {
              type: 'input_text',
              text: 'Identifikasi barang pada foto ini untuk pendataan inventori BM Motor.',
            },
            {
              type: 'input_image',
              image_url: imageDataUrl,
              detail: 'high',
            },
          ],
        },
      ],

      text: {
        format: {
          type: 'json_schema',
          name: 'bm_motor_product_identification',
          schema: productSchema,
        },
      },
    });

    // 1. Periksa apakah analisis selesai
    if (response.status === 'incomplete') {
      console.warn('Vision AI incomplete:', response.incomplete_details);

      return NextResponse.json(
        { error: 'Analisis foto belum selesai. Silakan coba kembali.' },
        { status: 502 }
      );
    }

    // 2. Pastikan respons berhasil diselesaikan
    if (response.status !== 'completed') {
      console.error('Vision AI response gagal:', response.status, response.error);

      return NextResponse.json(
        { error: 'Layanan AI gagal menyelesaikan analisis.' },
        { status: 502 }
      );
    }

    // 3. Periksa apakah AI menolak permintaan
    const hasRefusal = response.output.some(
      (item) =>
        item.type === 'message' && item.content.some((content) => content.type === 'refusal')
    );

    if (hasRefusal) {
      return NextResponse.json(
        { error: 'AI tidak dapat memproses foto tersebut.' },
        { status: 422 }
      );
    }

    // 4. Pastikan respons memiliki teks
    const outputText = response.output_text.trim();

    if (!outputText) {
      return NextResponse.json(
        { error: 'AI tidak menghasilkan data identifikasi.' },
        { status: 502 }
      );
    }

    // 5. Parse JSON dengan penanganan error
    let parsedResult: unknown;

    try {
      parsedResult = JSON.parse(outputText);
    } catch (parseError) {
      console.error('JSON hasil Vision AI tidak valid:', parseError);

      return NextResponse.json(
        { error: 'Format hasil identifikasi AI tidak valid.' },
        { status: 502 }
      );
    }

    // 6. Validasi struktur dan tipe data
    if (!isProductIdentification(parsedResult)) {
      console.error('Struktur hasil Vision AI tidak sesuai schema.');

      return NextResponse.json(
        { error: 'Data hasil identifikasi AI tidak sesuai format.' },
        { status: 502 }
      );
    }

    // 7. Normalisasi hasil identifikasi
    const result: ProductIdentification = {
      name: parsedResult.name?.trim() || null,
      brand: parsedResult.brand?.trim() || null,
      category: parsedResult.category?.trim() || null,
      type: parsedResult.type?.trim() || null,
      specification: parsedResult.specification?.trim() || null,
      confidence: parsedResult.confidence,
    };

    return NextResponse.json({
      success: true,
      data: result,
    });
  } catch (error) {
    console.error('Vision AI error:', error);

    const errorDetails =
      typeof error === 'object' && error !== null
        ? (error as {
            status?: unknown;
            code?: unknown;
            type?: unknown;
          })
        : null;

    const isDeepSeekBalanceInsufficient = errorDetails?.status === 402;

    if (isDeepSeekBalanceInsufficient) {
      return NextResponse.json(
        {
          error: 'Saldo DeepSeek API tidak mencukupi. Silakan isi ulang saldo akun DeepSeek.',
        },
        { status: 503 }
      );
    }

    return NextResponse.json(
      {
        error: 'Gagal menganalisis foto barang. Silakan coba kembali nanti.',
      },
      { status: 500 }
    );
  }
}
