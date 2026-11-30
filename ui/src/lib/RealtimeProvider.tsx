import { createContext, useCallback, useContext, useEffect, useMemo, useRef, useState, type ReactNode } from 'react'
import { useQueryClient } from '@tanstack/react-query'
import { useNavigate } from 'react-router-dom'
import { useAccount } from 'wagmi'
import {
  TOAST_NOTIFICATION_KINDS,
  streamUrl,
  useApiBaseUrl,
  type NotificationKind,
  type SseEventName,
  type SseKeeperStatus,
  type SseNotification,
  type SseOrderCreated,
  type SseMeta,
} from './api'
import { notificationFromSse, patchApiOrder } from './orderFold'
import { notificationToast } from './toasts'
import { queryKeys, type QueryKey } from './queryKeys'
import type { ApiOrderDetail } from './api'

export type RealtimeStatus = 'connecting' | 'open' | 'reconnecting'

export interface RealtimeNotification {
  id: string
  orderId: string
  kind: NotificationKind
  title: string
  body: string
  at: string
  read: boolean
}

interface RealtimeState {
  status: RealtimeStatus
  lastEventId: number | null
  lastEventAt: number | null
  /** True while reconnecting or when no frame has arrived for ~60s. */
  isStale: boolean
  staleReason: 'reconnecting' | 'idle' | null
  /** Set briefly after a `resync` frame so the shell can show "Resynced". */
  resyncedAt: number | null
  /** Chain ids whose RC/escrow reported debt > 0 — orders are `delayed`, not failed. */
  delayedChains: number[]
  /** Latest keeper telemetry frame per chain (debt/reserves, read-only). */
  keeperStatuses: Record<number, SseKeeperStatus>
  notifications: RealtimeNotification[]
  unreadCount: number
  acknowledge: (id: string) => void
  clearNotifications: () => void
  /** Persistent preference for the new-notification cue; sound starts ON. */
  soundEnabled: boolean
  setSoundEnabled: (value: boolean) => void
}

const EMPTY_STATE: RealtimeState = {
  status: 'connecting',
  lastEventId: null,
  lastEventAt: null,
  isStale: true,
  staleReason: 'reconnecting',
  resyncedAt: null,
  delayedChains: [],
  keeperStatuses: {},
  notifications: [],
  unreadCount: 0,
  acknowledge: () => undefined,
  clearNotifications: () => undefined,
  soundEnabled: true,
  setSoundEnabled: () => undefined,
}

const RealtimeContext = createContext<RealtimeState>(EMPTY_STATE)

export function useRealtime(): RealtimeState {
  return useContext(RealtimeContext)
}

const EVENT_NAMES: SseEventName[] = [
  'hello',
  'order.created',
  'order.state',
  'lock.payment',
  'lock.asset',
  'callback.requested',
  'terminal.release',
  'terminal.refund',
  'order.settled',
  'order.refunded',
  'wallet.balance',
  'notification',
  'keeper.status',
  'resync',
  'heartbeat',
]

const ORDER_EVENTS = new Set<SseEventName>([
  'order.created',
  'order.state',
  'lock.payment',
  'lock.asset',
  'callback.requested',
  'terminal.release',
  'terminal.refund',
  'order.settled',
  'order.refunded',
])

const SOUND_KEY = 'handshake:notificationSound'
const NOTIFICATIONS_KEY = 'handshake:notifications'

function loadNotifications(): RealtimeNotification[] {
  if (typeof window === 'undefined') return []
  try {
    const raw = JSON.parse(window.localStorage.getItem(NOTIFICATIONS_KEY) ?? '[]')
    if (!Array.isArray(raw)) return []
    return raw.slice(-50).filter((item) => item && typeof item.id === 'string' && typeof item.title === 'string')
      .map((item) => ({ ...item, read: Boolean(item.read) }))
  } catch {
    return []
  }
}

type AudioContextCtor = typeof AudioContext

/** One lazily created context, shared by every cue; never created on the server. */
let sharedAudioContext: AudioContext | null = null
/** Browsers only allow audio after a gesture; the first gesture unlocks it. */
let userInteracted = false

/**
 * Short, quiet Web Audio cue for a genuinely new notification. Everything is
 * best-effort: if autoplay is blocked, audio is unavailable, or the context
 * fails for any reason, we simply stay silent and never touch the UI flow.
 */
