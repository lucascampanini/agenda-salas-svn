import type { Profile } from '../lib/types'

interface Props {
  people: Profile[]
  meId: string
  value: string // '' = ainda não escolheu
  onChange: (id: string) => void
}

/** "De quem é a agenda": só logins cadastrados e ativos, sem digitação livre. */
export function OwnerSelect({ people, meId, value, onChange }: Props) {
  const others = people
    // o dono atual continua na lista mesmo se foi desativado depois
    .filter((p) => p.id !== meId && ((p.active && !p.pending) || p.id === value))
    .sort((a, b) => a.full_name.localeCompare(b.full_name, 'pt-BR'))
  return (
    <label className="field">
      <span>De quem é a agenda</span>
      <select className="select" value={value} onChange={(e) => onChange(e.target.value)} required>
        <option value="" disabled>Escolha a pessoa…</option>
        <option value={meId}>Eu mesmo</option>
        {others.map((p) => (
          <option key={p.id} value={p.id}>{p.full_name} · {p.email}</option>
        ))}
      </select>
    </label>
  )
}

/** Nome de quem agendou, quando não foi o próprio dono da agenda. */
export function bookedByOther(b: { user_id: string; created_by: string | null }, people: Profile[]): string | null {
  if (!b.created_by || b.created_by === b.user_id) return null
  return people.find((p) => p.id === b.created_by)?.full_name ?? 'outra pessoa'
}
