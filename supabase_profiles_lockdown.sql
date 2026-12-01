-- ========================================================================================
-- BLOQUEO DE LA TABLA profiles (roles y permisos)
-- ========================================================================================
-- Ejecutar una vez en el SQL Editor de Supabase (proyecto de produccion de GMX Gaming).
--
-- Problema que corrige:
--   La politica "Admin All" (FOR ALL USING (true) WITH CHECK (true)) dejaba que cualquier
--   visitante, con o sin sesion, cambiara cualquier perfil, incluida la columna role. Asi
--   cualquiera podia darse admin_principal y entrar a /administracion y al overlay.
--
-- Que deja:
--   1. Lectura publica de perfiles: no cambia.
--   2. Cada usuario con sesion puede crear y editar SU perfil, pero no cambiar su rol
--      ni los campos que decide un administrador (is_featured, can_edit_profile).
--   3. Los administradores con permiso de edicion (principal y secundario) pueden editar o
--      borrar cualquier perfil. El Admin Visitante es de solo lectura, como en el panel.
--   4. Solo el Admin Principal cambia roles (assign_user_role o UPDATE directo).
--   5. Las cuentas de la lista de correos maestros pueden darse admin_principal a si mismas
--      (lo que hace lib/auth-context.tsx al iniciar sesion). La lista vive aqui, en SQL.
--   6. El SQL Editor, el service_role y las funciones internas (handle_new_user,
--      assign_user_role) siguen pudiendo escribir sin restriccion.
--
-- Se puede volver a ejecutar sin problema. Todo va en una transaccion: si algo falla,
-- no se aplica nada.
--
-- IMPORTANTE: supabase_validations_lockdown.sql reemplaza el trigger profiles_guard_role de
-- este archivo por una version que tambien protege player_status. Si vuelves a ejecutar este
-- archivo, ejecuta despues supabase_validations_lockdown.sql.

BEGIN;

ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;

-- ----------------------------------------------------------------------------------------
-- 1. Funciones de apoyo
-- ----------------------------------------------------------------------------------------

-- Administrador que puede modificar datos (sin el Admin Visitante, que solo mira).
CREATE OR REPLACE FUNCTION public.is_gmx_editor_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.profiles
    WHERE id = auth.uid()
      AND role IN ('admin', 'admin_principal', 'admin_secundario')
  );
$$;

GRANT EXECUTE ON FUNCTION public.is_gmx_editor_admin() TO anon, authenticated;

-- Admin Principal: el unico que asigna roles (mismo criterio que is_overlay_manager()).
CREATE OR REPLACE FUNCTION public.is_gmx_principal_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.profiles
    WHERE id = auth.uid()
      AND role IN ('admin', 'admin_principal')
  );
$$;

GRANT EXECUTE ON FUNCTION public.is_gmx_principal_admin() TO anon, authenticated;

-- Correos de los Admin Principal (la misma lista que isMasterAdminEmail en lib/auth-context.tsx).
-- El correo se toma de auth.users (no lo puede alterar el cliente) y debe estar confirmado.
CREATE OR REPLACE FUNCTION public.is_gmx_master_email()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, auth
AS $$
  SELECT EXISTS (
    SELECT 1 FROM auth.users u
    WHERE u.id = auth.uid()
      AND u.email_confirmed_at IS NOT NULL
      AND lower(trim(u.email)) IN (
        'rulodevilsjr@gmail.com',
        'rulodevils88@gmail.com',
        'raul.julian@gmx.gg',
        'kike_301097@hotmail.com'
      )
  );
$$;

GRANT EXECUTE ON FUNCTION public.is_gmx_master_email() TO authenticated;

-- ----------------------------------------------------------------------------------------
-- 2. Trigger: nadie cambia role (ni los campos de administrador) sin permiso
-- ----------------------------------------------------------------------------------------
-- Es SECURITY INVOKER a proposito: asi current_user dice quien hace el cambio.
--   - anon / authenticated: peticion desde la web (supabase-js). Se revisa el permiso.
--   - cualquier otro (postgres, service_role, supabase_auth_admin): SQL Editor, servidor o
--     una funcion SECURITY DEFINER como assign_user_role o handle_new_user. Se permite;
--     assign_user_role hace su propia comprobacion.
-- is_featured y can_edit_profile se leen con to_jsonb para no fallar si alguna de esas
-- columnas no existe en la base.
CREATE OR REPLACE FUNCTION public.profiles_guard_role()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  new_row jsonb := to_jsonb(NEW);
  old_row jsonb;
  admin_fields_changed boolean;
  role_changed boolean;