function playNotificationCue(kind: NotificationKind): void {
  if (typeof window === 'undefined') return
  try {
    const AudioCtor: AudioContextCtor | undefined =
      window.AudioContext ??
      (window as typeof window & { webkitAudioContext?: AudioContextCtor }).webkitAudioContext
    if (!AudioCtor) return
    const activation = (navigator as Navigator & { userActivation?: { hasBeenActive?: boolean } }).userActivation
    const ctx = sharedAudioContext ?? (sharedAudioContext = new AudioCtor())
    // If the context is already running, autoplay is allowed. Otherwise require
    // a real gesture/unlock before trying to resume; never block on the promise.
    if (ctx.state !== 'running' && !userInteracted && !activation?.hasBeenActive) return

    const emit = () => {
      try {
        if (ctx.state !== 'running') return
        const now = ctx.currentTime
        const oscillator = ctx.createOscillator()
        const gain = ctx.createGain()
        oscillator.type = 'sine'
        // A gentle two-tone: settled rises, refunded sits lower, others neutral.
        const base = kind === 'settled' ? 660 : kind === 'refunded' ? 440 : 540
        oscillator.frequency.setValueAtTime(base, now)
        if (kind === 'settled') oscillator.frequency.setValueAtTime(base * 1.25, now + 0.07)
        gain.gain.setValueAtTime(0.0001, now)
        gain.gain.exponentialRampToValueAtTime(0.045, now + 0.018)
        gain.gain.exponentialRampToValueAtTime(0.0001, now + 0.16)
        oscillator.connect(gain)
        gain.connect(ctx.destination)
        oscillator.start(now)
        oscillator.stop(now + 0.18)
      } catch {
        // Audio must never break notification handling.
      }
    }

    if (ctx.state === 'running') emit()
    else void ctx.resume().then(emit).catch(() => undefined)
  } catch {
    // Audio must never break notification handling.
  }
}

/**
 * The one EventSource for the whole app. Named listeners patch the relevant
 * `['order', id]` cache entry immediately and schedule one debounced REST
 * revalidation per query key. No page opens its own stream.
 */
