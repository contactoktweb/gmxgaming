-- ========================================================================================
-- BLOQUEO DE validations, teams, contracts y players (y de player_status en profiles)
-- ========================================================================================
-- Ejecutar una vez en el SQL Editor de Supabase (proyecto de produccion de GMX Gaming),
-- DESPUES de supabase_profiles_lockdown.sql (usa public.is_gmx_editor_admin() y reemplaza el
-- trigger profiles_guard_role que ese archivo crea).
--
-- Problema que corrige:
--   validations, teams, contracts y players tenian politicas de escritura abiertas
--   (WITH CHECK (true) / FOR ALL USING (true)), y supabase_production_schema.sql dejaba
--   validations sin RLS. Asi cualquiera (con o sin sesion) podia:
--     - cambiar el status de su solicitud 'jugador' a 'approved'/'active' y quedar como
--       jugador aprobado (lib/auth-context.tsx y components/forms/alta-contrato-form.tsx);
--     - poner su propio profiles.player_status en 'active' (profiles_lockdown solo protegia
--       role, is_featured y can_edit_profile);
--     - editar, aprobar o borrar equipos, contratos y jugadores ajenos.
--
-- Que deja (resumen):
--   Lectura: publica en las cuatro tablas, como hoy (el codigo la usa desde el navegador).
--   Administradores con permiso de edicion (principal y secundario, is_gmx_editor_admin()):
--     todo. El Admin Visitante sigue siendo de solo lectura.
--   validations:
--     INSERT  con sesion y status 'pending'. Una 'modificacion' o 'inscripcion_torneo' de un
--             equipo solo la envia el manager de ese equipo. Excepcion: el manager de un
--             equipo puede registrar la auditoria 'contrato' de su equipo ya en 'active'
--             (lib/contract-service.ts, cuando no existia la solicitud).
--     UPDATE  el dueno de la solicitud, mientras este 'pending' o 'rejected' y sin sacarla de
--             esos dos estados (reenviar, cambiar datos o la foto). El manager de un equipo
--             sincroniza las solicitudes 'contrato' y 'baja_contrato' de SU equipo
--             (pending / active / rejected), como hace lib/contract-service.ts.
--     DELETE  solo administradores.
--   teams:
--     INSERT  con sesion, manager_id = el propio usuario y status 'pending'.
--     UPDATE / DELETE  solo administradores (los managers piden cambios con una
--             'modificacion' en validations).
--   contracts:
--     INSERT  el propio jugador, con status 'pending_manager'.
--     UPDATE  el jugador del contrato o el manager del equipo, solo con las transiciones de
--             estado que usa la web (trigger contracts_guard). No pueden cambiar jugador,
--             equipo, roles ni fechas de fin.
--     DELETE  solo administradores.
--   players:  escritura solo administradores (el codigo solo la lee).
--   profiles: un usuario no admin solo puede poner su player_status en 'pending', o en
--             'active' si existe una validacion 'jugador' aprobada para el (mismo criterio
--             que lib/auth-context.tsx). Un jugador 'banned' o 'inactive' no puede cambiarlo.
--
-- El SQL Editor, el service_role y las funciones SECURITY DEFINER (expire_contracts,
-- handle_new_user, assign_user_role) no pasan por estas reglas.
--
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
-- 1. Funciones de apoyo
-- ----------------------------------------------------------------------------------------

-- Correo confirmado de un usuario (minusculas). Se toma de auth.users: el cliente no lo altera.
CREATE OR REPLACE FUNCTION public.gmx_user_email(p_user uuid)
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, auth
AS $$
  SELECT lower(trim(u.email))
  FROM auth.users u
  WHERE u.id = p_user
    AND u.email_confirmed_at IS NOT NULL;
$$;

REVOKE EXECUTE ON FUNCTION public.gmx_user_email(uuid) FROM PUBLIC, anon, authenticated;

