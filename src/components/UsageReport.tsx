import { useEffect, useMemo, useState } from 'react'
import { supabase } from '../lib/supabase'
import { friendlyError } from '../lib/errors'
import type { Profile } from '../lib/types'
import { addDays, formatDuration, mondayOf, pad, todayYmd, zonedToUtc } from '../lib/time'

const TZ = 'America/Campo_Grande'
const PAGE = 1000 // limite de linhas por consulta do Supabase

type Preset = 'week' | 'month' | '3months' | 'custom'

interface Row {
  user_id: string
  created_by: string | null
  starts_at: string
  ends_at: string
}
interface SpecRow extends Row {
  room_booking_id: string | null
}
interface RoomRow extends Row {
  id: string
}

interface Line {
  id: string
  name: string
  email: string
  active: boolean
  rooms: number
  specialists: number
  total: number
  byOther: number // agendadas por outra pessoa (ex.: recepção)
  minutes: number
}

type SortKey = 'name' | 'rooms' | 'specialists' | 'total' | 'byOther' | 'minutes'

function firstOfMonth(ymd: string, monthsBack = 0) {
  let [y, m] = ymd.split('-').map(Number)
  m -= monthsBack
  while (m < 1) {
    m += 12
    y -= 1
  }
  return `${y}-${pad(m)}-01`
}

function lastOfMonth(ymd: string) {
  const [y, m] = ymd.split('-').map(Number)
  const next = m === 12 ? `${y + 1}-01-01` : `${y}-${pad(m + 1)}-01`
  return addDays(next, -1)
}

function presetRange(p: Exclude<Preset, 'custom'>): { from: string; to: string } {
  const today = todayYmd(TZ)
  if (p === 'week') {
    const mon = mondayOf(today)
    return { from: mon, to: addDays(mon, 6) }
  }
  if (p === 'month') return { from: firstOfMonth(today), to: lastOfMonth(today) }
  return { from: firstOfMonth(today, 2), to: lastOfMonth(today) }
}

/** Busca todas as linhas do período, de 1000 em 1000. */
async function fetchAll<T>(table: string, columns: string, fromIso: string, toIso: string): Promise<T[]> {
  const out: T[] = []
  for (let offset = 0; ; offset += PAGE) {
    const { data, error } = await supabase
      .from(table)
      .select(columns)
      .gte('starts_at', fromIso)
      .lt('starts_at', toIso)
      .order('starts_at')
      .range(offset, offset + PAGE - 1)
    if (error) throw error
    out.push(...((data ?? []) as T[]))
    if (!data || data.length < PAGE) return out
  }
}

function minutesOf(r: Row) {
  return Math.round((new Date(r.ends_at).getTime() - new Date(r.starts_at).getTime()) / 60000)
}