BEGIN
  IF current_user NOT IN ('anon', 'authenticated') THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'INSERT' THEN
    admin_fields_changed :=
      COALESCE((new_row->>'is_featured')::boolean, false)
      OR COALESCE((new_row->>'can_edit_profile')::boolean, false);
    -- Crear un perfil con rol de usuario normal siempre esta permitido
    role_changed := NEW.role IS NOT NULL AND NEW.role <> 'user';
  ELSE
    old_row := to_jsonb(OLD);
    admin_fields_changed :=
      (new_row->'is_featured') IS DISTINCT FROM (old_row->'is_featured')
      OR (new_row->'can_edit_profile') IS DISTINCT FROM (old_row->'can_edit_profile');
    role_changed := NEW.role IS DISTINCT FROM OLD.role;
  END IF;

  -- Destacar jugadores o habilitar la edicion del perfil: solo administradores editores
  IF admin_fields_changed AND NOT public.is_gmx_editor_admin() THEN
    RAISE EXCEPTION 'Solo un administrador puede cambiar is_featured o can_edit_profile'
      USING ERRCODE = '42501';
  END IF;

  IF NOT role_changed THEN
    RETURN NEW;
  END IF;

  IF public.is_gmx_principal_admin() THEN
    RETURN NEW;
  END IF;

  -- Correo maestro: puede darse admin_principal a si mismo (lib/auth-context.tsx)
  IF NEW.id = auth.uid()
     AND NEW.role = 'admin_principal'
     AND public.is_gmx_master_email() THEN
    RETURN NEW;
  END IF;

  RAISE EXCEPTION 'Solo el Admin Principal puede cambiar roles'
    USING ERRCODE = '42501';
END;
$$;

DROP TRIGGER IF EXISTS profiles_guard_role ON public.profiles;
CREATE TRIGGER profiles_guard_role
  BEFORE INSERT OR UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.profiles_guard_role();

-- ----------------------------------------------------------------------------------------
-- 3. Politicas de escritura
-- ----------------------------------------------------------------------------------------
-- Se quitan TODAS las politicas de profiles que no son solo de lectura ("Admin All" y
-- cualquier variante creada por scripts anteriores). Las de SELECT no se tocan.
DO $$
DECLARE
  pol record;
BEGIN
  FOR pol IN
    SELECT policyname FROM pg_policies
    WHERE schemaname = 'public' AND tablename = 'profiles' AND cmd <> 'SELECT'
  LOOP
    EXECUTE format('DROP POLICY %I ON public.profiles', pol.policyname);
  END LOOP;

  -- Si la unica lectura publica venia de "Admin All", se recrea
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies
    WHERE schemaname = 'public' AND tablename = 'profiles' AND cmd = 'SELECT'
  ) THEN
    CREATE POLICY "Public Read Profiles" ON public.profiles FOR SELECT USING (true);
  END IF;
END $$;

-- Crear el propio perfil
CREATE POLICY "Profiles: crear el propio" ON public.profiles
  FOR INSERT TO authenticated
  WITH CHECK (auth.uid() = id);

-- Editar el propio perfil (el trigger impide cambiar role)
CREATE POLICY "Profiles: editar el propio" ON public.profiles
  FOR UPDATE TO authenticated
  USING (auth.uid() = id)
  WITH CHECK (auth.uid() = id);

-- Administradores (principal y secundario): editar cualquier perfil (el rol sigue
-- protegido por el trigger)
CREATE POLICY "Profiles: admins editan" ON public.profiles
  FOR UPDATE TO authenticated
  USING (public.is_gmx_editor_admin())
  WITH CHECK (public.is_gmx_editor_admin());

-- Administradores (principal y secundario): borrar perfiles
CREATE POLICY "Profiles: admins borran" ON public.profiles
  FOR DELETE TO authenticated
  USING (public.is_gmx_editor_admin());

-- ----------------------------------------------------------------------------------------
-- 4. assign_user_role: solo el Admin Principal y solo roles conocidos
-- ----------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.assign_user_role(target_user_id uuid, new_role text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT public.is_gmx_principal_admin() THEN
    RAISE EXCEPTION 'Solo el Admin Principal puede asignar roles'
      USING ERRCODE = '42501';
  END IF;

  IF new_role IS NULL OR new_role NOT IN ('user', 'admin_principal', 'admin_secundario', 'admin_visitante') THEN
    RAISE EXCEPTION 'Rol no valido: %', new_role
      USING ERRCODE = '22023';
  END IF;

  UPDATE public.profiles
  SET role = new_role
  WHERE id = target_user_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'No existe el perfil %', target_user_id
      USING ERRCODE = 'P0002';
  END IF;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.assign_user_role(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.assign_user_role(uuid, text) TO authenticated;

COMMIT;

-- ----------------------------------------------------------------------------------------
-- Comprobacion (opcional, ejecutar aparte): deben aparecer solo la(s) politica(s) de
-- lectura y las cuatro "Profiles: ..." de este archivo.
--
--   SELECT policyname, cmd, roles FROM pg_policies
--   WHERE schemaname = 'public' AND tablename = 'profiles' ORDER BY cmd, policyname;
-- ----------------------------------------------------------------------------------------
