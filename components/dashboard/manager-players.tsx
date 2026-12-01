'use client'

import { useState, useEffect, useCallback } from 'react'
import { Users, Shield, Clock, Check, X, UserX, AlertCircle, ChevronDown, CheckCircle2, FileText, Calendar, ExternalLink } from 'lucide-react'
import { createClient } from '@/utils/supabase/client'
import { useAuth } from '@/lib/auth-context'
import { cn, formatRoleTitle, formatRolesList, getTeamSlug, getPlayerSlug } from '@/lib/utils'
import { GmxButton } from '@/components/gmx-button'
import { toast } from 'sonner'
import Link from 'next/link'
import { useLanguage } from '@/lib/language-context'
import { 
  approveContractWithSync, 
  rejectContractWithSync, 
  approveReleaseWithSync, 
  rejectReleaseWithSync 
} from '@/lib/contract-service'

interface ManagedTeam {
  id: string
  name: string
  tag?: string
  logo_url?: string
  status: string
  country?: string
}

interface ContractRequest {
  id: string
  player_id: string
  team_id: string
  roles: string[] | string
  status: string
  start_date: string | null
  end_date: string | null
  created_at: string
  team_gender_category?: string
  profiles?: {
    id: string
    name: string
    nickname?: string
    avatar_url?: string
    discord_handle?: string
    player_game_info?: any[]
  }
}