export function UsageReport({ profiles }: { profiles: Profile[] }) {
  const [preset, setPreset] = useState<Preset>('week')
  const [range, setRange] = useState(() => presetRange('week'))
  const [roomRows, setRoomRows] = useState<RoomRow[] | null>(null)
  const [specRows, setSpecRows] = useState<SpecRow[] | null>(null)
  const [error, setError] = useState<string | null>(null)
  const [loading, setLoading] = useState(false)
  const [sort, setSort] = useState<{ key: SortKey; desc: boolean }>({ key: 'total', desc: true })
  const [showZero, setShowZero] = useState(false)

  const valid = range.from !== '' && range.to !== '' && range.from <= range.to

  useEffect(() => {
    if (!valid) return
    let alive = true
    const fromIso = zonedToUtc(range.from, 0, TZ).toISOString()
    const toIso = zonedToUtc(addDays(range.to, 1), 0, TZ).toISOString() // até o fim do dia "até"
    setLoading(true)
    setError(null)
    Promise.all([
      fetchAll<RoomRow>('bookings', 'id, user_id, created_by, starts_at, ends_at', fromIso, toIso),
      fetchAll<SpecRow>('specialist_bookings', 'user_id, created_by, starts_at, ends_at, room_booking_id', fromIso, toIso),
    ])
      .then(([rooms, specs]) => {
        if (!alive) return
        setRoomRows(rooms)
        setSpecRows(specs)
      })
      .catch((e) => alive && setError(friendlyError(e)))
      .finally(() => alive && setLoading(false))
    return () => {
      alive = false
    }
  }, [range.from, range.to, valid])

  const lines = useMemo<Line[]>(() => {
    if (!roomRows || !specRows) return []
    const byId = new Map<string, Line>()
    const line = (id: string) => {
      let l = byId.get(id)
      if (!l) {
        const p = profiles.find((x) => x.id === id)
        l = {
          id,
          name: p?.full_name ?? 'Usuário removido',
          email: p?.email ?? '',
          active: p?.active ?? false,
          rooms: 0,
          specialists: 0,
          total: 0,
          byOther: 0,
          minutes: 0,
        }
        byId.set(id, l)
      }
      return l
    }
    for (const p of profiles) if (!p.pending && p.active) line(p.id)

    // reserva de sala feita junto com o especialista conta só como especialista
    const linked = new Set(specRows.map((s) => s.room_booking_id).filter(Boolean))
    for (const r of roomRows) {
      if (linked.has(r.id)) continue
      const l = line(r.user_id)
      l.rooms += 1
      if (r.created_by && r.created_by !== r.user_id) l.byOther += 1
      l.minutes += minutesOf(r)
    }
    for (const s of specRows) {
      const l = line(s.user_id)
      l.specialists += 1
      if (s.created_by && s.created_by !== s.user_id) l.byOther += 1
      l.minutes += minutesOf(s)
    }
    for (const l of byId.values()) l.total = l.rooms + l.specialists
    return [...byId.values()]
  }, [roomRows, specRows, profiles])

  const sorted = useMemo(() => {
    const dir = sort.desc ? -1 : 1
    return lines
      .filter((l) => showZero || l.total > 0)
      .sort((a, b) => {
        const v = sort.key === 'name' ? a.name.localeCompare(b.name, 'pt-BR') : a[sort.key] - b[sort.key]
        return v * dir || a.name.localeCompare(b.name, 'pt-BR')
      })
  }, [lines, sort, showZero])

  const totals = lines.reduce(
    (t, l) => ({ rooms: t.rooms + l.rooms, specialists: t.specialists + l.specialists, total: t.total + l.total, byOther: t.byOther + l.byOther, minutes: t.minutes + l.minutes }),
    { rooms: 0, specialists: 0, total: 0, byOther: 0, minutes: 0 },
  )
  const people = lines.filter((l) => l.total > 0).length
  const zeroCount = lines.filter((l) => l.total === 0).length

  function choose(p: Exclude<Preset, 'custom'>) {
    setPreset(p)
    setRange(presetRange(p))
  }

  function edit(field: 'from' | 'to', value: string) {
    setPreset('custom')
    setRange((r) => ({ ...r, [field]: value }))
  }

  function sortBy(key: SortKey) {
    setSort((s) => (s.key === key ? { key, desc: !s.desc } : { key, desc: key !== 'name' }))
  }

  const th = (key: SortKey, label: string, num = true) => (
    <th className={num ? 'num' : ''} aria-sort={sort.key === key ? (sort.desc ? 'descending' : 'ascending') : 'none'}>
      <button className="th-sort" onClick={() => sortBy(key)}>
        {label}
        <span className="sort-arrow">{sort.key === key ? (sort.desc ? '↓' : '↑') : ''}</span>
      </button>
    </th>
  )

  return (
    <section className="card admin-section">
      <div className="report-filters">
        <div className="tabs" role="group" aria-label="Período">
          {(
            [
              ['week', 'Semana'],
              ['month', 'Mês'],
              ['3months', '3 meses'],
            ] as const
          ).map(([p, label]) => (
            <button key={p} className={`tab ${preset === p ? 'is-active' : ''}`} aria-pressed={preset === p} onClick={() => choose(p)}>
              {label}
            </button>
          ))}
          <button className={`tab ${preset === 'custom' ? 'is-active' : ''}`} aria-pressed={preset === 'custom'} onClick={() => setPreset('custom')}>
            Personalizado
          </button>
        </div>
        <label className="field report-date">
          <span>De</span>
          <input className="input" type="date" value={range.from} onChange={(e) => edit('from', e.target.value)} />
        </label>
        <label className="field report-date">
          <span>Até</span>
          <input className="input" type="date" value={range.to} min={range.from} onChange={(e) => edit('to', e.target.value)} />
        </label>
      </div>

      {!valid && <div className="alert" role="alert">A data "De" precisa ser igual ou anterior à data "Até".</div>}
      {error && <div className="alert" role="alert">{error}</div>}

      {valid && !error && (
        <>
          <div className="report-kpis">
            <div className="kpi">
              <div className="kpi-value">{totals.total}</div>
              <div className="kpi-label">reuniões no período</div>
            </div>
            <div className="kpi">
              <div className="kpi-value">{totals.rooms}</div>
              <div className="kpi-label">em salas</div>
            </div>
            <div className="kpi">
              <div className="kpi-value">{totals.specialists}</div>
              <div className="kpi-label">com especialistas</div>
            </div>
            <div className="kpi">
              <div className="kpi-value">{people}</div>
              <div className="kpi-label">pessoas com reunião</div>
            </div>
          </div>

          <div className="report-table-wrap" aria-busy={loading}>
            <table className="report-table">
              <thead>
                <tr>
                  {th('name', 'Pessoa', false)}
                  {th('rooms', 'Salas')}
                  {th('specialists', 'Especialistas')}
                  {th('total', 'Total')}
                  {th('byOther', 'Agendadas por outra pessoa')}
                  {th('minutes', 'Horas')}
                </tr>
              </thead>
              <tbody>
                {sorted.map((l) => (
                  <tr key={l.id} className={l.total === 0 ? 'is-zero' : ''}>
                    <td>
                      <div className="user-name">
                        {l.name}
                        {!l.active && <span className="badge badge-off">Desativado</span>}
                      </div>
                      {l.email && <div className="muted small">{l.email}</div>}
                    </td>
                    <td className="num">{l.rooms}</td>
                    <td className="num">{l.specialists}</td>
                    <td className="num strong">{l.total}</td>
                    <td className="num muted">{l.byOther || '—'}</td>
                    <td className="num muted">{l.minutes ? formatDuration(l.minutes) : '—'}</td>
                  </tr>
                ))}
                {sorted.length === 0 && (
                  <tr>
                    <td colSpan={6} className="muted report-empty">
                      {loading ? 'Carregando…' : 'Nenhuma reunião agendada nesse período.'}
                    </td>
                  </tr>
                )}
              </tbody>
              {sorted.length > 0 && (
                <tfoot>
                  <tr>
                    <td>Total</td>
                    <td className="num">{totals.rooms}</td>
                    <td className="num">{totals.specialists}</td>
                    <td className="num">{totals.total}</td>
                    <td className="num">{totals.byOther || '—'}</td>
                    <td className="num">{totals.minutes ? formatDuration(totals.minutes) : '—'}</td>
                  </tr>
                </tfoot>
              )}
            </table>
          </div>

          <div className="report-foot">
            {zeroCount > 0 && (
              <label className="check small">
                <input type="checkbox" checked={showZero} onChange={(e) => setShowZero(e.target.checked)} />
                Mostrar quem não teve reunião ({zeroCount})
              </label>
            )}
            <p className="muted small" style={{ margin: 0 }}>
              Conta para o dono da agenda, mesmo quando outra pessoa agendou (vale para o que foi marcado a partir de 16/12/2026; antes disso,
              conta para quem agendou). Conta pela data da reunião, inclusive as já marcadas para frente no período. Sala reservada junto com o especialista conta só
              em Especialistas. Reservas canceladas não entram, porque o cancelamento apaga a reserva.
            </p>
          </div>
        </>
      )}
    </section>
  )
}
