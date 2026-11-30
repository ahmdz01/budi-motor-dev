import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

const mocks = vi.hoisted(() => ({
  getUser: vi.fn(),
  rateLimitRpc: vi.fn(),
  openaiResponsesCreate: vi.fn(),
}));

vi.mock('@/shared/lib/supabase/server', () => ({
  createClient: vi.fn(async () => ({
    auth: {
      getUser: mocks.getUser,
    },
  })),
}));

vi.mock('@/shared/lib/supabase/serviceRole', () => ({
  createServiceRoleClient: vi.fn(() => ({
    rpc: mocks.rateLimitRpc,
  })),
}));

vi.mock('openai', () => ({
  default: class MockOpenAI {
    responses = {
      create: mocks.openaiResponsesCreate,
    };
  },
}));

import { POST } from '@/app/api/ai/product-vision/route';

const validProduct = {
  name: 'Oli Federal Ultratec',
  brand: 'Federal',
  category: 'Oli',
  type: 'Oli Mesin',
  specification: '20W-50 0.8L',
  confidence: 0.95,
};

function createValidImage() {
  return new File([Buffer.from([0xff, 0xd8, 0xff, 0x00])], 'product.jpg', { type: 'image/jpeg' });
}

function createRequest(file?: File) {
  const formData = new FormData();

  if (file) {
    formData.set('image', file);
  }

  return new Request('http://localhost/api/ai/product-vision', {
    method: 'POST',
    body: formData,
  });
}

