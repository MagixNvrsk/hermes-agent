import { cleanup, fireEvent, render, screen } from '@testing-library/react'
import { afterEach, describe, expect, it, vi } from 'vitest'

import { GroupAutonomousTeamStatus } from './group-autonomous-team-status'

const candidates = [
  { key: 'builder', label: 'Builder' },
  { key: 'ops', label: 'Operations' },
  { key: 'reviewer', label: 'Reviewer' },
  { key: 'writer', label: 'Writer' }
]

afterEach(() => {
  cleanup()
})

describe('Autonomous Team assignment panel', () => {
  it('assigns three distinct agents to the ordered team roles', () => {
    const onConfigure = vi.fn()
    render(
      <GroupAutonomousTeamStatus
        candidates={candidates}
        onConfigure={onConfigure}
        onDisable={vi.fn()}
      />
    )

    fireEvent.change(screen.getByRole('combobox', { name: 'Developer' }), { target: { value: 'writer' } })
    fireEvent.change(screen.getByRole('combobox', { name: 'Tester' }), { target: { value: 'ops' } })
    fireEvent.change(screen.getByRole('combobox', { name: 'Reviewer' }), { target: { value: 'reviewer' } })
    fireEvent.click(screen.getByRole('button', { name: 'Enable team' }))

    expect(onConfigure).toHaveBeenCalledWith('writer', 'ops', 'reviewer')
  })

  it('prevents assigning the same agent to multiple roles', () => {
    const onConfigure = vi.fn()
    render(
      <GroupAutonomousTeamStatus
        candidates={candidates}
        onConfigure={onConfigure}
        onDisable={vi.fn()}
      />
    )

    fireEvent.change(screen.getByRole('combobox', { name: 'Tester' }), { target: { value: 'builder' } })

    expect((screen.getByRole('button', { name: 'Enable team' }) as HTMLButtonElement).disabled).toBe(true)
    expect(onConfigure).not.toHaveBeenCalled()
  })

  it('locks role assignment while the autonomous run is active but still allows disabling', () => {
    const onConfigure = vi.fn()
    const onDisable = vi.fn()
    render(
      <GroupAutonomousTeamStatus
        candidates={candidates}
        locked
        onConfigure={onConfigure}
        onDisable={onDisable}
        team={{
          developer: 'builder',
          tester: 'ops',
          reviewer: 'reviewer',
          enabled: true,
          iteration: 1,
          status: 'running',
          activeRole: 'developer'
        }}
      />
    )

    expect((screen.getByRole('combobox', { name: 'Developer' }) as HTMLSelectElement).disabled).toBe(true)
    expect((screen.getByRole('button', { name: 'Update team' }) as HTMLButtonElement).disabled).toBe(true)
    fireEvent.click(screen.getByRole('button', { name: 'Disable' }))
    expect(onDisable).toHaveBeenCalledOnce()
    expect(onConfigure).not.toHaveBeenCalled()
  })

  it('shows the active team state and allows disabling it', () => {
    const onDisable = vi.fn()
    render(
      <GroupAutonomousTeamStatus
        candidates={candidates}
        onConfigure={vi.fn()}
        onDisable={onDisable}
        team={{
          developer: 'builder',
          tester: 'ops',
          reviewer: 'reviewer',
          enabled: true,
          iteration: 4,
          status: 'running',
          activeRole: 'tester',
          handoffs: [{
            role: 'developer',
            member: 'builder',
            iteration: 3,
            startedAt: 100,
            finishedAt: 120,
            status: 'completed'
          }]
        }}
      />
    )

    expect(screen.getByText('Running')).toBeTruthy()
    expect(screen.getByText('Iteration 4')).toBeTruthy()
    expect(screen.getByText('Current: Tester')).toBeTruthy()
    expect(screen.getByText('#3 · Developer — Builder')).toBeTruthy()
    expect(screen.getByText('Completed', { selector: 'span' })).toBeTruthy()
    fireEvent.click(screen.getByRole('button', { name: 'Disable' }))
    expect(onDisable).toHaveBeenCalledOnce()
  })
})
