'use client';

import { useState } from 'react';
import { Plus } from 'lucide-react';
import { Input } from '@/shared/components/Input';
import { Button } from '@/shared/components/Button';

interface Option {
  id: string;
  name: string;
  reused?: boolean;
}

interface CategoryBrandComboboxProps {
  label: string;
  options: Option[];
  value: string | null;
  onChange: (id: string) => void;
  onCreateNew: (name: string) => Promise<Option>;
  isCreating: boolean;
}

function getErrorMessage(error: unknown): string {
  if (error instanceof Error) {
    return error.message;
  }

  if (
    typeof error === 'object' &&
    error !== null &&
    'message' in error &&
    typeof error.message === 'string'
  ) {
    return error.message;
  }

  return 'Gagal menyimpan data. Silakan coba kembali.';
}

export function CategoryBrandCombobox({
  label,
  options,
  value,
  onChange,
  onCreateNew,
  isCreating,
}: CategoryBrandComboboxProps) {
  const [isAddingNew, setIsAddingNew] = useState(false);
  const [newName, setNewName] = useState('');
  const [createError, setCreateError] = useState<string | null>(null);
  const [feedback, setFeedback] = useState<string | null>(null);

  async function handleCreate() {
    const trimmedName = newName.trim();

    if (!trimmedName) return;

    setCreateError(null);
    setFeedback(null);

    try {
      const created = await onCreateNew(trimmedName);

      onChange(created.id);

      setNewName('');
      setIsAddingNew(false);

      setFeedback(
        created.reused
          ? `"${created.name}" sudah tersedia. Data yang ada digunakan.`
          : `"${created.name}" berhasil ditambahkan ke Data Master.`
      );
    } catch (error) {
      setCreateError(getErrorMessage(error));
    }
  }

  if (isAddingNew) {
    return (
      <div className="flex flex-col gap-1.5">
        <label className="text-sm font-medium text-neutral-700">{label} Baru</label>

        <div className="flex gap-2">
          <Input
            value={newName}
            onChange={(e) => setNewName(e.target.value)}
            placeholder={`Nama ${label.toLowerCase()} baru`}
            autoFocus
          />

          <Button type="button" size="md" onClick={handleCreate} isLoading={isCreating}>
            Simpan
          </Button>

          <Button
            type="button"
            variant="secondary"
            size="md"
            onClick={() => {
              setIsAddingNew(false);
              setNewName('');
              setCreateError(null);
            }}
          >
            Batal
          </Button>
        </div>

        {createError && (
          <p role="alert" className="text-danger-600 text-sm">
            {createError}
          </p>
        )}
      </div>
    );
  }

  return (
    <div className="flex flex-col gap-1.5">
      <label className="text-sm font-medium text-neutral-700">{label}</label>

      <div className="flex gap-2">
        <select
          value={value ?? ''}
          onChange={(e) => {
            onChange(e.target.value);
            setFeedback(null);
          }}
          className="focus:border-accent-500 focus:ring-accent-100 flex-1 rounded-md border border-neutral-300 px-4 py-2.5 text-base focus:ring-2 focus:outline-none"
        >
          <option value="" disabled>
            Pilih {label.toLowerCase()}
          </option>

          {options.map((opt) => (
            <option key={opt.id} value={opt.id}>
              {opt.name}
            </option>
          ))}
        </select>

        <Button
          type="button"
          variant="secondary"
          size="md"
          onClick={() => {
            setFeedback(null);
            setCreateError(null);
            setIsAddingNew(true);
          }}
        >
          <Plus size={18} />
        </Button>
      </div>

      {feedback && (
        <p role="status" className="text-success-700 text-xs">
          {feedback}
        </p>
      )}
    </div>
  );
}