export function RealtimeProvider({ children }: { children: ReactNode }) {
  const queryClient = useQueryClient()
  const baseUrl = useApiBaseUrl()
  const { address } = useAccount()
  const navigate = useNavigate()
  const [status, setStatus] = useState<RealtimeStatus>('connecting')
  const [lastEventId, setLastEventId] = useState<number | null>(null)
  const [lastEventAt, setLastEventAt] = useState<number | null>(null)
  const [clock, setClock] = useState(() => Date.now())
  const [resyncedAt, setResyncedAt] = useState<number | null>(null)
  const [delayedChains, setDelayedChains] = useState<number[]>([])
  const [keeperStatuses, setKeeperStatuses] = useState<Record<number, SseKeeperStatus>>({})
  const [notifications, setNotifications] = useState<RealtimeNotification[]>(loadNotifications)
  const [reconnectKey, setReconnectKey] = useState(0)
  const [soundEnabled, setSoundEnabledState] = useState(() => {
    if (typeof window === 'undefined') return true
    try {
      return window.localStorage.getItem(SOUND_KEY) !== 'off'
    } catch {
      return true
    }
  })

  const seenIds = useRef(new Set<number>())
  const timers = useRef(new Map<string, ReturnType<typeof setTimeout>>())
  const lastMessageAt = useRef(Date.now())
  /** Outbox cursor from the latest hello/resync; only frames beyond it are new. */
  const baselineCursor = useRef<number | null>(null)
  const knownNotificationIds = useRef(new Set<string>())
  const soundedIds = useRef(new Set<string>())
  const acknowledgedIds = useRef(new Set<string>(notifications.filter((item) => item.read).map((item) => item.id)))
  const soundEnabledRef = useRef(soundEnabled)
  const navigateRef = useRef(navigate)
  const acknowledgeRef = useRef<(id: string) => void>(() => undefined)

  useEffect(() => {
    soundEnabledRef.current = soundEnabled
  }, [soundEnabled])

  useEffect(() => {
    navigateRef.current = navigate
  }, [navigate])

  // Unlock Web Audio on the first real gesture. No listener, no sound.
  useEffect(() => {
    if (typeof window === 'undefined') return
    const mark = () => { userInteracted = true }
    window.addEventListener('pointerdown', mark, { once: true, passive: true })
    window.addEventListener('keydown', mark, { once: true })
    return () => {
      window.removeEventListener('pointerdown', mark)
      window.removeEventListener('keydown', mark)
    }
  }, [])

  const setSoundEnabled = useCallback((value: boolean) => {
    setSoundEnabledState(value)
    soundEnabledRef.current = value
    if (typeof window === 'undefined') return
    try {
      window.localStorage.setItem(SOUND_KEY, value ? 'on' : 'off')
    } catch {
      // Storage may be unavailable (private mode); the in-memory toggle still works.
    }
  }, [])

  const scheduleInvalidate = useCallback((keys: QueryKey[]) => {
    for (const key of keys) {
      const id = JSON.stringify(key)
      const previous = timers.current.get(id)
      if (previous) clearTimeout(previous)
      timers.current.set(id, setTimeout(() => {
        void queryClient.invalidateQueries({ queryKey: key })
        timers.current.delete(id)
      }, 250))
    }
  }, [queryClient])

  useEffect(() => () => {
    for (const timer of timers.current.values()) clearTimeout(timer)
    timers.current.clear()
  }, [])

  // Drive the staleness check without adding a timer per consumer.
  useEffect(() => {
    const timer = window.setInterval(() => setClock(Date.now()), 5_000)
    return () => window.clearInterval(timer)
  }, [])

  // "Resynced" is a transient confirmation, not a permanent status.
  useEffect(() => {
    if (!resyncedAt) return
    const timer = window.setTimeout(() => setResyncedAt(null), 3_000)
    return () => window.clearTimeout(timer)
  }, [resyncedAt])

  useEffect(() => {
    const source = new EventSource(streamUrl(address, baseUrl))
    lastMessageAt.current = Date.now()
    setStatus('connecting')

    const accept = (incoming: number | undefined): boolean => {
      const id = Number(incoming) || 0
      if (id <= 0) return true // hello/heartbeat frames without a numeric cursor
      if (seenIds.current.has(id)) return false
      seenIds.current.add(id)
      if (seenIds.current.size > 2_000) {
        for (const value of Array.from(seenIds.current).slice(0, 500)) seenIds.current.delete(value)
      }
      return true
    }

    const onEvent = (name: SseEventName, data: Record<string, unknown>, eventId: string) => {
      const cursor = Number(eventId) || Number(data.eventId) || 0
      // Control frames share the current outbox cursor; they must never be
      // swallowed by the data-event dedupe set (resync may reuse hello's id).
      const control = name === 'hello' || name === 'heartbeat' || name === 'resync'
      if (!control && !accept(cursor)) return
      lastMessageAt.current = Date.now()
      if (cursor > 0) setLastEventId(cursor)
      setLastEventAt(Date.now())

      if (name === 'hello') {
        // The hello cursor is the outbox tip at connection time. Anything at or
        // below it is history (initial load or Last-Event-ID replay), not a new
        // notification — so it must never cue audio.
        baselineCursor.current = cursor
        setStatus('open')
        if (data.statusCounts && typeof data.statusCounts === 'object') {
          queryClient.setQueryData(queryKeys.statusCounts(), data.statusCounts)
        }
        return
      }
      if (name === 'heartbeat') {
        setStatus((current) => (current === 'connecting' ? 'open' : current))
        return
      }
      if (name === 'resync') {
        // A resync means the cursor expired / replay was skipped. Reset the
        // baseline so stale frames from the old cursor cannot look "new".
        baselineCursor.current = cursor
        void queryClient.invalidateQueries()
        setResyncedAt(Date.now())
        return
      }
      if (name === 'keeper.status') {
        const keeper = data as unknown as SseKeeperStatus
        const debt = BigInt(keeper.debtWei ?? '0')
        setDelayedChains((current) => {
          const filtered = current.filter((chainId) => chainId !== keeper.chainId)
          return debt > 0n ? [...filtered, keeper.chainId] : filtered
        })
        setKeeperStatuses((current) => ({ ...current, [keeper.chainId]: keeper }))
        queryClient.setQueryData(['health', 'keeper', keeper.chainId], keeper)
        scheduleInvalidate([queryKeys.health()])
        return
      }
      if (name === 'wallet.balance') {
        const wallet = typeof data.wallet === 'string' ? data.wallet : address
        scheduleInvalidate(wallet ? [queryKeys.walletBalances(wallet), queryKeys.walletTokens(wallet)] : [])
        return
      }
      if (name === 'notification') {
        const notification = data as unknown as SseNotification
        if (!notification.id || !TOAST_NOTIFICATION_KINDS.has(notification.kind)) return
        const item = notificationFromSse(notification)
        const alreadyKnown = knownNotificationIds.current.has(item.id)
        setNotifications((current) => {
          if (current.some((entry) => entry.id === item.id)) return current
          return [item, ...current].slice(0, 50)
        })
        knownNotificationIds.current.add(item.id)

        // Cue only for frames published after the connection's baseline,
        // seen for the first time, and not already acknowledged by the user.
        const baseline = baselineCursor.current
        const isNew = baseline !== null && cursor > baseline
        if (
          isNew &&
          !alreadyKnown &&
          !acknowledgedIds.current.has(item.id) &&
          !soundedIds.current.has(item.id) &&
          soundEnabledRef.current
        ) {
          soundedIds.current.add(item.id)
          playNotificationCue(notification.kind)
        }

        notificationToast({
          id: item.id,
          title: item.title,
          body: item.body,
          orderId: item.orderId,
          onNavigate: (to) => navigateRef.current(to),
          onView: (id) => acknowledgeRef.current(id),
        })
        scheduleInvalidate([queryKeys.notifications()])
        return
      }
      if (ORDER_EVENTS.has(name)) {
        const orderId = typeof data.orderId === 'string' ? data.orderId : null
        if (orderId) {
          queryClient.setQueryData<ApiOrderDetail>(queryKeys.order(orderId), (old) =>
            patchApiOrder(old, name, data as SseMeta & Record<string, unknown>),
          )
        }
        if (name === 'order.created') {
          const created = data as unknown as SseOrderCreated
          if (created.termsHash) {
            queryClient.setQueryData(['order-created', created.orderId], created)
          }
        }
        scheduleInvalidate([queryKeys.orders(), ...(orderId ? [queryKeys.order(orderId)] : [])])
      }
    }

    for (const name of EVENT_NAMES) {
      source.addEventListener(name, (event) => {
        const message = event as MessageEvent<string>
        try {
          onEvent(name, JSON.parse(message.data) as Record<string, unknown>, message.lastEventId)
        } catch {
          // Malformed frames are ignored; the resync/replay path repairs state.
        }
      })
    }
    source.onopen = () => {
      lastMessageAt.current = Date.now()
      setStatus('open')
    }
    source.onerror = () => setStatus('reconnecting')

    // The server heartbeats every 15s. If nothing arrives for 45s, force a
    // fresh connection; EventSource replays from Last-Event-ID on its own when
    // it reconnects, and the API sends `resync` if the cursor expired.
    const watchdog = window.setInterval(() => {
      if (Date.now() - lastMessageAt.current > 45_000) {
        source.close()
        setReconnectKey((key) => key + 1)
      }
    }, 10_000)

    return () => {
      window.clearInterval(watchdog)
      source.close()
    }
  }, [address, baseUrl, queryClient, reconnectKey, scheduleInvalidate])

  const acknowledge = useCallback((id: string) => {
    acknowledgedIds.current.add(id)
    setNotifications((current) => current.map((item) => (item.id === id ? { ...item, read: true } : item)))
  }, [])

  useEffect(() => {
    acknowledgeRef.current = acknowledge
  }, [acknowledge])

  const clearNotifications = useCallback(() => setNotifications([]), [])

  useEffect(() => {
    queryClient.setQueryData(queryKeys.notifications(), notifications)
    try {
      window.localStorage.setItem(NOTIFICATIONS_KEY, JSON.stringify(notifications.slice(-50)))
    } catch {
      // Storage can be disabled; in-memory notifications still work.
    }
  }, [notifications, queryClient])

  const reconnecting = status !== 'open'
  const idle = lastEventAt !== null && clock - lastEventAt > 60_000
  const isStale = reconnecting || idle
  const staleReason = reconnecting ? 'reconnecting' : idle ? 'idle' : null

  const value = useMemo<RealtimeState>(() => ({
    status,
    lastEventId,
    lastEventAt,
    isStale,
    staleReason,
    resyncedAt,
    delayedChains,
    keeperStatuses,
    notifications,
    unreadCount: notifications.filter((item) => !item.read).length,
    acknowledge,
    clearNotifications,
    soundEnabled,
    setSoundEnabled,
  }), [status, lastEventId, lastEventAt, isStale, staleReason, resyncedAt, delayedChains, keeperStatuses, notifications, acknowledge, clearNotifications, soundEnabled, setSoundEnabled])

  return <RealtimeContext.Provider value={value}>{children}</RealtimeContext.Provider>
}