-- El usuario actual es el manager del equipo (el id llega como texto desde details jsonb).
CREATE OR REPLACE FUNCTION public.gmx_manages_team(p_team_id text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT auth.uid() IS NOT NULL
    AND p_team_id IS NOT NULL
    AND EXISTS (
      SELECT 1 FROM public.teams t
      WHERE t.id::text = p_team_id
        AND t.manager_id = auth.uid()
    );
$$;

GRANT EXECUTE ON FUNCTION public.gmx_manages_team(text) TO anon, authenticated;

-- La solicitud es del usuario actual: los mismos campos con los que el codigo busca
-- "mis solicitudes" (user-profile.tsx, alta-jugador-form.tsx, auth-context.tsx).
CREATE OR REPLACE FUNCTION public.gmx_owns_validation(p_submitted_by text, p_details jsonb)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT auth.uid() IS NOT NULL AND (
    p_details->>'user_id' = auth.uid()::text
    OR p_details->>'player_id' = auth.uid()::text
    OR p_details->>'manager_id' = auth.uid()::text
    OR p_submitted_by = auth.uid()::text
    OR lower(trim(p_submitted_by)) = public.gmx_user_email(auth.uid())
  );
$$;

GRANT EXECUTE ON FUNCTION public.gmx_owns_validation(text, jsonb) TO anon, authenticated;

-- Una 'modificacion' o 'inscripcion_torneo' que apunta a un equipo solo puede venir de su
-- manager (si no, cualquiera podria proponer cambios o inscripciones de un equipo ajeno).
CREATE OR REPLACE FUNCTION public.gmx_validation_team_ok(p_type text, p_details jsonb)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT p_type IS DISTINCT FROM 'modificacion' AND p_type IS DISTINCT FROM 'inscripcion_torneo'
    OR COALESCE(p_details->>'team_id', '') = ''
    OR public.gmx_manages_team(p_details->>'team_id');
$$;

GRANT EXECUTE ON FUNCTION public.gmx_validation_team_ok(text, jsonb) TO anon, authenticated;

-- Existe una validacion 'jugador' aprobada para el usuario. Mismo criterio que
-- lib/auth-context.tsx: type 'jugador', status 'active' o 'approved', y details.user_id,
-- submitted_by = id o submitted_by = correo (aqui, solo el correo confirmado).
CREATE OR REPLACE FUNCTION public.gmx_has_approved_player_validation(p_user uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT p_user IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.validations v
    WHERE v.type = 'jugador'
      AND v.status IN ('active', 'approved')
      AND (
        v.details->>'user_id' = p_user::text
        OR v.submitted_by = p_user::text
        OR lower(trim(v.submitted_by)) = public.gmx_user_email(p_user)
      )
  );
$$;

GRANT EXECUTE ON FUNCTION public.gmx_has_approved_player_validation(uuid) TO authenticated;

-- ----------------------------------------------------------------------------------------
-- 2. Quitar las politicas de escritura existentes y asegurar la lectura publica
-- ----------------------------------------------------------------------------------------
-- Se quitan TODAS las politicas que no son solo de lectura (incluidas las FOR ALL, como
-- "Admin All" y "Admin Manage Players"). Si la unica lectura venia de una FOR ALL, se
-- recrea una de solo lectura.
DO $$
DECLARE
  tbl text;
  pol record;
BEGIN
  FOREACH tbl IN ARRAY ARRAY['validations', 'teams', 'contracts', 'players'] LOOP
    IF to_regclass('public.' || tbl) IS NULL THEN
      RAISE EXCEPTION 'No existe la tabla public.%', tbl;
    END IF;

    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', tbl);

    FOR pol IN
      SELECT policyname FROM pg_policies
      WHERE schemaname = 'public' AND tablename = tbl AND cmd <> 'SELECT'
    LOOP
      EXECUTE format('DROP POLICY %I ON public.%I', pol.policyname, tbl);
    END LOOP;

    IF NOT EXISTS (
      SELECT 1 FROM pg_policies
      WHERE schemaname = 'public' AND tablename = tbl AND cmd = 'SELECT'
    ) THEN
      EXECUTE format('CREATE POLICY %I ON public.%I FOR SELECT USING (true)',
                     'Public Read ' || initcap(tbl), tbl);
    END IF;
  END LOOP;
END $$;

-- ----------------------------------------------------------------------------------------
-- 3. validations
-- ----------------------------------------------------------------------------------------
CREATE POLICY "Validations: admins todo" ON public.validations
  FOR ALL TO authenticated
  USING (public.is_gmx_editor_admin())
  WITH CHECK (public.is_gmx_editor_admin());

-- Enviar una solicitud: siempre pendiente
CREATE POLICY "Validations: enviar pendiente" ON public.validations
  FOR INSERT TO authenticated
  WITH CHECK (
    status = 'pending'
    AND public.gmx_validation_team_ok(type, details)
  );

-- Manager: registrar la auditoria del contrato de su equipo (approveContractWithSync)
CREATE POLICY "Validations: manager registra contrato" ON public.validations
  FOR INSERT TO authenticated
  WITH CHECK (
    type = 'contrato'
    AND status IN ('pending', 'active')
    AND public.gmx_manages_team(details->>'team_id')
  );

-- Dueno: editar o reenviar su solicitud mientras no este resuelta a su favor
CREATE POLICY "Validations: dueno edita pendiente" ON public.validations
  FOR UPDATE TO authenticated
  USING (
    status IN ('pending', 'rejected')
    AND public.gmx_owns_validation(submitted_by, details)
  )
  WITH CHECK (
    status IN ('pending', 'rejected')
    AND public.gmx_owns_validation(submitted_by, details)
    AND public.gmx_validation_team_ok(type, details)
  );

-- Manager: sincronizar contratos y bajas de su equipo (lib/contract-service.ts)
CREATE POLICY "Validations: manager sincroniza contratos" ON public.validations
  FOR UPDATE TO authenticated
  USING (
    type IN ('contrato', 'baja_contrato')
    AND public.gmx_manages_team(details->>'team_id')
  )
  WITH CHECK (
    type IN ('contrato', 'baja_contrato')
    AND status IN ('pending', 'active', 'rejected')
    AND public.gmx_manages_team(details->>'team_id')
  );

-- ----------------------------------------------------------------------------------------
-- 4. teams
-- ----------------------------------------------------------------------------------------
CREATE POLICY "Teams: admins todo" ON public.teams
  FOR ALL TO authenticated
  USING (public.is_gmx_editor_admin())
  WITH CHECK (public.is_gmx_editor_admin());

-- Alta de equipo (components/forms/alta-equipo-form.tsx): queda pendiente de aprobacion
CREATE POLICY "Teams: alta pendiente del manager" ON public.teams
  FOR INSERT TO authenticated
  WITH CHECK (
    manager_id = auth.uid()
    AND status = 'pending'
  );

-- ----------------------------------------------------------------------------------------
-- 5. contracts
-- ----------------------------------------------------------------------------------------
CREATE POLICY "Contracts: admins todo" ON public.contracts
  FOR ALL TO authenticated
  USING (public.is_gmx_editor_admin())
  WITH CHECK (public.is_gmx_editor_admin());

-- Solicitud de contrato del propio jugador (components/forms/alta-contrato-form.tsx)
CREATE POLICY "Contracts: jugador solicita" ON public.contracts
  FOR INSERT TO authenticated
  WITH CHECK (
    player_id = auth.uid()
    AND status = 'pending_manager'
  );

-- Jugador del contrato o manager del equipo. Que pueden cambiar lo decide contracts_guard.
CREATE POLICY "Contracts: jugador o manager actualizan" ON public.contracts
  FOR UPDATE TO authenticated
  USING (player_id = auth.uid() OR public.gmx_manages_team(team_id::text))
  WITH CHECK (player_id = auth.uid() OR public.gmx_manages_team(team_id::text));

-- Transiciones permitidas a jugador y manager (las que usa la web):
--   jugador: active -> pending_manager_release (pide la baja)
--            pending_manager_release -> active (cancela su peticion)
--            pending_player_release -> completado | active (acepta o rechaza la baja del equipo)
--   manager: pending_manager -> active | rejected (aprueba o rechaza el contrato)
--            active -> pending_player_release (pide la baja)
--            pending_player_release -> active (cancela su peticion)
--            pending_manager_release -> completado | active (acepta o rechaza la baja del jugador)
-- Solo pueden cambiar status, start_date (al aprobar) y conclusion_date (al concluir).
CREATE OR REPLACE FUNCTION public.contracts_guard()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  movable text[] := ARRAY['status', 'start_date', 'conclusion_date'];
  old_s text;
  new_s text;
  as_player boolean;
  as_manager boolean;
  ok boolean := false;
BEGIN
  IF current_user NOT IN ('anon', 'authenticated') THEN
    RETURN NEW;
  END IF;

  IF public.is_gmx_editor_admin() THEN
    RETURN NEW;
  END IF;

  IF (to_jsonb(NEW) - movable) IS DISTINCT FROM (to_jsonb(OLD) - movable) THEN
    RAISE EXCEPTION 'Solo un administrador puede cambiar el jugador, el equipo, los roles o las fechas del contrato'
      USING ERRCODE = '42501';
  END IF;

  -- Estados antiguos en espanol que el codigo trata igual
  old_s := CASE OLD.status WHEN 'activo' THEN 'active' WHEN 'pendiente' THEN 'pending_manager' ELSE OLD.status END;
  new_s := NEW.status;

  as_player := OLD.player_id = auth.uid();
  as_manager := public.gmx_manages_team(OLD.team_id::text);

  IF NEW.status IS NOT DISTINCT FROM OLD.status THEN
    ok := true;
  ELSIF as_player AND (
       (old_s = 'active' AND new_s = 'pending_manager_release')
    OR (old_s = 'pending_manager_release' AND new_s = 'active')
    OR (old_s = 'pending_player_release' AND new_s IN ('completado', 'active'))
  ) THEN
    ok := true;
  ELSIF as_manager AND (
       (old_s = 'pending_manager' AND new_s IN ('active', 'rejected'))
    OR (old_s = 'active' AND new_s = 'pending_player_release')
    OR (old_s = 'pending_player_release' AND new_s = 'active')
    OR (old_s = 'pending_manager_release' AND new_s IN ('completado', 'active'))
  ) THEN
    ok := true;
  END IF;

  IF NOT ok THEN
    RAISE EXCEPTION 'Cambio de estado de contrato no permitido: % -> %', OLD.status, NEW.status
      USING ERRCODE = '42501';
  END IF;

  IF NEW.start_date IS DISTINCT FROM OLD.start_date
     AND NOT (as_manager AND old_s = 'pending_manager' AND new_s = 'active') THEN
    RAISE EXCEPTION 'La fecha de inicio solo cambia cuando el manager aprueba el contrato'
      USING ERRCODE = '42501';
  END IF;

  IF NEW.conclusion_date IS DISTINCT FROM OLD.conclusion_date
     AND NOT (new_s = 'completado' AND NEW.status IS DISTINCT FROM OLD.status) THEN
    RAISE EXCEPTION 'La fecha de conclusion solo cambia al concluir el contrato'
      USING ERRCODE = '42501';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS contracts_guard ON public.contracts;
CREATE TRIGGER contracts_guard
  BEFORE UPDATE ON public.contracts
  FOR EACH ROW EXECUTE FUNCTION public.contracts_guard();

-- ----------------------------------------------------------------------------------------
-- 6. players: escritura solo administradores
-- ----------------------------------------------------------------------------------------
CREATE POLICY "Players: admins todo" ON public.players
  FOR ALL TO authenticated
  USING (public.is_gmx_editor_admin())
  WITH CHECK (public.is_gmx_editor_admin());

-- ----------------------------------------------------------------------------------------
-- 7. profiles: player_status (amplia el trigger de supabase_profiles_lockdown.sql)
-- ----------------------------------------------------------------------------------------
-- Igual que antes para role, is_featured y can_edit_profile. Ademas, si un usuario que no
-- es administrador cambia player_status o is_player en su perfil:
--   - un jugador 'banned' o 'inactive' no puede cambiarlos (solo un administrador);
--   - player_status puede quedar en 'pending' (alta-jugador-form.tsx);
--   - o en 'active' si existe una validacion 'jugador' aprobada para el (user-profile.tsx
--     y alta-jugador-form.tsx sincronizan asi el perfil);
--   - al crear el perfil, 'none' o vacio (auth-context.tsx, auth/confirm);
--   - cambiar is_player sin tocar un player_status que no sea de aprobado ('none',
--     'rejected', 'pending') tambien se permite.
-- 'approved' nunca lo puede poner un usuario.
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
  player_fields_changed boolean;
  new_status text := new_row->>'player_status';
  old_status text;
  status_changed boolean;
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
    old_status := NULL;
    status_changed := COALESCE(new_status, 'none') <> 'none';
    player_fields_changed := status_changed;
  ELSE
    old_row := to_jsonb(OLD);
    admin_fields_changed :=
      (new_row->'is_featured') IS DISTINCT FROM (old_row->'is_featured')
      OR (new_row->'can_edit_profile') IS DISTINCT FROM (old_row->'can_edit_profile');
    role_changed := NEW.role IS DISTINCT FROM OLD.role;
    old_status := old_row->>'player_status';
    status_changed := new_status IS DISTINCT FROM old_status;
    player_fields_changed := status_changed
      OR (new_row->'is_player') IS DISTINCT FROM (old_row->'is_player');
  END IF;

  -- Destacar jugadores o habilitar la edicion del perfil: solo administradores editores
  IF admin_fields_changed AND NOT public.is_gmx_editor_admin() THEN
    RAISE EXCEPTION 'Solo un administrador puede cambiar is_featured o can_edit_profile'
      USING ERRCODE = '42501';
  END IF;

  -- Estado como jugador
  IF player_fields_changed AND NOT public.is_gmx_editor_admin() THEN
    IF old_status IN ('banned', 'inactive') THEN
      RAISE EXCEPTION 'Solo un administrador puede reactivar a un jugador suspendido o inactivo'
        USING ERRCODE = '42501';
    END IF;

    IF NOT (
         new_status = 'pending'
      OR (new_status = 'active' AND NEW.id = auth.uid()
          AND public.gmx_has_approved_player_validation(NEW.id))
      OR (NOT status_changed AND COALESCE(new_status, 'none') IN ('none', 'pending', 'rejected'))
    ) THEN
      RAISE EXCEPTION 'No se puede cambiar el estado de jugador a % sin aprobacion de un administrador',
        COALESCE(new_status, 'null')
        USING ERRCODE = '42501';
    END IF;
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

COMMIT;

-- ----------------------------------------------------------------------------------------
-- Comprobacion (opcional, ejecutar aparte): deben aparecer solo las politicas de lectura y
-- las de este archivo.
--
--   SELECT tablename, policyname, cmd, roles FROM pg_policies
--   WHERE schemaname = 'public'
--     AND tablename IN ('validations', 'teams', 'contracts', 'players')
--   ORDER BY tablename, cmd, policyname;
--
-- Perfiles que hoy dicen 'active' sin una validacion aprobada (revisarlos a mano: pudieron
-- haberse aprobado solos con las politicas anteriores, o los aprobo un admin sin validacion):
--
--   SELECT id, name, nickname, player_status FROM public.profiles p
--   WHERE p.is_player AND p.player_status IN ('active', 'approved')
--     AND NOT public.gmx_has_approved_player_validation(p.id);
-- ----------------------------------------------------------------------------------------
