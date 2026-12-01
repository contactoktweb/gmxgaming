-- ========================================================================================
-- DATOS PRIVADOS, PASO 2 DE 2: EJECUTAR DESPUES DE PUBLICAR EL CODIGO NUEVO
-- ========================================================================================
-- Ejecutar en el SQL Editor de Supabase (proyecto de produccion de GMX Gaming) SOLO cuando
-- Vercel ya haya publicado la version que lee los perfiles con lib/profile-fields.ts, y
-- despues de supabase_datos_privados_1_antes_del_deploy.sql.
-- Si se ejecuta antes, el inicio de sesion y los paneles de la version anterior dejan de
-- cargar los perfiles (pedian todas las columnas con select('*')).
--
-- Problema que corrige:
--   1. profiles se podia leer completa sin sesion, incluidos correo, telefono, fecha de
--      nacimiento, numero de pasaporte y las rutas de las fotos de INE y pasaporte.
--   2. validations se podia leer completa sin sesion. Las solicitudes 'jugador' y
--      'modificacion' guardan esos mismos datos; las de equipo, el telefono del manager; las
--      de contrato, el correo del admin que las aprobo.
--
-- Que deja:
--   profiles: todas las columnas se siguen leyendo publicamente MENOS email, phone,
--     birth_date, passport_number, passport_photo_url e id_photo_url. Esas solo se leen con
--     gmx_profiles_private() (el propio usuario y los administradores). Se pueden seguir
--     guardando igual que antes (solo cambia la lectura).
--   validations (lectura):
--     - Administradores (incluido el Visitante, que revisa el panel): todas.
--     - Cada usuario: las suyas (gmx_owns_validation()).
--     - El manager de un equipo: las de su equipo (contratos, bajas, modificaciones,
--       inscripciones). No las solicitudes de sus jugadores, que tienen sus datos privados:
--       del jugador solo obtiene el genero, con gmx_player_genders() (paso 1).
--     - Sin sesion: ninguna. Para revisar nombres y tags repetidos y categorias, el codigo
--       usa la vista validation_team_summaries (paso 1).
--
-- Se puede volver a ejecutar sin problema. Todo va en una transaccion: si algo falla,
-- no se aplica nada.

BEGIN;

-- ----------------------------------------------------------------------------------------
-- 0. Requisito: paso 1 ya ejecutado
-- ----------------------------------------------------------------------------------------
DO $$
BEGIN
  IF to_regprocedure('public.gmx_profiles_private(uuid[])') IS NULL
     OR to_regprocedure('public.gmx_player_genders(uuid[])') IS NULL
     OR to_regclass('public.validation_team_summaries') IS NULL THEN
    RAISE EXCEPTION 'Falta el paso 1: ejecuta antes supabase_datos_privados_1_antes_del_deploy.sql';
  END IF;
END $$;

-- ----------------------------------------------------------------------------------------
-- 1. profiles: ocultar las columnas privadas
-- ----------------------------------------------------------------------------------------
-- Se quita el permiso de lectura de toda la tabla y se vuelve a dar columna por columna,
-- a todas las que existan menos las privadas. INSERT y UPDATE no cambian.
DO $$
DECLARE
  public_cols text;
BEGIN
  SELECT string_agg(format('%I', column_name), ', ' ORDER BY ordinal_position)
  INTO public_cols
  FROM information_schema.columns
  WHERE table_schema = 'public'
    AND table_name = 'profiles'
    AND column_name NOT IN ('email', 'phone', 'birth_date', 'passport_number',
                            'passport_photo_url', 'id_photo_url');

  EXECUTE 'REVOKE SELECT ON public.profiles FROM anon, authenticated';
  EXECUTE format('GRANT SELECT (%s) ON public.profiles TO anon, authenticated', public_cols);
END $$;

-- ----------------------------------------------------------------------------------------
-- 2. validations: quien puede leer
-- ----------------------------------------------------------------------------------------
DO $$
DECLARE
  pol record;
BEGIN
  -- Se quitan las lecturas existentes ("Public Read Validations" y similares). Las politicas
  -- FOR ALL de los administradores (supabase_validations_lockdown.sql) no se tocan.
  FOR pol IN
    SELECT policyname FROM pg_policies
    WHERE schemaname = 'public' AND tablename = 'validations' AND cmd = 'SELECT'
  LOOP
    EXECUTE format('DROP POLICY %I ON public.validations', pol.policyname);
  END LOOP;
END $$;

CREATE POLICY "Validations: lectura del dueno, su equipo o admin" ON public.validations
  FOR SELECT TO authenticated
  USING (
    public.is_gmx_admin()
    OR public.gmx_owns_validation(submitted_by, details)
    OR public.gmx_manages_team(details->>'team_id')
    OR (type = 'equipo' AND public.gmx_manages_team(details->>'id'))
  );

COMMIT;

-- ----------------------------------------------------------------------------------------
-- Comprobacion (opcional, ejecutar aparte)
--
-- Columnas de profiles que anon ya NO puede leer (deben salir las 6 privadas que existan):
--
--   SELECT column_name FROM information_schema.columns c
--   WHERE c.table_schema = 'public' AND c.table_name = 'profiles'
--     AND NOT has_column_privilege('anon', 'public.profiles', c.column_name, 'SELECT');
--
-- Lectura de validations: debe aparecer solo "Validations: lectura del dueno, su equipo o
-- admin" (y la FOR ALL de administradores):
--
--   SELECT policyname, cmd FROM pg_policies
--   WHERE schemaname = 'public' AND tablename = 'validations' AND cmd IN ('SELECT', 'ALL');
--
-- Para deshacer solo lo de profiles (si algo de la web dejara de cargar):
--
--   GRANT SELECT ON public.profiles TO anon, authenticated;
-- ----------------------------------------------------------------------------------------
