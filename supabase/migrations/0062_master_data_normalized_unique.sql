BEGIN;

-- Mencegah kategori duplikat berdasarkan nama yang dinormalisasi.
CREATE UNIQUE INDEX categories_name_normalized_key
ON public.categories (
  (
    btrim(
      regexp_replace(
        lower(
          regexp_replace(
            normalize(name::text, NFKD),
            U&'[\0300-\036f]',
            '',
            'g'
          )
        ),
        '[^a-z0-9]+',
        ' ',
        'g'
      )
    )
  )
);

-- Mencegah merek duplikat berdasarkan nama yang dinormalisasi.
CREATE UNIQUE INDEX brands_name_normalized_key
ON public.brands (
  (
    btrim(
      regexp_replace(
        lower(
          regexp_replace(
            normalize(name::text, NFKD),
            U&'[\0300-\036f]',
            '',
            'g'
          )
        ),
        '[^a-z0-9]+',
        ' ',
        'g'
      )
    )
  )
);

COMMIT;