describe('POST /api/ai/product-vision', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    vi.stubEnv('OPENAI_API_KEY', 'fake-test-key');

    mocks.getUser.mockResolvedValue({
      data: {
        user: {
          id: 'test-user-id',
          app_metadata: {
            role_code: 'admin',
          },
        },
      },
      error: null,
    });

    mocks.rateLimitRpc.mockResolvedValue({
      data: [
        {
          allowed: true,
          retry_after_seconds: 0,
        },
      ],
      error: null,
    });

    mocks.openaiResponsesCreate.mockResolvedValue({
      status: 'completed',
      output: [],
      output_text: JSON.stringify(validProduct),
    });
  });

  afterEach(() => {
    vi.unstubAllEnvs();
  });

  it('menolak pengguna yang belum login', async () => {
    mocks.getUser.mockResolvedValueOnce({
      data: { user: null },
      error: { message: 'Not authenticated' },
    });

    const response = await POST(createRequest());

    expect(response.status).toBe(401);
    expect(mocks.rateLimitRpc).not.toHaveBeenCalled();
    expect(mocks.openaiResponsesCreate).not.toHaveBeenCalled();
  });

  it('menolak role kasir yang tidak memiliki akses AI Vision', async () => {
    mocks.getUser.mockResolvedValueOnce({
      data: {
        user: {
          id: 'cashier-id',
          app_metadata: { role_code: 'kasir' },
        },
      },
      error: null,
    });

    const response = await POST(createRequest());

    expect(response.status).toBe(403);
    expect(mocks.rateLimitRpc).not.toHaveBeenCalled();
    expect(mocks.openaiResponsesCreate).not.toHaveBeenCalled();
  });

  it('gagal secara aman ketika pemeriksaan rate limit bermasalah', async () => {
    mocks.rateLimitRpc.mockResolvedValueOnce({
      data: null,
      error: { message: 'Database unavailable' },
    });

    const response = await POST(createRequest());

    expect(response.status).toBe(503);
    expect(mocks.openaiResponsesCreate).not.toHaveBeenCalled();
  });

  it('menolak request ketika batas penggunaan tercapai', async () => {
    mocks.rateLimitRpc.mockResolvedValueOnce({
      data: [
        {
          allowed: false,
          retry_after_seconds: 20,
        },
      ],
      error: null,
    });

    const response = await POST(createRequest());

    expect(response.status).toBe(429);
    expect(response.headers.get('Retry-After')).toBe('20');
    expect(mocks.openaiResponsesCreate).not.toHaveBeenCalled();
  });

  it('menolak request tanpa foto', async () => {
    const response = await POST(createRequest());

    expect(response.status).toBe(400);
    expect(mocks.openaiResponsesCreate).not.toHaveBeenCalled();
  });

  it('menolak format gambar yang tidak didukung', async () => {
    const file = new File([Buffer.from('not an image')], 'document.txt', { type: 'text/plain' });

    const response = await POST(createRequest(file));

    expect(response.status).toBe(400);
    expect(mocks.openaiResponsesCreate).not.toHaveBeenCalled();
  });

  it('menolak signature gambar yang tidak sesuai', async () => {
    const file = new File([Buffer.from([0x00, 0x01, 0x02, 0x03])], 'invalid.jpg', {
      type: 'image/jpeg',
    });

    const response = await POST(createRequest(file));

    expect(response.status).toBe(400);
    expect(mocks.openaiResponsesCreate).not.toHaveBeenCalled();
  });

  it('menolak gambar yang melebihi 4 MB', async () => {
    const bytes = Buffer.alloc(4 * 1024 * 1024 + 1);

    const file = new File([bytes], 'large.jpg', { type: 'image/jpeg' });

    const response = await POST(createRequest(file));

    expect(response.status).toBe(413);
    expect(mocks.openaiResponsesCreate).not.toHaveBeenCalled();
  });

  it('memberikan status 503 ketika API key tidak tersedia', async () => {
    vi.stubEnv('OPENAI_API_KEY', '');

    const response = await POST(createRequest(createValidImage()));

    expect(response.status).toBe(503);
    expect(mocks.openaiResponsesCreate).not.toHaveBeenCalled();
  });

  it('menghasilkan identifikasi produk ketika AI berhasil', async () => {
    const response = await POST(createRequest(createValidImage()));

    const body = await response.json();

    expect(response.status).toBe(200);
    expect(body.success).toBe(true);
    expect(body.data).toEqual(validProduct);
    expect(mocks.openaiResponsesCreate).toHaveBeenCalledTimes(1);
  });

  it('menangani hasil AI dengan JSON tidak valid', async () => {
    mocks.openaiResponsesCreate.mockResolvedValueOnce({
      status: 'completed',
      output: [],
      output_text: 'not valid json',
    });

    const response = await POST(createRequest(createValidImage()));

    expect(response.status).toBe(502);
    expect(mocks.openaiResponsesCreate).toHaveBeenCalledTimes(1);
  });

  it('menolak hasil AI dengan struktur data yang tidak valid', async () => {
    mocks.openaiResponsesCreate.mockResolvedValueOnce({
      status: 'completed',
      output: [],
      output_text: JSON.stringify({
        ...validProduct,
        confidence: 1.5,
      }),
    });

    const response = await POST(createRequest(createValidImage()));

    expect(response.status).toBe(502);
  });

  it('menangani penolakan permintaan oleh AI', async () => {
    mocks.openaiResponsesCreate.mockResolvedValueOnce({
      status: 'completed',
      output: [
        {
          type: 'message',
          content: [
            {
              type: 'refusal',
              refusal: 'Request refused',
            },
          ],
        },
      ],
      output_text: '',
    });

    const response = await POST(createRequest(createValidImage()));

    expect(response.status).toBe(422);
  });

  it('menangani analisis AI yang belum selesai', async () => {
    mocks.openaiResponsesCreate.mockResolvedValueOnce({
      status: 'incomplete',
      incomplete_details: {
        reason: 'max_output_tokens',
      },
      output: [],
      output_text: '',
    });

    const response = await POST(createRequest(createValidImage()));

    expect(response.status).toBe(502);
  });

  it('menangani kondisi kredit API AI habis', async () => {
    mocks.openaiResponsesCreate.mockRejectedValueOnce({
      message: 'You have no credits remaining.',
      status: 429,
      code: 'credit_balance_exhausted',
      type: 'insufficient_quota',
    });

    const response = await POST(createRequest(createValidImage()));

    const body = await response.json();

    expect(response.status).toBe(503);
    expect(body.error).toContain('Kuota layanan AI');
  });
});
