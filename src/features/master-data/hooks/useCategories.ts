'use client';

import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { createClient } from '@/shared/lib/supabase/client';
import { createOrReuseMasterData } from '../utils/masterDataMatching';
import type { Category } from '../types';

function isUniqueViolation(error: unknown): boolean {
  return typeof error === 'object' && error !== null && 'code' in error && error.code === '23505';
}

export function useCategories() {
  return useQuery({
    queryKey: ['categories'],
    queryFn: async (): Promise<Category[]> => {
      const supabase = createClient();

      const { data, error } = await supabase.from('categories').select('id, name').order('name');

      if (error) throw error;
      return data;
    },
    staleTime: 5 * 60 * 1000,
  });
}

export function useCreateCategory() {
  const queryClient = useQueryClient();

  return useMutation({
    mutationFn: async (name: string) => {
      const supabase = createClient();

      return createOrReuseMasterData<Category>({
        kind: 'category',
        name,

        fetchOptions: async () => {
          const { data, error } = await supabase.from('categories').select('id, name');

          if (error) throw error;
          return data ?? [];
        },

        insert: async (normalizedName) => {
          const { data, error } = await supabase
            .from('categories')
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
        queryKey: ['categories'],
      });
    },
  });
}
