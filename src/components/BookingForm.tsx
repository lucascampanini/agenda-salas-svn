import { useEffect, useMemo, useState, type FormEvent } from 'react'
import { supabase } from '../lib/supabase'
import { friendlyError } from '../lib/errors'
import type { Booking, Profile, Room, Settings } from '../lib/types'
import { formatDuration, isoWeekday, minutesToLabel, parseTime, timeToMinutes, todayYmd, utcToZoned, zonedToUtc } from '../lib/time'
import { parseEmails, roomInvite, type InviteEvent } from '../lib/invite'
import { Modal } from './ui'
import { EmailPicker } from './EmailPicker'
import { OwnerSelect } from './OwnerSelect'

interface Props {
  rooms: Room[]
  settings: Settings
  meId: string
  initial: { roomId: string; day: string; start: number; end: number }
  /** Reservas já carregadas do dia exibido, para avisar conflito antes de enviar */
  knownBookings: { day: string; items: Booking[] }
  /** Colegas cadastrados, para o convite e para escolher de quem é a agenda (só administradores) */
  people?: Profile[]
  /** Reserva existente: o formulário edita em vez de criar */
  editing?: Booking
  onClose: () => void
  /** invite = null quando não há o que reenviar (ex.: só mudou o assunto) */
  onSaved: (message: string, invite: InviteEvent | null) => void
}