export function ManagerPlayers() {
  const { user } = useAuth()
  const supabase = createClient()
  const { t } = useLanguage()

  const [managedTeams, setManagedTeams] = useState<ManagedTeam[]>([])
  const [selectedTeamId, setSelectedTeamId] = useState<string>('')
  const [contracts, setContracts] = useState<ContractRequest[]>([])
  const [loading, setLoading] = useState(true)
  const [processingId, setProcessingId] = useState<string | null>(null)
  
  // Modal de confirmación para dar de baja a un jugador
  const [terminatingContract, setTerminatingContract] = useState<ContractRequest | null>(null)
  const [terminationJustification, setTerminationJustification] = useState('')
  const [submittingTermination, setSubmittingTermination] = useState(false)
  const [bajaValidationsMap, setBajaValidationsMap] = useState<Record<string, any>>({})

  // 1. Cargar equipos que administra el usuario
  useEffect(() => {
    async function loadManagedTeams() {
      if (!user) return
      setLoading(true)

      const { data: teamsData } = await supabase
        .from('teams')
        .select('*')
        .eq('manager_id', user.id)
        .order('created_at', { ascending: false })

      if (teamsData && teamsData.length > 0) {
        setManagedTeams(teamsData)
        setSelectedTeamId(teamsData[0].id)
      } else {
        setManagedTeams([])
      }
      setLoading(false)
    }

    loadManagedTeams()
  }, [user])

  // 2. Cargar contratos para el equipo seleccionado y logs de bajas
  const loadTeamContracts = useCallback(async () => {
    if (!selectedTeamId) return

    const { data: contractsData } = await supabase
      .from('contracts')
      .select(`
        *,
        profiles (id, name, nickname, avatar_url, discord_handle, player_game_info(*))
      `)
      .eq('team_id', selectedTeamId)
      .order('created_at', { ascending: false })

    if (contractsData) {
      setContracts(contractsData as ContractRequest[])
    }

    const { data: bajaValidations } = await supabase
      .from('validations')
      .select('*')
      .eq('type', 'baja_contrato')

    if (bajaValidations) {
      const adminIds: string[] = []
      bajaValidations.forEach((v: any) => {
        if (v.details?.admin_id) adminIds.push(v.details.admin_id)
      })

      const adminNickMap: Record<string, string> = {}
      if (adminIds.length > 0) {
        const { data: adminProfiles } = await supabase
          .from('profiles')
          .select('id, nickname, name')
          .in('id', adminIds)
        if (adminProfiles) {
          adminProfiles.forEach((p: any) => {
            adminNickMap[p.id] = p.nickname || p.name
          })
        }
      }

      const map: Record<string, any> = {}
      bajaValidations.forEach((v: any) => {
        if (v.details?.contract_id) {
          const adminId = v.details.admin_id
          const resolvedNick = (adminId && adminNickMap[adminId]) || v.details.admin_nickname || v.details.admin_name || v.submitted_by
          map[v.details.contract_id] = {
            ...v,
            details: {
              ...v.details,
              admin_name: resolvedNick,
              admin_nickname: resolvedNick
            }
          }
        }
      })
      setBajaValidationsMap(map)
    }
  }, [selectedTeamId, supabase])

  useEffect(() => {
    loadTeamContracts()
  }, [loadTeamContracts])

  // 2b. Suscripción en tiempo real a contratos y validaciones para que cualquier cambio se refleje al instante
  useEffect(() => {
    if (!selectedTeamId) return

    const channel = supabase
      .channel(`manager-contracts-sync-${selectedTeamId}`)
      .on(
        'postgres_changes',
        {
          event: '*',
          schema: 'public',
          table: 'contracts',
          filter: `team_id=eq.${selectedTeamId}`
        },
        () => {
          loadTeamContracts()
        }
      )
      .on(
        'postgres_changes',
        {
          event: '*',
          schema: 'public',
          table: 'validations'
        },
        () => {
          loadTeamContracts()
        }
      )
      .subscribe()

    return () => {
      supabase.removeChannel(channel)
    }
  }, [selectedTeamId, loadTeamContracts, supabase])

  // Acciones sobre contratos
  const handleApproveContract = async (contractId: string, playerName: string) => {
    setProcessingId(contractId)
    toast.loading('Validando y aprobando contrato...', { id: 'contract-action' })

    try {
      const contractToApprove = contracts.find(c => c.id === contractId)
      if (!contractToApprove) {
        toast.error('No se encontró el contrato', { id: 'contract-action' })
        return
      }

      const playerId = contractToApprove.player_id

      // Check player's existing active contracts in database (excluyendo el actual)
      const { data: activePlayerContracts } = await supabase
        .from('contracts')
        .select('id, team_id, team_gender_category, status, teams(id, name)')
        .eq('player_id', playerId)
        .in('status', ['active', 'activo', 'pending_player_release', 'pending_manager_release'])

      // Detect player gender from validations
      let detectedGender: 'Masculino' | 'Femenino' = 'Masculino'
      // Solo el genero del jugador: sus solicitudes completas tienen datos privados
      const { data: genderRows } = await supabase.rpc('gmx_player_genders', { p_ids: [playerId] })
      const userValidations = (genderRows || []).map((row: { gender?: string | null }) => ({
        details: { gender: row?.gender } as Record<string, any>
      }))

      if (userValidations && userValidations.length > 0) {
        for (const v of userValidations) {
          const g = v.details?.gender || v.details?.genero || v.details?.['item_meta[783]'] || v.details?.item_meta?.[783]
          if (typeof g === 'string') {
            if (g.toLowerCase().includes('fem') || g.toLowerCase() === 'f') {
              detectedGender = 'Femenino'
              break
            }
          }
        }
      }

      const activeList = (activePlayerContracts || []).filter((c: any) => c.id !== contractId)

      // Current team category
      const targetTeam = managedTeams.find(t => t.id === contractToApprove.team_id) || managedTeams.find(t => t.id === selectedTeamId) || managedTeams[0]
      const isCurrentTeamFemale = contractToApprove.team_gender_category === 'female' || (targetTeam?.name || '').toLowerCase().includes('fem')
      const currentCategory = isCurrentTeamFemale ? 'Femenil' : 'Varonil / Mixto'

      if (detectedGender === 'Masculino') {
        if (activeList.length >= 1) {
          toast.error('Límite de contratos alcanzado', {
            id: 'contract-action',
            description: `El jugador ${playerName} ya cuenta con 1 contrato activo. Los jugadores varoniles solo pueden tener 1 contrato activo en división Varonil/Mixto.`
          })
          return
        }

        if (currentCategory === 'Femenil') {
          toast.error('Restricción de división', {
            id: 'contract-action',
            description: `Los jugadores varoniles no pueden formar parte de la división Femenil.`
          })
          return
        }
      } else {
        // Femenino: max 2 (1 varonil/mixto + 1 femenil)
        if (activeList.length >= 2) {
          toast.error('Límite de contratos alcanzado', {
            id: 'contract-action',
            description: `La jugadora ${playerName} ya cuenta con 2 contratos activos (límite máximo permitido: 1 Varonil/Mixto y 1 Femenil).`
          })
          return
        }

        const hasSameCategory = activeList.some((c: any) => {
          const isFem = c.team_gender_category === 'female' || (c.teams?.name || '').toLowerCase().includes('fem')
          const cat = isFem ? 'Femenil' : 'Varonil / Mixto'
          return cat === currentCategory
        })

        if (hasSameCategory) {
          toast.error('Límite de división alcanzado', {
            id: 'contract-action',
            description: `La jugadora ${playerName} ya cuenta con un contrato activo en la división ${currentCategory}. Solo puede tener 1 activo en Varonil/Mixto y 1 en Femenil.`
          })
          return
        }
      }

      await approveContractWithSync(supabase, {
        contractId,
        playerId,
        teamId: contractToApprove.team_id || selectedTeamId,
        managerUser: user,
        playerName,
        teamName: targetTeam?.name
      })

      toast.success('¡Contrato Aprobado!', {
        id: 'contract-action',
        description: `${playerName} ahora forma parte oficial del roster de tu equipo.`
      })
      setContracts(prev => prev.map(c => c.id === contractId ? { ...c, status: 'active', start_date: new Date().toISOString() } : c))
    } catch (err: any) {
      console.error('Error al aprobar contrato:', err)
      toast.error('Error al procesar la aprobación: ' + (err?.message || 'Error inesperado'), { id: 'contract-action' })
    } finally {
      setProcessingId(null)
    }
  }

  const handleRejectContract = async (contractId: string, playerName: string) => {
    setProcessingId(contractId)
    toast.loading('Rechazando solicitud...', { id: 'contract-action' })

    try {
      const contractToReject = contracts.find(c => c.id === contractId)
      await rejectContractWithSync(supabase, {
        contractId,
        playerId: contractToReject?.player_id,
        teamId: contractToReject?.team_id || selectedTeamId,
        managerUser: user,
        reason: 'Rechazado por el manager del equipo'
      })

      toast.success('Solicitud Rechazada', {
        id: 'contract-action',
        description: `Se rechazó la solicitud de contrato de ${playerName}.`
      })
      setContracts(prev => prev.map(c => c.id === contractId ? { ...c, status: 'rejected' } : c))
    } catch (err: any) {
      console.error('Error al rechazar contrato:', err)
      toast.error('Error al procesar el rechazo: ' + (err?.message || 'Error inesperado'), { id: 'contract-action' })
    } finally {
      setProcessingId(null)
    }
  }

  const handleTerminateContract = async () => {
    if (!terminatingContract) return
    const contractId = terminatingContract.id
    const playerName = terminatingContract.profiles?.name || 'el jugador'
    const teamName = currentTeam?.name || 'el equipo'
    const trimmed = terminationJustification.trim()

    setSubmittingTermination(true)
    toast.loading('Enviando solicitud de baja...', { id: 'contract-term' })

    try {
      const { error } = await supabase
        .from('contracts')
        .update({
          status: 'pending_player_release'
        })
        .eq('id', contractId)

      if (error) throw error

      if (trimmed) {
        const senderNick = user?.nickname || user?.name || user?.email || 'Manager'
        await supabase
          .from('validations')
          .insert({
            type: 'baja_contrato',
            target_name: `Solicitud de Baja: ${playerName} (${teamName})`,
            submitted_by: senderNick,
            status: 'pending',
            details: {
              contract_id: contractId,
              player_id: terminatingContract.player_id,
              player_name: playerName,
              team_id: terminatingContract.team_id,
              team_name: teamName,
              justification: trimmed,
              manager_id: user?.id,
              manager_name: senderNick,
              request_date: new Date().toISOString()
            }
          })
      }

      toast.success('Solicitud de Baja Enviada', {
        id: 'contract-term',
        description: `Se envió la solicitud a ${playerName}. El contrato no finalizará hasta que el jugador la acepte.`
      })

      setContracts(prev => prev.map(c => c.id === contractId ? { ...c, status: 'pending_player_release' } : c))
      setTerminatingContract(null)
      setTerminationJustification('')
    } catch (err: any) {
      console.error('Error al solicitar baja:', err)
      toast.error('Error al solicitar baja: ' + (err?.message || 'Error inesperado'), { id: 'contract-term' })
    } finally {
      setSubmittingTermination(false)
    }
  }

  // Cancelar la solicitud de baja enviada por el manager
  const handleCancelReleaseRequest = async (contractId: string, playerName: string) => {
    setProcessingId(contractId)
    toast.loading('Cancelando solicitud de baja...', { id: 'contract-action' })
    try {
      const { error } = await supabase
        .from('contracts')
        .update({ status: 'active' })
        .eq('id', contractId)

      if (!error) {
        toast.success('Solicitud Cancelada', {
          id: 'contract-action',
          description: `La solicitud de baja para ${playerName} fue cancelada. El contrato continúa activo.`
        })
        setContracts(prev => prev.map(c => c.id === contractId ? { ...c, status: 'active' } : c))
      } else {
        toast.error('Error al cancelar solicitud: ' + error.message, { id: 'contract-action' })
      }
    } catch (err: any) {
      toast.error('Error al procesar cancelación: ' + (err?.message || 'Error inesperado'), { id: 'contract-action' })
    } finally {
      setProcessingId(null)
    }
  }

  // Manager acepta la solicitud de baja pedida por el jugador
  const handleApprovePlayerRelease = async (contractId: string, playerName: string) => {
    setProcessingId(contractId)
    toast.loading('Aceptando baja del jugador...', { id: 'contract-action' })
    try {
      await approveReleaseWithSync(supabase, {
        contractId,
        managerUser: user
      })

      toast.success('Baja Aceptada', {
        id: 'contract-action',
        description: `Se aceptó la baja de ${playerName}. El contrato finalizó y el jugador es ahora agente libre.`
      })
      setContracts(prev => prev.map(c => c.id === contractId ? { ...c, status: 'completado', conclusion_date: new Date().toISOString() } : c))
    } catch (err: any) {
      toast.error('Error al procesar: ' + (err?.message || 'Error inesperado'), { id: 'contract-action' })
    } finally {
      setProcessingId(null)
    }
  }

  // Manager rechaza la solicitud de baja pedida por el jugador
  const handleRejectPlayerRelease = async (contractId: string, playerName: string) => {
    setProcessingId(contractId)
    toast.loading('Rechazando baja...', { id: 'contract-action' })
    try {
      await rejectReleaseWithSync(supabase, {
        contractId,
        managerUser: user,
        reason: 'Rechazado por el manager del equipo'
      })

      toast.success('Solicitud Rechazada', {
        id: 'contract-action',
        description: `Se rechazó la solicitud de baja de ${playerName}. El contrato se mantiene activo.`
      })
      setContracts(prev => prev.map(c => c.id === contractId ? { ...c, status: 'active' } : c))
    } catch (err: any) {
      toast.error('Error al procesar rechazo: ' + (err?.message || 'Error inesperado'), { id: 'contract-action' })
    } finally {
      setProcessingId(null)
    }
  }

  if (loading) {
    return <div className="p-8 text-center text-muted-foreground animate-pulse">{t.managerPlayers.loading}</div>
  }

  if (managedTeams.length === 0) {
    return (
      <div className="rounded-xl border border-border bg-surface p-12 text-center shadow-xl">
        <Shield className="mx-auto h-16 w-16 text-muted-foreground mb-4 opacity-40" />
        <h2 className="font-display text-2xl font-700 uppercase tracking-tight text-white mb-2">
          {t.managerPlayers.noPlayers}
        </h2>
        <p className="text-muted-foreground max-w-md mx-auto mb-6 text-sm">
          {t.managerPlayers.noPlayersDesc}
        </p>
        <GmxButton href="/registro/alta-de-equipo" className="px-6 py-2">
          {t.managerPlayers.registerTeam}
        </GmxButton>
      </div>
    )
  }

  const currentTeam = managedTeams.find(t => t.id === selectedTeamId) || managedTeams[0]
  const pendingRequests = contracts.filter(c => c.status === 'pending_manager' || c.status === 'pending' || c.status === 'pendiente')
  const pendingPlayerReleases = contracts.filter(c => c.status === 'pending_manager_release')
  const activeRoster = contracts.filter(c => c.status === 'active' || c.status === 'activo' || c.status === 'pending_player_release' || c.status === 'pending_manager_release')
  const pastContracts = contracts.filter(c => c.status === 'rejected' || c.status === 'completado' || c.status === 'cancelado')

  return (
    <div className="space-y-8 animate-in fade-in slide-in-from-bottom-4 duration-500">
      
      {/* 1. Selector de Equipo y Banner */}
      <div className="rounded-xl border border-border bg-surface p-6 sm:p-8 shadow-xl">
        <div className="flex flex-col md:flex-row md:items-center justify-between gap-6 border-b border-border pb-6">
          <div className="flex items-center gap-4">
            <img 
              src={currentTeam.logo_url || '/placeholder-logo.png'} 
              alt={currentTeam.name}
              onError={(e) => { (e.currentTarget as HTMLImageElement).src = '/placeholder-logo.png' }}
              className="w-16 h-16 sm:w-20 sm:h-20 rounded-2xl object-cover border-2 border-primary/30 bg-background shadow-lg" 
            />
            <div>
              <div className="flex items-center gap-3">
                <h2 className="font-display text-2xl sm:text-3xl font-700 uppercase tracking-tight text-white">
                  {currentTeam.name}
                </h2>
                {currentTeam.tag && (
                  <span className="px-2.5 py-0.5 rounded bg-primary/10 text-primary border border-primary/20 text-xs font-700 uppercase tracking-wider">
                    {currentTeam.tag.toUpperCase()}
                  </span>
                )}
              </div>
              <p className="text-xs text-muted-foreground mt-1 flex items-center gap-2">
                <span>{t.managerPlayers.officialLeader}</span>
                <span>•</span>
                <span className={currentTeam.status === 'active' ? 'text-emerald-400 font-600' : 'text-amber-400 font-600'}>
                  {currentTeam.status === 'active' ? t.managerPlayers.activeTeamStatus : t.managerPlayers.reviewTeamStatus}
                </span>
                {currentTeam.country && (
                  <>
                    <span>•</span>
                    <span>{currentTeam.country}</span>
                  </>
                )}
              </p>
            </div>
          </div>

          <div className="flex flex-col sm:flex-row items-stretch sm:items-end gap-3 w-full md:w-auto">
            {/* Selector si tiene más de 1 equipo */}
            {managedTeams.length > 1 && (
              <div className="w-full sm:w-auto">
                <label className="text-xs font-600 uppercase tracking-widest text-muted-foreground block mb-1.5">
                  {t.managerPlayers.changeTeam}
                </label>
                <div className="relative">
                  <select
                    value={selectedTeamId}
                    onChange={e => setSelectedTeamId(e.target.value)}
                    className="w-full sm:w-56 rounded-lg border border-border bg-background px-4 py-2.5 text-sm text-white focus:border-primary focus:outline-none appearance-none font-600 cursor-pointer"
                  >
                    {managedTeams.map(t => (
                      <option key={t.id} value={t.id} className="bg-surface text-white">
                        {t.name}
                      </option>
                    ))}
                  </select>
                  <ChevronDown className="pointer-events-none absolute right-3 top-1/2 -translate-y-1/2 h-4 w-4 text-muted-foreground" />
                </div>
              </div>
            )}
            <Link
              href="/registro/alta-de-equipo"
              className="inline-flex items-center justify-center gap-1.5 px-4 py-2.5 rounded-lg bg-surface hover:bg-white/5 border border-border hover:border-primary/40 text-xs font-600 text-white uppercase tracking-wider transition-colors shrink-0 shadow-sm"
            >
              + {t.userProfile?.registerAnotherTeam || 'Registrar Otro Equipo'}
            </Link>
          </div>
        </div>

        {/* Métricas Rápidas del Equipo */}
        <div className="grid grid-cols-2 sm:grid-cols-4 gap-4 pt-6">
          <div className="rounded-lg bg-background border border-border p-4">
            <p className="text-xs font-600 uppercase tracking-wider text-muted-foreground">{t.managerPlayers.incomingRequests}</p>
            <p className="font-display text-2xl sm:text-3xl font-bold text-amber-400 mt-1">{pendingRequests.length}</p>
          </div>
          <div className="rounded-lg bg-background border border-border p-4">
            <p className="text-xs font-600 uppercase tracking-wider text-muted-foreground">{t.managerPlayers.releaseRequests}</p>
            <p className="font-display text-2xl sm:text-3xl font-bold text-red-400 mt-1">
              {pendingPlayerReleases.length}
            </p>
          </div>
          <div className="rounded-lg bg-background border border-border p-4">
            <p className="text-xs font-600 uppercase tracking-wider text-muted-foreground">{t.managerPlayers.rosterPlayers}</p>
            <p className="font-display text-2xl sm:text-3xl font-bold text-emerald-400 mt-1">{activeRoster.length}</p>
          </div>
          <div className="col-span-2 sm:col-span-1 rounded-lg bg-background border border-border p-4 flex items-center justify-between">
            <div>
              <p className="text-xs font-600 uppercase tracking-wider text-muted-foreground">{t.managerPlayers.teamProfile}</p>
              <Link href={`/equipos/${getTeamSlug(currentTeam)}`} className="text-xs font-700 text-primary hover:underline uppercase mt-1 inline-flex items-center gap-1">
                {t.managerPlayers.viewPage} <ExternalLink className="w-3 h-3" />
              </Link>
            </div>
          </div>
        </div>
      </div>

      {/* 2. Solicitudes de Baja por Jugadores */}
      {pendingPlayerReleases.length > 0 && (
        <div className="rounded-xl border border-red-500/40 bg-surface p-6 sm:p-8 shadow-xl animate-in fade-in">
          <div className="flex items-center justify-between mb-4">
            <h3 className="font-display text-2xl font-700 uppercase tracking-tight text-white flex items-center gap-2">
              <UserX className="h-6 w-6 text-red-400" />
              {t.managerPlayers.playerReleaseTitle} ({pendingPlayerReleases.length})
            </h3>
            <span className="px-3 py-1 rounded-full text-xs font-700 uppercase tracking-wider bg-red-500/10 text-red-400 border border-red-500/20 animate-pulse">
              {t.managerPlayers.releaseRequestedBadge}
            </span>
          </div>

          <p className="text-xs text-muted-foreground mb-6">
            {t.managerPlayers.playerReleaseNotice}
          </p>

          <div className="grid gap-4 sm:grid-cols-2">
            {pendingPlayerReleases.map(contract => {
              const playerName = contract.profiles?.name || 'Jugador'
              const playerNickname = contract.profiles?.nickname
              const playerAvatar = contract.profiles?.avatar_url || 'https://i0.wp.com/gmxgaming.com/wp-content/plugins/ultimate-member/assets/img/default_avatar.jpg'
              const isProcessing = processingId === contract.id

              return (
                <div 
                  key={contract.id} 
                  className="rounded-xl bg-background border border-red-500/30 p-5 flex flex-col justify-between space-y-4 hover:border-red-500/60 transition-colors shadow-lg"
                >
                  <div className="flex items-start gap-4">
                    <img 
                      src={playerAvatar} 
                      alt={playerName}
                      className="w-14 h-14 rounded-xl object-cover border border-border bg-surface shrink-0" 
                    />
                    <div className="min-w-0 flex-1">
                      <div className="flex items-center gap-2">
                        <h4 className="font-display font-700 text-white truncate text-base">{playerName}</h4>
                        {playerNickname && (
                          <span className="text-xs text-primary font-600">({playerNickname})</span>
                        )}
                      </div>

                      {contract.profiles?.discord_handle && (
                        <p className="text-xs text-muted-foreground mt-0.5">
                          Discord: <span className="text-white font-500">@{contract.profiles.discord_handle}</span>
                        </p>
                      )}

                      <div className="flex flex-wrap gap-1 mt-2">
                        {Array.isArray(contract.roles) ? (
                          contract.roles.map((r: string, idx: number) => (
                            <span key={idx} className="px-2 py-0.5 rounded bg-primary/10 text-primary border border-primary/20 text-[11px] font-600">
                              {formatRoleTitle(r)}
                            </span>
                          ))
                        ) : (
                          <span className="px-2 py-0.5 rounded bg-primary/10 text-primary border border-primary/20 text-[11px] font-600">
                            {formatRoleTitle(contract.roles || 'Jugador')}
                          </span>
                        )}
                      </div>
                    </div>
                  </div>

                  <div className="pt-3 border-t border-border flex items-center justify-between gap-3 text-xs">
                    <span className="text-red-400 font-500">
                      {t.managerPlayers.playerRequestsRelease}
                    </span>

                    <div className="flex items-center gap-2">
                      <button
                        onClick={() => handleRejectPlayerRelease(contract.id, playerName)}
                        disabled={isProcessing}
                        className="px-3 py-1.5 rounded bg-surface hover:bg-white/10 text-muted-foreground hover:text-white border border-border font-600 uppercase text-[11px] tracking-wider transition-colors disabled:opacity-50"
                      >
                        {t.managerPlayers.reject}
                      </button>
                      <button
                        onClick={() => handleApprovePlayerRelease(contract.id, playerName)}
                        disabled={isProcessing}
                        className="px-4 py-1.5 rounded bg-red-500/20 hover:bg-red-600 hover:text-white text-red-300 border border-red-500/30 font-600 uppercase text-[11px] tracking-wider transition-colors flex items-center gap-1 disabled:opacity-50"
                      >
                        <UserX className="w-3.5 h-3.5" />
                        {t.managerPlayers.acceptRelease}
                      </button>
                    </div>
                  </div>
                </div>
              )
            })}
          </div>
        </div>
      )}

      {/* 3. Solicitudes de Contrato Pendientes */}
      <div className="rounded-xl border border-amber-500/30 bg-surface p-6 sm:p-8 shadow-xl">
        <div className="flex items-center justify-between mb-6">
          <h3 className="font-display text-2xl font-700 uppercase tracking-tight text-white flex items-center gap-2">
            <Clock className="h-6 w-6 text-amber-400" />
            {t.managerPlayers.pendingContractTitle} ({pendingRequests.length})
          </h3>
          {pendingRequests.length > 0 && (
            <span className="px-3 py-1 rounded-full text-xs font-700 uppercase tracking-wider bg-amber-500/10 text-amber-400 border border-amber-500/20">
              {t.managerPlayers.actionRequired}
            </span>
          )}
        </div>

        {pendingRequests.length === 0 ? (
          <div className="rounded-xl border border-dashed border-border bg-background/50 p-8 text-center text-muted-foreground">
            <p>{t.managerPlayers.noPendingRequests.replace('{team}', currentTeam.name)}</p>
          </div>
        ) : (
          <div className="grid gap-4 sm:grid-cols-2">
            {pendingRequests.map(contract => {
              const playerName = contract.profiles?.name || 'Jugador'
              const playerNickname = contract.profiles?.nickname
              const playerAvatar = contract.profiles?.avatar_url || 'https://i0.wp.com/gmxgaming.com/wp-content/plugins/ultimate-member/assets/img/default_avatar.jpg'
              const isProcessing = processingId === contract.id

              return (
                <div 
                  key={contract.id} 
                  className="rounded-xl bg-background border border-amber-500/30 p-5 flex flex-col justify-between space-y-4 hover:border-amber-500/60 transition-colors shadow-lg"
                >
                  <div className="flex items-start gap-4">
                    <img 
                      src={playerAvatar} 
                      alt={playerName}
                      className="w-14 h-14 rounded-xl object-cover border border-border bg-surface shrink-0" 
                    />
                    <div className="min-w-0 flex-1">
                      <div className="flex items-center gap-2">
                        <h4 className="font-display font-700 text-white truncate text-base">{playerName}</h4>
                        {playerNickname && (
                          <span className="text-xs text-primary font-600">({playerNickname})</span>
                        )}
                      </div>

                      {contract.profiles?.discord_handle && (
                        <p className="text-xs text-muted-foreground mt-0.5">
                          Discord: <span className="text-white font-500">@{contract.profiles.discord_handle}</span>
                        </p>
                      )}

                      <div className="flex flex-wrap gap-1 mt-2">
                        {Array.isArray(contract.roles) ? (
                          contract.roles.map((r: string, idx: number) => (
                            <span key={idx} className="px-2 py-0.5 rounded bg-primary/10 text-primary border border-primary/20 text-[11px] font-600">
                              {formatRoleTitle(r)}
                            </span>
                          ))
                        ) : (
                          <span className="px-2 py-0.5 rounded bg-primary/10 text-primary border border-primary/20 text-[11px] font-600">
                            {formatRoleTitle(contract.roles || 'Jugador')}
                          </span>
                        )}
                      </div>
                    </div>
                  </div>

                  <div className="pt-3 border-t border-border flex items-center justify-between gap-3 text-xs">
                    <span className="text-muted-foreground">
                      {t.altaContrato.contractEnd}: <strong className="text-white">{contract.end_date ? new Date(contract.end_date).toLocaleDateString() : 'Indefinido'}</strong>
                    </span>

                    <div className="flex items-center gap-2">
                      <button
                        onClick={() => handleRejectContract(contract.id, playerName)}
                        disabled={isProcessing}
                        className="px-3 py-1.5 rounded bg-red-500/10 hover:bg-red-500 hover:text-white text-red-400 border border-red-500/20 font-600 uppercase text-[11px] tracking-wider transition-colors disabled:opacity-50"
                      >
                        {t.managerPlayers.reject}
                      </button>
                      <button
                        onClick={() => handleApproveContract(contract.id, playerName)}
                        disabled={isProcessing}
                        className="px-4 py-1.5 rounded bg-emerald-500/20 hover:bg-emerald-500 hover:text-white text-emerald-400 border border-emerald-500/30 font-600 uppercase text-[11px] tracking-wider transition-colors flex items-center gap-1 disabled:opacity-50"
                      >
                        <Check className="w-3.5 h-3.5" />
                        {t.managerPlayers.approve}
                      </button>
                    </div>
                  </div>
                </div>
              )
            })}
          </div>
        )}
      </div>

      {/* 4. Roster de Jugadores Activos */}
      <div className="rounded-xl border border-border bg-surface p-6 sm:p-8 shadow-xl">
        <h3 className="font-display text-2xl font-700 uppercase tracking-tight text-white mb-6 flex items-center gap-2">
          <Users className="h-6 w-6 text-primary" />
          {t.managerPlayers.activeRosterTitle} ({activeRoster.length})
        </h3>

        {activeRoster.length === 0 ? (
          <div className="rounded-xl border border-dashed border-border bg-background/50 p-8 text-center text-muted-foreground">
            <p>{t.managerPlayers.noActivePlayers}</p>
          </div>
        ) : (
          <div className="grid gap-4 sm:grid-cols-2 lg:grid-cols-3">
            {activeRoster.map(contract => {
              const playerName = contract.profiles?.name || 'Jugador'
              const playerNickname = contract.profiles?.nickname
              const playerAvatar = contract.profiles?.avatar_url || 'https://i0.wp.com/gmxgaming.com/wp-content/plugins/ultimate-member/assets/img/default_avatar.jpg'
              const isPendingPlayerRelease = contract.status === 'pending_player_release'
              const isPendingManagerRelease = contract.status === 'pending_manager_release'

              return (
                <div key={contract.id} className={cn(
                  "rounded-xl bg-background border p-5 flex flex-col justify-between transition-colors shadow-md",
                  isPendingPlayerRelease ? "border-amber-500/40" : isPendingManagerRelease ? "border-red-500/40" : "border-border hover:border-primary/50"
                )}>
                  <div>
                    {/* Status Notice if in release progress */}
                    {isPendingPlayerRelease && (
                      <div className="mb-3 px-2.5 py-1.5 rounded-lg bg-amber-500/10 border border-amber-500/20 text-[11px] text-amber-300 font-600 flex items-center gap-1.5">
                        <Clock className="w-3.5 h-3.5 text-amber-400 shrink-0" />
                        <span>{t.managerPlayers.statusPendingRelease}</span>
                      </div>
                    )}

                    {isPendingManagerRelease && (
                      <div className="mb-3 px-2.5 py-1.5 rounded-lg bg-red-500/10 border border-red-500/20 text-[11px] text-red-300 font-600 flex items-center gap-1.5">
                        <AlertCircle className="w-3.5 h-3.5 text-red-400 shrink-0" />
                        <span>{t.managerPlayers.playerRequestsRelease}</span>
                      </div>
                    )}

                    <div className="flex items-start gap-4 mb-4">
                      <img 
                        src={playerAvatar} 
                        alt={playerName}
                        className="w-14 h-14 rounded-xl object-cover border border-border bg-surface shrink-0" 
                      />
                      <div className="min-w-0 flex-1">
                        <h4 className="font-display font-700 text-white truncate text-base">{playerName}</h4>
                        {playerNickname && (
                          <p className="text-xs text-primary font-600 font-display">IGN: {playerNickname}</p>
                        )}
                        {contract.profiles?.discord_handle && (
                          <p className="text-xs text-muted-foreground">Discord: @{contract.profiles.discord_handle}</p>
                        )}
                      </div>
                    </div>

                    <div className="space-y-2 mb-4">
                      <div className="flex flex-wrap gap-1">
                        {Array.isArray(contract.roles) ? (
                          contract.roles.map((r: string, idx: number) => (
                            <span key={idx} className="px-2 py-0.5 rounded bg-primary/10 text-primary border border-primary/20 text-[11px] font-600">
                              {formatRoleTitle(r)}
                            </span>
                          ))
                        ) : (
                          <span className="px-2 py-0.5 rounded bg-primary/10 text-primary border border-primary/20 text-[11px] font-600">
                            {formatRoleTitle(contract.roles || 'Jugador')}
                          </span>
                        )}
                      </div>

                      <div className="text-xs text-muted-foreground pt-2 border-t border-border flex justify-between">
                        <span>{t.altaContrato.contractEnd}:</span>
                        <strong className="text-white">{contract.end_date ? new Date(contract.end_date).toLocaleDateString() : 'Indefinido'}</strong>
                      </div>
                    </div>
                  </div>

                  <div className="pt-2 border-t border-border flex justify-between items-center gap-2">
                    {contract.profiles && (
                      <Link 
                        href={`/jugadores/${getPlayerSlug(contract.profiles)}`}
                        className="text-xs font-600 text-primary hover:underline uppercase tracking-wider"
                      >
                        {t.userProfile.myProfile}
                      </Link>
                    )}

                    {isPendingPlayerRelease ? (
                      <button
                        onClick={() => handleCancelReleaseRequest(contract.id, playerName)}
                        disabled={processingId === contract.id}
                        className="px-2.5 py-1.5 rounded bg-amber-500/10 hover:bg-amber-500 hover:text-black text-amber-300 border border-amber-500/20 font-600 uppercase text-[10px] tracking-wider transition-colors flex items-center gap-1 ml-auto"
                      >
                        <X className="w-3 h-3" />
                        {t.managerPlayers.cancel}
                      </button>
                    ) : isPendingManagerRelease ? (
                      <div className="flex items-center gap-1.5 ml-auto">
                        <button
                          onClick={() => handleRejectPlayerRelease(contract.id, playerName)}
                          disabled={processingId === contract.id}
                          className="px-2.5 py-1 rounded bg-surface hover:bg-white/10 text-muted-foreground hover:text-white border border-border font-600 uppercase text-[10px] tracking-wider transition-colors"
                        >
                          {t.managerPlayers.reject}
                        </button>
                        <button
                          onClick={() => handleApprovePlayerRelease(contract.id, playerName)}
                          disabled={processingId === contract.id}
                          className="px-2.5 py-1 rounded bg-red-500/20 hover:bg-red-600 hover:text-white text-red-300 border border-red-500/30 font-600 uppercase text-[10px] tracking-wider transition-colors"
                        >
                          {t.managerPlayers.acceptRelease}
                        </button>
                      </div>
                    ) : (
                      <button
                        onClick={() => setTerminatingContract(contract)}
                        className="px-3 py-1.5 rounded bg-red-500/10 hover:bg-red-500 hover:text-white text-red-400 border border-red-500/20 font-600 uppercase text-[10px] tracking-wider transition-colors flex items-center gap-1 ml-auto"
                      >
                        <UserX className="w-3 h-3" />
                        {t.managerPlayers.giveRelease}
                      </button>
                    )}
                  </div>
                </div>
              )
            })}
          </div>
        )}
      </div>

      {/* 5. Historial de Contratos (Rechazados / Completados / Bajas) */}
      {pastContracts.length > 0 && (
        <div className="rounded-xl border border-border bg-surface p-6 sm:p-8 shadow-xl">
          <h3 className="font-display text-xl font-700 uppercase tracking-tight text-muted-foreground mb-4">
            {t.managerPlayers.pastContractsTitle} ({pastContracts.length})
          </h3>
          <div className="divide-y divide-border rounded-lg border border-border bg-background">
            {pastContracts.map(c => {
              const bajaLog = bajaValidationsMap[c.id]
              return (
                <div key={c.id} className="p-4 space-y-2 text-xs">
                  <div className="flex items-center justify-between gap-4">
                    <div className="flex items-center gap-3">
                      <img 
                        src={c.profiles?.avatar_url || 'https://i0.wp.com/gmxgaming.com/wp-content/plugins/ultimate-member/assets/img/default_avatar.jpg'} 
                        alt={c.profiles?.name}
                        className="w-8 h-8 rounded-lg object-cover grayscale opacity-70" 
                      />
                      <div>
                        <span className="font-600 text-white">{c.profiles?.name}</span>
                        <span className="text-muted-foreground ml-2">({formatRolesList(c.roles)})</span>
                      </div>
                    </div>
                    <div className="flex items-center gap-4">
                      <span className={cn(
                        "px-2 py-0.5 rounded font-600 uppercase tracking-wider text-[10px]",
                        c.status === 'rejected' ? 'bg-red-500/10 text-red-400' : 'bg-white/5 text-muted-foreground'
                      )}>
                        {c.status === 'rejected' ? t.managerPlayers.statusRejected : t.managerPlayers.statusCompleted}
                      </span>
                    </div>
                  </div>

                  {bajaLog?.details?.justification && (
                    <div className="rounded bg-amber-500/10 border border-amber-500/20 p-2.5 text-xs text-amber-200">
                      <div className="flex items-center justify-between font-semibold text-[11px] uppercase tracking-wider text-amber-400 mb-1">
                        <span>Motivo de Baja Administrativa</span>
                        {(bajaLog.details.admin_nickname || bajaLog.details.admin_name || bajaLog.submitted_by) && (
                          <span>Por: {bajaLog.details.admin_nickname || bajaLog.details.admin_name || bajaLog.submitted_by}</span>
                        )}
                      </div>
                      <p className="italic">"{bajaLog.details.justification}"</p>
                    </div>
                  )}
                </div>
              )
            })}
          </div>
        </div>
      )}

      {/* Modal para Solicitar Baja de Contrato */}
      {terminatingContract && (
        <div className="fixed inset-0 z-[100] flex items-center justify-center p-4">
          <div 
            className="absolute inset-0 bg-black/80 backdrop-blur-sm" 
            onClick={() => !submittingTermination && setTerminatingContract(null)} 
          />
          <div className="relative w-full max-w-lg rounded-xl border border-red-500/30 bg-surface p-6 sm:p-8 shadow-2xl animate-in zoom-in-95 duration-200">
            <div className="mx-auto flex h-14 w-14 items-center justify-center rounded-full bg-red-500/10 text-red-500 mb-4 border border-red-500/20">
              <UserX className="h-7 w-7" />
            </div>
            
            <h3 className="font-display text-xl font-700 uppercase tracking-tight text-white text-center mb-2">
              {t.managerPlayers.releaseModalTitle}
            </h3>
            
            <p className="text-sm text-muted-foreground text-center mb-4">
              {t.managerPlayers.releaseModalDesc.replace('{name}', terminatingContract.profiles?.name || 'Jugador')}
            </p>

            <div className="space-y-4 text-sm text-muted-foreground mb-6">
              <div>
                <label className="block text-xs font-semibold uppercase tracking-wider text-white mb-1.5">
                  {t.managerPlayers.justificationLabel}
                </label>
                <textarea
                  value={terminationJustification}
                  onChange={(e) => setTerminationJustification(e.target.value)}
                  placeholder={t.managerPlayers.justificationPlaceholder}
                  rows={3}
                  className="w-full rounded-lg border border-border bg-background p-3 text-sm text-white placeholder:text-muted-foreground/60 focus:border-red-500 focus:outline-none focus:ring-1 focus:ring-red-500 transition-colors"
                />
              </div>

              <div className="flex gap-3 justify-end pt-2">
                <button
                  type="button"
                  disabled={submittingTermination}
                  onClick={() => {
                    setTerminatingContract(null)
                    setTerminationJustification('')
                  }}
                  className="flex-1 py-2.5 rounded-md border border-border text-xs font-semibold uppercase tracking-wider text-muted-foreground hover:text-white hover:bg-white/5 transition-colors disabled:opacity-50"
                >
                  {t.managerPlayers.cancel}
                </button>
                <button
                  type="button"
                  disabled={submittingTermination}
                  onClick={handleTerminateContract}
                  className="flex-1 py-2.5 rounded-md bg-red-600 hover:bg-red-500 text-xs font-semibold uppercase tracking-wider text-white transition-colors disabled:opacity-50 disabled:cursor-not-allowed flex items-center justify-center gap-2"
                >
                  <UserX className="w-4 h-4" />
                  {submittingTermination ? t.managerPlayers.submittingTermination : t.managerPlayers.confirmTermination}
                </button>
              </div>
            </div>
          </div>
        </div>
      )}

    </div>
  )
}
