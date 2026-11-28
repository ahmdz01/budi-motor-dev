BEGIN;

-- Aktifkan Row Level Security.
ALTER TABLE public.roles
ENABLE ROW LEVEL SECURITY;

-- Cabut seluruh privilege dari pengguna biasa.
REVOKE ALL PRIVILEGES
ON TABLE public.roles
FROM PUBLIC, anon, authenticated;

-- Tidak membuat policy SELECT, INSERT, UPDATE, DELETE.
-- Pengguna biasa tidak memerlukan akses langsung ke tabel ini.
-- service_role tetap mempertahankan privilege yang sudah ada.

COMMIT;