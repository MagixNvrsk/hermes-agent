import type { GroupAutonomousTeam } from './types'

interface GroupAutonomousTeamStatusProps {
  team: GroupAutonomousTeam
  developer: string
  tester: string
  reviewer: string
}

/** Compact, always-visible progress summary for an enabled autonomous team. */
export function GroupAutonomousTeamStatus({
  team,
  developer,
  tester,
  reviewer
}: GroupAutonomousTeamStatusProps) {
  if (!team.enabled) {
    return null
  }

  const status = team.status === 'running'
    ? { label: 'Running', tone: 'text-(--ui-accent)' }
    : team.status === 'completed'
      ? { label: 'Completed', tone: 'text-green-600' }
      : team.status === 'failed'
        ? { label: 'Failed', tone: 'text-destructive' }
        : { label: 'Ready', tone: 'text-(--ui-text-tertiary)' }

  const roles = [
    { label: 'Developer', name: developer },
    { label: 'Tester', name: tester },
    { label: 'Reviewer', name: reviewer }
  ]

  return (
    <section
      aria-label="Autonomous Team Mode"
      className="mx-auto grid w-full max-w-[var(--portal-conversation-column,48rem)] gap-1.5 border-b border-(--ui-stroke-tertiary) px-4 py-2"
      data-testid="autonomous-team-status"
    >
      <div className="flex flex-wrap items-center justify-between gap-2 text-xs">
        <span className="font-semibold text-foreground">Autonomous Team</span>
        <span className={`font-medium ${status.tone}`}>{status.label}</span>
        <span className="text-(--ui-text-tertiary)">Iteration {team.iteration}</span>
      </div>
      <div className="flex flex-wrap gap-x-3 gap-y-1 text-[0.7rem] text-(--ui-text-tertiary)">
        {roles.map(role => (
          <span key={role.label}>
            <span className="font-medium text-foreground">{role.label}:</span> {role.name}
          </span>
        ))}
      </div>
    </section>
  )
}
