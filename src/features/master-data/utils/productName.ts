
export interface ProductNameParts {
  name: string | null;
  type: string | null;
  specification: string | null;
}

function normalizeToken(word: string): string {
  return word
    .toLocaleLowerCase('id-ID')
    .replace(/[.,;:()[\]{}]/g, '');
}

export function buildProductName(result: ProductNameParts): string {
  const parts = [
    result.name,
    result.type,
    result.specification,
  ]
    .map((value) => value?.trim().replace(/\s+/g, ' ') ?? '')
    .filter((value) => value.length > 0);

  const acceptedParts: string[] = [];

  for (const part of parts) {
    const words = part.split(/\s+/);

    const currentWords = words.map(normalizeToken);

    const previousWords = acceptedParts
      .flatMap((value) => value.split(/\s+/))
      .map(normalizeToken);

    let overlap = 0;

    // Hanya hilangkan pengulangan yang bertemu
    // pada batas akhir bagian sebelumnya.
    for (
      let size = Math.min(words.length, previousWords.length);
      size > 0;
      size--
    ) {
      const startIndex = previousWords.length - size;

      const isDuplicate = currentWords
        .slice(0, size)
        .every(
          (word, offset) =>
            word.length > 0 &&
            word === previousWords[startIndex + offset],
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
