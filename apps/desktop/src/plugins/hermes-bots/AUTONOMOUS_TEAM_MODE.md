# Autonomous Team Mode

Autonomous Team Mode is an opt-in workflow for Desktop-owned group rooms. It reuses the room's existing serialized member-turn engine and persistent per-member sessions.

## Configure a team

The Desktop room panel also exposes three role selectors. Choose one distinct agent for each role and press **Enable team**; use **Update team** to change assignments or **Disable** to turn the workflow off. Stop the current room run before changing role assignments; the app rejects reconfiguration while a run is active so the running pipeline and displayed roster cannot diverge. The command form below remains available as a text fallback.

In the group room, send one command with exactly three agent mentions, in role order:

```text
!team @developer-agent @tester-agent @reviewer-agent
```

The handles are resolved using the room's normal mention resolver. The first agent becomes Developer, the second Tester, and the third Reviewer. Use the actual handles shown by the room's mention autocomplete.

After the configuration confirmation, send the technical task as a normal room message. The command itself is not added to the conversation.

## Workflow

1. **Developer** implements the task or addresses the previous review findings.
2. **Tester** inspects the latest changes, runs relevant available checks, and ends with `[TEAM: TESTS_PASS]` or `[TEAM: TESTS_FAIL]`.
3. **Reviewer** independently reviews the implementation and test report. It ends with `[TEAM: APPROVED]` only when there are no blocking findings and the Tester reported `[TEAM: TESTS_PASS]`. Otherwise it ends with `[TEAM: CHANGES_REQUESTED]` and actionable findings.
4. A non-approved review starts another Developer → Tester → Reviewer iteration automatically.

There is no iteration-count limit. Existing per-turn execution timeouts, user Stop, and failure handling still apply. A stage that fails to produce a usable handoff pauses the run and raises attention instead of silently spinning. The room panel shows the current role and iteration while work is running. It also shows the five most recent handoffs (iteration, role, agent and outcome). The handoff journal is stored with the room record, bounded to the 30 most recent stages, and survives Desktop restarts. The Activity timeline remains available for lower-level working/reply events.

## Stop and recovery

- Send `!team off` to disable the mode and interrupt an active turn.
- The room persists the team configuration and progress.
- If Desktop restarts during a run, reopening the room resumes the retained iteration at the persisted active role. A role whose handoff was already completed is not run again.
- Before each role handoff, the driver harvests completed late replies. If a reply arrived while Desktop was offline but its journal entry still says `working`, recovery reconciles that entry and advances to the next role instead of duplicating the request.
- If the gateway still reports a team member's previous turn as in-flight, the pipeline pauses and raises attention instead of submitting into a busy session.

## Scope

This first implementation is for Desktop-owned group rooms. Gateway-owned canonical rooms continue to use their gateway orchestration path and are not changed by this feature.
