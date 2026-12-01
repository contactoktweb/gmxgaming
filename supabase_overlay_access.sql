-- ========================================================================================
-- ACCESO AL OVERLAY DE TRANSMISION (overlay.gmxgaming.com)
-- ========================================================================================
-- Ejecutar una vez en el SQL Editor de Supabase (proyecto de produccion de GMX Gaming).
--
-- Que hace:
--   1. Tabla overlay_access: las cuentas que pueden entrar al panel del overlay.
--   2. Solo el Admin Principal da o quita el acceso (pestana "Roles y Permisos").
--   3. Cada usuario puede ver unicamente su propia fila.
--   4. overlay_has_access(uid): el overlay pregunta "si o no" por una cuenta, sin ver la lista.
--
-- No modifica ninguna tabla existente.

CREATE TABLE IF NOT EXISTS public.overlay_access (
  user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  granted_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.overlay_access ENABLE ROW LEVEL SECURITY;

-- Quien puede administrar el acceso: el Admin Principal (profiles.role).
CREATE OR REPLACE FUNCTION public.is_overlay_manager()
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

GRANT EXECUTE ON FUNCTION public.is_overlay_manager() TO authenticated;

DROP POLICY IF EXISTS "Overlay: ver acceso propio o admin" ON public.overlay_access;
CREATE POLICY "Overlay: ver acceso propio o admin" ON public.overlay_access
  FOR SELECT TO authenticated
  USING (user_id = auth.uid() OR public.is_overlay_manager());

DROP POLICY IF EXISTS "Overlay: admin da acceso" ON public.overlay_access;
CREATE POLICY "Overlay: admin da acceso" ON public.overlay_access
  FOR INSERT TO authenticated
  WITH CHECK (public.is_overlay_manager());

DROP POLICY IF EXISTS "Overlay: admin quita acceso" ON public.overlay_access;
CREATE POLICY "Overlay: admin quita acceso" ON public.overlay_access
  FOR DELETE TO authenticated
  USING (public.is_overlay_manager());

-- Consulta para el overlay: responde solo verdadero o falso para una cuenta.
CREATE OR REPLACE FUNCTION public.overlay_has_access(uid uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (SELECT 1 FROM public.overlay_access WHERE user_id = uid);
$$;

REVOKE ALL ON FUNCTION public.overlay_has_access(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.overlay_has_access(uuid) TO anon, authenticated;
