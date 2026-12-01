import { SupabaseClient } from '@supabase/supabase-js'

/**
 * Columnas de `profiles` que cualquiera puede leer (paginas publicas, buscador, overlay).
 * Usar esta lista en lugar de `select('*')`: los datos privados de abajo no se pueden leer
 * directamente de la tabla (supabase_datos_privados_2_despues_del_deploy.sql).
 */
export const PUBLIC_PROFILE_COLUMNS =
  'id, name, nickname, game_nickname, discord_handle, role, avatar_url, avatar, photo_url, cover_url, bio, country, gender, is_player, player_status, is_featured, edit_requested, can_edit_profile, closest_airport, social_ig, social_tiktok, social_yt, social_fb, social_twitch, social_kick, social_x, created_at' as const

/** Datos privados: solo los ve el propio usuario y los administradores (RPC gmx_profiles_private). */
export const PRIVATE_PROFILE_FIELDS = [
  'email',
  'phone',
  'birth_date',
  'passport_number',
  'passport_photo_url',
  'id_photo_url',
] as const

export type PrivateProfileFields = Partial<Record<(typeof PRIVATE_PROFILE_FIELDS)[number], string | null>>

/**
 * Datos privados de los perfiles indicados, por id. La base solo devuelve los del propio
 * usuario o, si quien llama es administrador, los de todos. Si la funcion no existe o falla,
 * devuelve un mapa vacio (la pantalla sigue funcionando sin esos datos).
 */
export async function fetchPrivateProfileFields(
  supabase: SupabaseClient,
  ids: (string | null | undefined)[]
): Promise<Record<string, PrivateProfileFields>> {
  const unique = Array.from(new Set(ids.filter((id): id is string => typeof id === 'string' && id.length > 0)))
  if (unique.length === 0) return {}

  const result: Record<string, PrivateProfileFields> = {}
  // Lotes moderados para no exceder el tamano de la peticion
  for (let i = 0; i < unique.length; i += 500) {
    const { data, error } = await supabase.rpc('gmx_profiles_private', { p_ids: unique.slice(i, i + 500) })
    if (error) {
      console.warn('No se pudieron cargar los datos privados de los perfiles:', error.message)
      return result
    }
    for (const row of (data || []) as { id: string; data: PrivateProfileFields | null }[]) {
      if (row?.id) result[row.id] = row.data || {}
    }
  }
  return result
}

/** Agrega los datos privados a cada perfil (sin pisar valores que ya traiga). */
export async function withPrivateProfileFields<T extends { id?: string | null }>(
  supabase: SupabaseClient,
  rows: T[]
): Promise<(T & PrivateProfileFields)[]> {
  const privateById = await fetchPrivateProfileFields(supabase, rows.map(r => r?.id))
  return rows.map(r => {
    const extra = (r?.id && privateById[r.id]) || {}
    return { ...extra, ...r } as T & PrivateProfileFields
  })
}