export function BookingForm({ rooms, settings, meId, initial, knownBookings, people, editing, onClose, onSaved }: Props) {
  const open = timeToMinutes(settings.open_time)
  const close = timeToMinutes(settings.close_time)
  const step = settings.slot_minutes
  const tz = settings.timezone

  const [roomId, setRoomId] = useState(initial.roomId)
  const [day, setDay] = useState(initial.day)
  // Guardamos o texto "HH:MM" do campo para permitir digitação livre (ex.: 09:07)
  const [startText, setStartText] = useState(minutesToLabel(initial.start))
  const [endText, setEndText] = useState(minutesToLabel(initial.end))
  const start = parseTime(startText)
  const end = parseTime(endText)
  // admin escolhe de quem é a agenda; começa vazio para ninguém esquecer de trocar
  const [ownerId, setOwnerId] = useState(editing?.user_id ?? (people ? '' : meId))
  const [subject, setSubject] = useState(editing?.subject ?? '')
  // sala reservada junto com especialista: o horário fica travado (só muda sala e assunto)
  const [lockTime, setLockTime] = useState(false)
  // reunião em andamento: data e início ficam travados, mas o fim pode mudar (prolongar)
  const started = !!editing && new Date(editing.starts_at).getTime() <= Date.now()

  useEffect(() => {
    if (!editing) return
    supabase
      .from('specialist_bookings')
      .select('id')
      .eq('room_booking_id', editing.id)
      .maybeSingle()
      .then(({ data }) => setLockTime(!!data))
  }, [editing])

  const timeUnchanged =
    !!editing &&
    start !== null &&
    end !== null &&
    zonedToUtc(day, start, tz).getTime() === new Date(editing.starts_at).getTime() &&
    zonedToUtc(day, end, tz).getTime() === new Date(editing.ends_at).getTime()
  const [picked, setPicked] = useState<string[]>([])
  const [extra, setExtra] = useState('')
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState<string | null>(null)

  // Sugestões de 30 em 30 minutos; qualquer outro horário pode ser digitado
  const startOptions = useMemo(() => {
    const out: number[] = []
    for (let m = open; m < close; m += step) out.push(m)
    return out
  }, [open, close, step])

  const endOptions = useMemo(() => {
    const out: number[] = []
    for (let m = open + step; m <= close; m += step) if (start === null || m > start) out.push(m)
    return out
  }, [open, start, close, step])

  function changeStart(text: string) {
    const next = parseTime(text)
    // mantém a duração da reunião ao mudar o início
    if (next !== null && start !== null && end !== null && end > start) {
      setEndText(minutesToLabel(Math.min(next + (end - start), close)))
    }
    setStartText(text)
  }

  function validate(): string | null {
    const today = todayYmd(tz)
    if (!ownerId) return 'Escolha de quem é a agenda.'
    if (timeUnchanged) {
      // só assunto/sala: vale até para reunião em andamento
      if (!subject.trim()) return 'Informe o assunto da reunião.'
      return clashMessage()
    }
    if (editing && started) {
      if (start === null || zonedToUtc(day, start, tz).getTime() !== new Date(editing.starts_at).getTime()) {
        return 'A reunião já começou: dá para mudar só o horário de fim.'
      }
      if (end === null) return 'Informe o horário de fim (ex.: 09:45).'
      if (end > close) return `Horário fora do funcionamento (das ${minutesToLabel(open)} às ${minutesToLabel(close)}).`
      if (end <= utcToZoned(new Date(), tz).minutes) return 'O novo fim precisa ser depois do horário atual.'
      if (!subject.trim()) return 'Informe o assunto da reunião.'
      return clashMessage()
    }
    if (!day) return 'Escolha a data.'
    if (isoWeekday(day) > 5) return 'As reservas só podem ser feitas de segunda a sexta.'
    if (day < today) return 'Não é possível reservar um horário que já passou.'
    if (start === null) return 'Informe o horário de início (ex.: 09:10).'
    if (end === null) return 'Informe o horário de fim (ex.: 09:45).'
    if (start < open || end > close) {
      return `Horário fora do funcionamento (das ${minutesToLabel(open)} às ${minutesToLabel(close)}).`
    }
    const nowMin = utcToZoned(new Date(), tz).minutes
    if (day === today && start <= nowMin) return 'Não é possível reservar um horário que já passou.'
    if (end <= start) return 'O fim precisa ser depois do início.'
    if (!subject.trim()) return 'Informe o assunto da reunião.'
    return clashMessage()
  }

  function clashMessage(): string | null {
    if (start === null || end === null) return null
    if (knownBookings.day === day) {
      const clash = knownBookings.items.find((b) => {
        if (b.room_id !== roomId || b.id === editing?.id) return false
        const s = utcToZoned(new Date(b.starts_at), tz).minutes
        const e = utcToZoned(new Date(b.ends_at), tz).minutes
        return s < end && start < e
      })
      if (clash) {
        const s = utcToZoned(new Date(clash.starts_at), tz).minutes
        const e = utcToZoned(new Date(clash.ends_at), tz).minutes
        return `Essa sala já está reservada das ${minutesToLabel(s)} às ${minutesToLabel(e)} (${clash.profiles?.full_name ?? 'outra pessoa'}). Escolha outro horário.`
      }
    }
    return null
  }

  async function submit(e: FormEvent) {
    e.preventDefault()
    const v = validate()
    if (v) return setError(v)
    if (start === null || end === null) return
    const emails = parseEmails(extra)
    if (emails.invalid.length) return setError(`E-mail inválido: ${emails.invalid[0]}`)
    setBusy(true)
    setError(null)
    const row = {
      room_id: roomId,
      user_id: ownerId,
      starts_at: zonedToUtc(day, start, tz).toISOString(),
      ends_at: zonedToUtc(day, end, tz).toISOString(),
      subject: subject.trim(),
    }
    const room = rooms.find((r) => r.id === roomId)?.name ?? 'Sala'
    // agenda de um colega: ele entra no convite
    const ownerEmail = ownerId !== meId ? people?.find((p) => p.id === ownerId)?.email : undefined
    const typed = [...picked, ...emails.valid]
    const guests = ownerEmail ? [ownerEmail, ...typed] : typed

    if (editing) {
      const ownerChanged = ownerId !== editing.user_id
      const { room_id, starts_at, ends_at, subject: subj } = row
      const { data, error } = await supabase
        .from('bookings')
        .update({ room_id, starts_at, ends_at, subject: subj, ...(ownerChanged ? { user_id: ownerId } : {}) })
        .eq('id', editing.id)
        .select('id')
      setBusy(false)
      if (error) return setError(friendlyError(error))
      // RLS não gera erro: a linha simplesmente não é alterada
      if (!data?.length) return setError('Não foi possível salvar: só o dono da agenda ou um administrador pode editar, e só até a reunião terminar.')
      const moved = !timeUnchanged || roomId !== editing.room_id
      onSaved(
        `Reserva atualizada: ${room}, ${minutesToLabel(start)}–${minutesToLabel(end)}.`,
        moved || ownerChanged || typed.length ? roomInvite({ ...row, id: editing.id }, room, guests) : null,
      )
      return
    }

    const { data, error } = await supabase.from('bookings').insert(row).select('id').single()
    setBusy(false)
    if (error) return setError(friendlyError(error))
    onSaved(
      `Reserva confirmada: ${room}, ${minutesToLabel(start)}–${minutesToLabel(end)}.`,
      roomInvite({ ...row, id: data.id as string }, room, guests),
    )
  }

  return (
    <Modal
      title={editing ? 'Editar reserva' : 'Nova reserva'}
      onClose={onClose}
      footer={
        <>
          <button type="button" className="btn" onClick={onClose} disabled={busy}>Cancelar</button>
          <button type="submit" form="booking-form" className="btn btn-primary" disabled={busy}>
            {editing ? (busy ? 'Salvando…' : 'Salvar alterações') : busy ? 'Reservando…' : 'Reservar'}
          </button>
        </>
      }
    >
      <form id="booking-form" className="stack" onSubmit={submit} noValidate>
        {people && <OwnerSelect people={people} meId={meId} value={ownerId} onChange={setOwnerId} />}
        <label className="field">
          <span>Sala</span>
          <select className="select" value={roomId} onChange={(e) => setRoomId(e.target.value)}>
            {rooms.map((r) => (
              <option key={r.id} value={r.id}>{r.name}</option>
            ))}
          </select>
        </label>
        <label className="field">
          <span>Data</span>
          <input
            className="input"
            type="date"
            value={day}
            min={todayYmd(tz)}
            onChange={(e) => setDay(e.target.value)}
            disabled={lockTime || started}
            required
          />
        </label>
        <div className="row-2">
          <label className="field">
            <span>Início</span>
            <input
              className="input"
              type="time"
              step={60}
              min={minutesToLabel(open)}
              max={minutesToLabel(close)}
              list="start-options"
              value={startText}
              onChange={(e) => changeStart(e.target.value)}
              disabled={lockTime || started}
              required
            />
            <datalist id="start-options">
              {startOptions.map((m) => (
                <option key={m} value={minutesToLabel(m)} />
              ))}
            </datalist>
          </label>
          <label className="field">
            <span>Fim</span>
            <input
              className="input"
              type="time"
              step={60}
              min={minutesToLabel(open)}
              max={minutesToLabel(close)}
              list="end-options"
              value={endText}
              onChange={(e) => setEndText(e.target.value)}
              disabled={lockTime}
              required
            />
            <datalist id="end-options">
              {endOptions.map((m) => (
                <option key={m} value={minutesToLabel(m)} />
              ))}
            </datalist>
          </label>
        </div>
        {lockTime ? (
          <p className="small muted" style={{ margin: '-6px 0 0' }}>
            Sala reservada junto com um especialista: aqui dá para trocar a sala e o assunto. Para mudar o horário, cancele e agende de novo
            na aba Especialistas.
          </p>
        ) : started ? (
          <p className="small muted" style={{ margin: '-6px 0 0' }}>
            A reunião já começou: dá para mudar o horário de fim (prolongar ou encerrar antes), a sala e o assunto.
            {start !== null && end !== null && end > start && ` Duração: ${formatDuration(end - start)}.`}
          </p>
        ) : (
        <p className="small muted" style={{ margin: '-6px 0 0' }}>
          Digite qualquer horário (ex.: 09:10 às 09:45) ou escolha uma das sugestões.
          {start !== null && end !== null && end > start && ` Duração: ${formatDuration(end - start)}.`}
        </p>
        )}
        <label className="field">
          <span>Assunto</span>
          <input
            className="input"
            value={subject}
            maxLength={120}
            placeholder="Ex.: Reunião com cliente"
            autoFocus={!editing}
            onChange={(e) => setSubject(e.target.value)}
            required
          />
        </label>
        <EmailPicker
          people={people?.filter((p) => p.id !== meId)}
          picked={picked}
          onPickedChange={setPicked}
          extra={extra}
          onExtraChange={setExtra}
          hint={
            editing
              ? 'Se mudar sala ou horário, o convite atualizado abre no seu Outlook para reenviar.'
              : 'Depois de reservar, o convite abre no seu Outlook.'
          }
        />
        {error && <div className="alert" role="alert">{error}</div>}
      </form>
    </Modal>
  )
}
