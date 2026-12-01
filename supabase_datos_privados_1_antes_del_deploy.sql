-- ========================================================================================
-- DATOS PRIVADOS, PASO 1 DE 2: EJECUTAR ANTES DE PUBLICAR EL CODIGO NUEVO
-- ========================================================================================
-- Ejecutar una vez en el SQL Editor de Supabase (proyecto de produccion de GMX Gaming),
-- DESPUES de supabase_profiles_lockdown.sql y supabase_validations_lockdown.sql (usa sus
-- funciones is_gmx_editor_admin(), gmx_owns_validation() y gmx_manages_team()).
--
-- Este paso no quita nada que la web use hoy: la version actual del sitio sigue funcionando.
-- Prepara lo que necesita el codigo nuevo y cierra Storage.
--
-- Que hace:
--   1. Storage. El esquema original dejaba que cualquiera, sin sesion, subiera, reemplazara o
--      borrara logos, fotos y documentos (reglas "Public ... Teams Bucket") y leyera el bucket
--      'documents' (INE, pasaporte). Queda asi:
--        - 'avatars' y 'teams': se ven publicamente; subir, cualquier usuario con sesion;
--          reemplazar o borrar, solo administradores principal y secundario.
--        - 'documents': privado; ver, solo administradores (incluido el Visitante, que revisa
--          el panel); subir, cualquier usuario con sesion; reemplazar o borrar, solo
--          administradores principal y secundario.
--      Reemplaza las reglas de supabase_documents_private.sql y supabase_images_protect.sql
--      (dejaban al Admin Visitante reemplazar y borrar archivos). No toca ningun archivo.
--   2. Vista validation_team_summaries: nombre, tag y categoria de las solicitudes de equipo,
--      sin el resto de los datos (telefono del manager, etc.). La usan el alta de equipo, la
--      edicion de equipo y el alta de contrato para revisar repetidos y categorias.
--   3. Funcion gmx_profiles_private(ids): correo, telefono, fecha de nacimiento y documentos
--      de los perfiles pedidos; solo devuelve los del propio usuario o, a un administrador,
--      los de todos. El codigo nuevo lee esos datos solo por aqui.
--   4. Funcion gmx_player_genders(ids): solo el genero de los jugadores, para el limite de
--      contratos que revisa el manager (sin leer sus solicitudes completas).
--   5. Asegura que existan en profiles todas las columnas que el codigo nuevo lee (las agrega
--      vacias si faltara alguna).
--
-- Se puede volver a ejecutar sin problema. Todo va en una transaccion: si algo falla,
-- no se aplica nada.

BEGIN;

-- ----------------------------------------------------------------------------------------
-- 0. Requisitos
-- ----------------------------------------------------------------------------------------
DO $$
BEGIN
  IF to_regprocedure('public.is_gmx_editor_admin()') IS NULL THEN
    RAISE EXCEPTION 'Falta public.is_gmx_editor_admin(): ejecuta antes supabase_profiles_lockdown.sql';
  END IF;
  IF to_regprocedure('public.gmx_owns_validation(text, jsonb)') IS NULL
     OR to_regprocedure('public.gmx_manages_team(text)') IS NULL THEN
    RAISE EXCEPTION 'Faltan funciones de supabase_validations_lockdown.sql: ejecutalo antes';
  END IF;
END $$;

-- ----------------------------------------------------------------------------------------
-- 1. Funciones de apoyo
-- ----------------------------------------------------------------------------------------

-- Administrador de cualquier nivel (igual que en supabase_documents_private.sql).
CREATE OR REPLACE FUNCTION public.is_gmx_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.profiles
    WHERE id = auth.uid()
      AND role IN ('admin', 'admin_principal', 'admin_secundario', 'admin_visitante')
  );
$$;

GRANT EXECUTE ON FUNCTION public.is_gmx_admin() TO anon, authenticated;

