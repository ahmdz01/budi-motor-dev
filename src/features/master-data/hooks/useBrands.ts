'use client';

import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { createClient } from '@/shared/lib/supabase/client';
import { createOrReuseMasterData } from '../utils/masterDataMatching';
import type { Brand } from '../types';

function isUniqueViolation(error: unknown): boolean {
  return typeof error === 'object' && error !== null && 'code' in error && error.code === '23505';
}

export function useBrands() {
  return useQuery({
    queryKey: ['brands'],
    queryFn: async (): Promise<Brand[]> => {
      const supabase = createClient();

      const { data, error } = await supabase.from('brands').select('id, name').order('name');

      if (error) throw error;
      return data;
    },
    staleTime: 5 * 60 * 1000,
  });
}

export function useCreateBrand() {
  const queryClient = useQueryClient();

  return useMutation({
    mutationFn: async (name: string) => {
      const supabase = createClient();

      return createOrReuseMasterData<Brand>({
        kind: 'brand',
        name,

        fetchOptions: async () => {
          const { data, error } = await supabase.from('brands').select('id, name');

          if (error) throw error;
          return data ?? [];
        },

        insert: async (normalizedName) => {
          const { data, error } = await supabase
            .from('brands')
            .insert({ name: normalizedName })
            .select('id, name')
            .single();

          if (error) throw error;
          return data;
        },

        isDuplicateError: isUniqueViolation,
      });
    },

    onSuccess: () => {
      queryClient.invalidateQueries({
        queryKey: ['brands'],
      });
    },
  });
}
