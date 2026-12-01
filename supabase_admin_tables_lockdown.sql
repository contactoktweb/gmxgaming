-- ========================================================================================
-- BLOQUEO DE ESCRITURA EN TORNEOS, CONTENIDO, CONFIGURACION Y player_game_info
-- ========================================================================================
-- Ejecutar una vez en el SQL Editor de Supabase (proyecto de produccion de GMX Gaming),
-- DESPUES de supabase_profiles_lockdown.sql (usa public.is_gmx_editor_admin()). Es
-- independiente de supabase_validations_lockdown.sql: no toca las tablas de ese archivo.
--
-- Problema que corrige:
--   Estas tablas tenian politicas de escritura abiertas (FOR ALL USING (true)) y app_settings
--   tenia el RLS desactivado. Cualquiera, con o sin sesion, podia crear, cambiar o borrar
--   torneos, partidos, inscripciones, plantillas, casters, multimedia y la configuracion del
--   sitio (patrocinadores, textos). En player_game_info un administrador no podia editar la
--   cuenta de juego de un jugador (solo habia politicas para el propio usuario).
--
-- Que deja (la LECTURA no cambia: lo que hoy es publico sigue siendo publico):
--   - tournaments, matches, tournament_teams, tournament_templates, tournament_participants,
--     casters, media, media_links, admin_settings y app_settings: solo escriben los
--     administradores principal y secundario. En el codigo solo las escribe el panel de
--     administracion (components/dashboard/admin-*.tsx).
--   - player_game_info: cada jugador crea y edita la suya (alta-jugador-form.tsx); los
--     administradores, todas (admin-players.tsx, admin-validations.tsx). Borrar: admins.
--   - El Admin Visitante queda de solo lectura, como en el panel.
--   - El SQL Editor y el service_role no tienen restriccion.
--
-- Las tablas que no existan en la base se omiten (aparece un aviso).
-- Se puede volver a ejecutar sin problema. Todo va en una transaccion: si algo falla,
-- no se aplica nada.

BEGIN;

-- ----------------------------------------------------------------------------------------
-- 0. Requisito: supabase_profiles_lockdown.sql ya ejecutado
-- ----------------------------------------------------------------------------------------
DO $$
BEGIN
  IF to_regprocedure('public.is_gmx_editor_admin()') IS NULL THEN
    RAISE EXCEPTION 'Falta public.is_gmx_editor_admin(): ejecuta antes supabase_profiles_lockdown.sql';
  END IF;
END $$;

-- ----------------------------------------------------------------------------------------
-- 1. Funcion temporal: activa RLS, quita las politicas de escritura y conserva la lectura
--    publica que la tabla tenia (por RLS desactivado o por una FOR ALL USING (true)).
--    Se borra al final de este archivo.
-- ----------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.gmx_reset_write_policies(tbl text)
RETURNS boolean
LANGUAGE plpgsql
AS $$
DECLARE
  rel regclass := to_regclass('public.' || tbl);
  was_public boolean;
  pol record;
BEGIN
  IF rel IS NULL THEN
    RAISE NOTICE 'La tabla public.% no existe: se omite', tbl;
    RETURN false;
  END IF;

  SELECT NOT c.relrowsecurity INTO was_public FROM pg_class c WHERE c.oid = rel;
  was_public := was_public OR EXISTS (
    SELECT 1 FROM pg_policies p
    WHERE p.schemaname = 'public' AND p.tablename = tbl
      AND p.cmd IN ('SELECT', 'ALL')
      AND p.permissive = 'PERMISSIVE'
      AND p.qual = 'true'
      AND (p.roles && ARRAY['public', 'anon']::name[])
  );

  EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', tbl);

  FOR pol IN
    SELECT policyname FROM pg_policies
    WHERE schemaname = 'public' AND tablename = tbl AND cmd <> 'SELECT'
  LOOP
    EXECUTE format('DROP POLICY %I ON public.%I', pol.policyname, tbl);
  END LOOP;

  IF was_public AND NOT EXISTS (
    SELECT 1 FROM pg_policies
    WHERE schemaname = 'public' AND tablename = tbl AND cmd = 'SELECT'
  ) THEN
    EXECUTE format('CREATE POLICY "GMX: lectura publica" ON public.%I FOR SELECT USING (true)', tbl);
  END IF;

  RETURN true;
END;
$$;

-- ----------------------------------------------------------------------------------------
-- 2. Tablas que solo escribe el panel de administracion
-- ----------------------------------------------------------------------------------------
DO $$
DECLARE
  tbl text;
BEGIN
  FOREACH tbl IN ARRAY ARRAY[
    'tournaments', 'matches', 'tournament_teams', 'tournament_templates',
    'tournament_participants', 'casters', 'media', 'media_links',
    'admin_settings', 'app_settings'
  ] LOOP
    IF public.gmx_reset_write_policies(tbl) THEN
      EXECUTE format(
        'CREATE POLICY "GMX: admins escriben" ON public.%I FOR ALL TO authenticated '
        'USING (public.is_gmx_editor_admin()) WITH CHECK (public.is_gmx_editor_admin())',
        tbl);
    END IF;
  END LOOP;
END $$;

-- ----------------------------------------------------------------------------------------
-- 3. player_game_info: cada jugador la suya; administradores todas
-- ----------------------------------------------------------------------------------------
DO $$
BEGIN
  IF public.gmx_reset_write_policies('player_game_info') THEN
    CREATE POLICY "GMX: game info propia o admin crea" ON public.player_game_info
      FOR INSERT TO authenticated
      WITH CHECK (profile_id = auth.uid() OR public.is_gmx_editor_admin());

    CREATE POLICY "GMX: game info propia o admin edita" ON public.player_game_info
      FOR UPDATE TO authenticated
      USING (profile_id = auth.uid() OR public.is_gmx_editor_admin())
      WITH CHECK (profile_id = auth.uid() OR public.is_gmx_editor_admin());

    CREATE POLICY "GMX: admins borran game info" ON public.player_game_info
      FOR DELETE TO authenticated
      USING (public.is_gmx_editor_admin());
  END IF;
END $$;

-- ----------------------------------------------------------------------------------------
-- 4. Limpieza
-- ----------------------------------------------------------------------------------------
DROP FUNCTION public.gmx_reset_write_policies(text);

COMMIT;

-- ----------------------------------------------------------------------------------------
-- Comprobacion (opcional, ejecutar aparte).
--
-- Ninguna politica de escritura debe quedar abierta en todo el esquema publico (con este
-- archivo, supabase_profiles_lockdown.sql y supabase_validations_lockdown.sql aplicados,
-- debe devolver 0 filas):
--
--   SELECT tablename, policyname, cmd FROM pg_policies
--   WHERE schemaname = 'public' AND cmd <> 'SELECT'
--     AND (qual = 'true' OR with_check = 'true');
--
-- Tablas del esquema publico que siguen sin RLS (cualquiera puede escribir en ellas):
--
--   SELECT relname FROM pg_class
--   WHERE relnamespace = 'public'::regnamespace AND relkind = 'r' AND NOT relrowsecurity;
-- ----------------------------------------------------------------------------------------