-- El usuario actual es manager de un equipo con el que este jugador tiene (o tuvo) contrato.
CREATE OR REPLACE FUNCTION public.gmx_manages_player(p_user text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT auth.uid() IS NOT NULL
    AND COALESCE(p_user, '') <> ''
    AND EXISTS (
      SELECT 1
      FROM public.contracts c
      JOIN public.teams t ON t.id = c.team_id
      WHERE c.player_id::text = p_user
        AND t.manager_id = auth.uid()
    );
$$;

GRANT EXECUTE ON FUNCTION public.gmx_manages_player(text) TO authenticated;

-- Genero de los jugadores pedidos, tomado de su ultima solicitud 'jugador' o 'modificacion'
-- que lo tenga. Es lo unico que el manager necesita de esas solicitudes (limite de contratos
-- varonil / femenil en edit-team-modal.tsx y manager-players.tsx). Solo responde por el
-- propio usuario, por los jugadores con contrato con un equipo suyo y, a un admin, por todos.
CREATE OR REPLACE FUNCTION public.gmx_player_genders(p_ids uuid[])
RETURNS TABLE (user_id uuid, gender text)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT DISTINCT ON (x.pid) x.pid, x.g
  FROM (
    SELECT pid,
           v.created_at,
           NULLIF(trim(COALESCE(v.details->>'gender', v.details->>'genero',
                                v.details->>'item_meta[783]', v.details->'item_meta'->>'783')), '') AS g
    FROM unnest(p_ids) AS pid
    JOIN public.validations v
      ON v.type IN ('jugador', 'modificacion')
     AND (v.details->>'user_id' = pid::text
          OR v.details->>'id' = pid::text
          OR v.details->>'player_id' = pid::text
          OR v.submitted_by = pid::text)
  ) x
  WHERE x.g IS NOT NULL
    AND auth.uid() IS NOT NULL
    AND (x.pid = auth.uid() OR public.is_gmx_admin() OR public.gmx_manages_player(x.pid::text))
  ORDER BY x.pid, x.created_at DESC;
$$;

REVOKE EXECUTE ON FUNCTION public.gmx_player_genders(uuid[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.gmx_player_genders(uuid[]) TO authenticated;

-- ----------------------------------------------------------------------------------------
-- 2. Columnas que lee el codigo nuevo (lib/profile-fields.ts)
-- ----------------------------------------------------------------------------------------
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS name text;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS nickname text;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS game_nickname text;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS discord_handle text;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS role text DEFAULT 'user';
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS avatar_url text;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS avatar text;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS photo_url text;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS cover_url text;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS bio text;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS country text;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS gender text;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS is_player boolean DEFAULT false;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS player_status text DEFAULT 'none';
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS is_featured boolean DEFAULT false;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS edit_requested boolean DEFAULT false;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS can_edit_profile boolean DEFAULT false;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS closest_airport text;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS social_ig text;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS social_tiktok text;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS social_yt text;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS social_fb text;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS social_twitch text;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS social_kick text;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS social_x text;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS created_at timestamptz DEFAULT now();

-- ----------------------------------------------------------------------------------------
-- 3. Datos privados de perfiles (correo, telefono, nacimiento, documentos)
-- ----------------------------------------------------------------------------------------
-- Devuelve, por cada id pedido que el usuario puede ver, un JSON solo con esos campos.
-- Se lee con to_jsonb para no fallar si alguna de esas columnas no existe.
CREATE OR REPLACE FUNCTION public.gmx_profiles_private(p_ids uuid[])
RETURNS TABLE (id uuid, data jsonb)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT p.id,
         COALESCE((
           SELECT jsonb_object_agg(kv.key, kv.value)
           FROM jsonb_each(to_jsonb(p)) AS kv
           WHERE kv.key IN ('email', 'phone', 'birth_date', 'passport_number',
                            'passport_photo_url', 'id_photo_url')
         ), '{}'::jsonb)
  FROM public.profiles p
  WHERE auth.uid() IS NOT NULL
    AND p.id = ANY (p_ids)
    AND (p.id = auth.uid() OR public.is_gmx_admin());
$$;

REVOKE EXECUTE ON FUNCTION public.gmx_profiles_private(uuid[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.gmx_profiles_private(uuid[]) TO authenticated;

-- ----------------------------------------------------------------------------------------
-- 4. Vista con lo minimo de las solicitudes de equipo
-- ----------------------------------------------------------------------------------------
-- Se ejecuta con los permisos de su dueno (no con los de quien la consulta), asi muestra las
-- solicitudes de todos los equipos aunque validations quede privada en el paso 2; por eso
-- solo expone estos campos.
CREATE OR REPLACE VIEW public.validation_team_summaries AS
SELECT
  v.id,
  v.type,
  v.status,
  v.created_at,
  jsonb_strip_nulls(jsonb_build_object(
    'id',             v.details->'id',
    'team_id',        v.details->'team_id',
    'name',           v.details->'name',
    'tag',            v.details->'tag',
    'tipoEquipo',     v.details->'tipoEquipo',
    'item_meta[782]', v.details->'item_meta[782]'
  )) AS details
FROM public.validations v
WHERE v.type = 'equipo'
   OR (v.type = 'modificacion' AND COALESCE(v.details->>'team_id', '') <> '');

REVOKE ALL ON public.validation_team_summaries FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.validation_team_summaries TO authenticated;

-- ----------------------------------------------------------------------------------------
-- 5. Storage: buckets 'avatars', 'teams' y 'documents'
-- ----------------------------------------------------------------------------------------
-- Reglas abiertas del esquema original
DROP POLICY IF EXISTS "Public Read Teams Bucket" ON storage.objects;
DROP POLICY IF EXISTS "Public Insert Teams Bucket" ON storage.objects;
DROP POLICY IF EXISTS "Public Update Teams Bucket" ON storage.objects;
DROP POLICY IF EXISTS "Public Delete Teams Bucket" ON storage.objects;

-- Permisivas: que se puede hacer en estos tres buckets
DROP POLICY IF EXISTS "GMX archivos: ver imagenes" ON storage.objects;
CREATE POLICY "GMX archivos: ver imagenes" ON storage.objects
  FOR SELECT TO public
  USING (bucket_id IN ('avatars', 'teams'));

DROP POLICY IF EXISTS "GMX archivos: admins ven documentos" ON storage.objects;
CREATE POLICY "GMX archivos: admins ven documentos" ON storage.objects
  FOR SELECT TO authenticated
  USING (bucket_id = 'documents' AND public.is_gmx_admin());

DROP POLICY IF EXISTS "GMX archivos: subir con sesion" ON storage.objects;
CREATE POLICY "GMX archivos: subir con sesion" ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (bucket_id IN ('avatars', 'teams', 'documents'));

DROP POLICY IF EXISTS "GMX archivos: admins reemplazan" ON storage.objects;
CREATE POLICY "GMX archivos: admins reemplazan" ON storage.objects
  FOR UPDATE TO authenticated
  USING (bucket_id IN ('avatars', 'teams', 'documents') AND public.is_gmx_editor_admin())
  WITH CHECK (bucket_id IN ('avatars', 'teams', 'documents') AND public.is_gmx_editor_admin());

DROP POLICY IF EXISTS "GMX archivos: admins borran" ON storage.objects;
CREATE POLICY "GMX archivos: admins borran" ON storage.objects
  FOR DELETE TO authenticated
  USING (bucket_id IN ('avatars', 'teams', 'documents') AND public.is_gmx_editor_admin());

-- Restrictivas: se cumplen aunque exista otra regla abierta para estos buckets
DROP POLICY IF EXISTS "GMX archivos: limite de lectura" ON storage.objects;
CREATE POLICY "GMX archivos: limite de lectura" ON storage.objects
  AS RESTRICTIVE FOR SELECT TO public
  USING (bucket_id <> 'documents' OR public.is_gmx_admin());

DROP POLICY IF EXISTS "GMX archivos: limite de subida" ON storage.objects;
CREATE POLICY "GMX archivos: limite de subida" ON storage.objects
  AS RESTRICTIVE FOR INSERT TO public
  WITH CHECK (bucket_id NOT IN ('avatars', 'teams', 'documents') OR auth.uid() IS NOT NULL);

DROP POLICY IF EXISTS "GMX archivos: limite de cambios" ON storage.objects;
CREATE POLICY "GMX archivos: limite de cambios" ON storage.objects
  AS RESTRICTIVE FOR UPDATE TO public
  USING (bucket_id NOT IN ('avatars', 'teams', 'documents') OR public.is_gmx_editor_admin())
  WITH CHECK (bucket_id NOT IN ('avatars', 'teams', 'documents') OR public.is_gmx_editor_admin());

DROP POLICY IF EXISTS "GMX archivos: limite de borrado" ON storage.objects;
CREATE POLICY "GMX archivos: limite de borrado" ON storage.objects
  AS RESTRICTIVE FOR DELETE TO public
  USING (bucket_id NOT IN ('avatars', 'teams', 'documents') OR public.is_gmx_editor_admin());

-- Reglas anteriores de supabase_documents_private.sql y supabase_images_protect.sql
DROP POLICY IF EXISTS "GMX documentos: solo admins leen" ON storage.objects;
DROP POLICY IF EXISTS "GMX documentos: admins pueden leer" ON storage.objects;
DROP POLICY IF EXISTS "GMX documentos: subir solo con sesion" ON storage.objects;
DROP POLICY IF EXISTS "GMX documentos: usuarios pueden subir" ON storage.objects;
DROP POLICY IF EXISTS "GMX documentos: solo admins modifican" ON storage.objects;
DROP POLICY IF EXISTS "GMX documentos: solo admins borran" ON storage.objects;
DROP POLICY IF EXISTS "GMX imagenes: subir solo con sesion" ON storage.objects;
DROP POLICY IF EXISTS "GMX imagenes: usuarios pueden subir" ON storage.objects;
DROP POLICY IF EXISTS "GMX imagenes: solo admins modifican" ON storage.objects;
DROP POLICY IF EXISTS "GMX imagenes: solo admins borran" ON storage.objects;

-- 'documents' privado: los enlaces publicos dejan de abrir (el panel usa enlaces firmados)
UPDATE storage.buckets SET public = false WHERE id = 'documents';

COMMIT;

-- ----------------------------------------------------------------------------------------
-- Comprobacion (opcional, ejecutar aparte)
--
-- Storage: deben aparecer las 9 reglas "GMX archivos: ..." y ninguna "Public ... Teams Bucket":
--
--   SELECT policyname, permissive, cmd FROM pg_policies
--   WHERE schemaname = 'storage' AND tablename = 'objects' ORDER BY policyname;
--
-- 'documents' debe decir public = false:
--
--   SELECT id, public FROM storage.buckets ORDER BY id;
-- ----------------------------------------------------------------------------------------
