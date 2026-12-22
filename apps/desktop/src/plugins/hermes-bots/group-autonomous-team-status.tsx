import { useEffect, useState } from 'react'

import type { GroupAutonomousTeam } from './types'

export interface AutonomousTeamCandidate {
  key: string
  label: string
}

interface GroupAutonomousTeamStatusProps {
  team?: GroupAutonomousTeam | null
  candidates: AutonomousTeamCandidate[]
  onConfigure: (developer: string, tester: string, reviewer: string) => void
  onDisable: () => void
  locked?: boolean
}

/** Team assignment and live progress controls for a Desktop-owned group room. */
export function GroupAutonomousTeamStatus({
  team,
  candidates,
  onConfigure,
  onDisable,
  locked = false
}: GroupAutonomousTeamStatusProps) {
  const availableKeys = candidates.map(candidate => candidate.key)
  const firstThree = availableKeys.slice(0, 3)
  const [developer, setDeveloper] = useState(team?.developer || firstThree[0] || '')
  const [tester, setTester] = useState(team?.tester || firstThree[1] || '')
  const [reviewer, setReviewer] = useState(team?.reviewer || firstThree[2] || '')

  const candidateSignature = availableKeys.join('\u0000')
  useEffect(() => {
    const fallback = candidateSignature ? candidateSignature.split('\u0000') : []
    setDeveloper(team?.developer && fallback.includes(team.developer) ? team.developer : fallback[0] || '')
    setTester(team?.tester && fallback.includes(team.tester) ? team.tester : fallback[1] || '')
    setReviewer(team?.reviewer && fallback.includes(team.reviewer) ? team.reviewer : fallback[2] || '')
    // Candidate identity changes only when the seated roster changes.
  }, [candidateSignature, team?.developer, team?.tester, team?.reviewer])

  const distinct = Boolean(developer && tester && reviewer) &&
    new Set([developer, tester, reviewer]).size === 3 &&
    [developer, tester, reviewer].every(key => availableKeys.includes(key))
  const activeRoleLabel = team?.activeRole
    ? ({ developer: 'Developer', tester: 'Tester', reviewer: 'Reviewer' } as const)[team.activeRole]
    : null
  const status = team?.status === 'running'
    ? { label: 'Running', tone: 'text-(--ui-accent)' }
    : team?.status === 'completed'
      ? { label: 'Completed', tone: 'text-ds-success' }
      : team?.status === 'failed'
        ? { label: 'Needs attention', tone: 'text-destructive' }
        : { label: 'Not running', tone: 'text-(--ui-text-tertiary)' }

  const roleSelect = (label: string, value: string, update: (next: string) => void) => (
    <label className="grid min-w-0 flex-1 gap-1 text-[0.7rem] text-(--ui-text-tertiary)">
      <span>{label}</span>
      <select
        aria-label={label}
        className="h-8 min-w-0 rounded-md border border-(--ui-stroke-secondary) bg-(--ui-bg-secondary) px-2 text-xs text-foreground"
        disabled={locked}
        onChange={event => update(event.target.value)}
        value={value}
      >
        <option value="">Select agent</option>
        {candidates.map(candidate => (
          <option key={candidate.key} value={candidate.key}>{candidate.label}</option>
        ))}
      </select>
    </label>
  )

  return (
    <section
      aria-label="Autonomous Team Mode"
      className="mx-auto grid w-full max-w-[var(--portal-conversation-column,48rem)] gap-2 border-b border-(--ui-stroke-tertiary) px-4 py-2.5"
      data-testid="autonomous-team-status"
    >
      <div className="flex flex-wrap items-center justify-between gap-2 text-xs">
        <span className="font-semibold text-foreground">Autonomous Team</span>
        {team?.enabled ? (
          <>
            <span className={`font-medium ${status.tone}`}>{status.label}</span>
            <span className="text-(--ui-text-tertiary)">Iteration {team.iteration}</span>
            {activeRoleLabel ? <span className="font-medium text-(--ui-accent)">Current: {activeRoleLabel}</span> : null}
          </>
        ) : (
          <span className="text-(--ui-text-tertiary)">Assign three agents to enable</span>
        )}
      </div>
      {team?.handoffs?.length ? (
        <div aria-label="Team handoff history" className="grid gap-1 border-t border-(--ui-stroke-tertiary) pt-2">
          <span className="text-[0.7rem] font-medium text-(--ui-text-secondary)">Recent handoffs</span>
          {[...team.handoffs].slice(-5).reverse().map((handoff, index) => {
            const role = ({ developer: 'Developer', tester: 'Tester', reviewer: 'Reviewer' } as const)[handoff.role]
            const member = candidates.find(candidate => candidate.key === handoff.member)?.label || handoff.member
            const result = ({ working: 'Working', completed: 'Completed', failed: 'Failed', cancelled: 'Cancelled' } as const)[handoff.status]
            return (
              <div className="flex min-w-0 items-center gap-2 text-[0.68rem]" key={`${handoff.startedAt}:${handoff.role}:${index}`}>
                <span className="min-w-0 flex-1 truncate text-(--ui-text-secondary)">
                  #{handoff.iteration} · {role} — {member}
                </span>
                <span className={handoff.status === 'failed' ? 'text-destructive' : handoff.status === 'working' ? 'text-(--ui-accent)' : 'text-(--ui-text-tertiary)'}>
                  {result}
                </span>
              </div>
            )
          })}
        </div>
      ) : null}
      <div className="grid grid-cols-1 gap-2 sm:grid-cols-3">
        {roleSelect('Developer', developer, setDeveloper)}
        {roleSelect('Tester', tester, setTester)}
        {roleSelect('Reviewer', reviewer, setReviewer)}
      </div>
      <div className="flex flex-wrap items-center justify-between gap-2">
        <span className="text-[0.7rem] text-(--ui-text-tertiary)">
          {locked ? 'Stop the current run before changing team roles.' : candidates.length < 3 ? 'Add at least three agents to this room.' : 'Roles must be assigned to three different agents.'}
        </span>
        <div className="flex items-center gap-1.5">
          {team?.enabled ? (
            <button
              className="rounded-md px-2.5 py-1.5 text-xs text-(--ui-text-secondary) hover:bg-(--ui-bg-hover)"
              onClick={onDisable}
              type="button"
            >
              Disable
            </button>
          ) : null}
          <button
            className="rounded-md bg-(--ui-accent) px-3 py-1.5 text-xs font-medium text-white disabled:cursor-not-allowed disabled:opacity-40"
            disabled={!distinct || locked}
            onClick={() => onConfigure(developer, tester, reviewer)}
            type="button"
          >
            {team?.enabled ? 'Update team' : 'Enable team'}
          </button>
        </div>
      </div>
    </section>
  )
}
