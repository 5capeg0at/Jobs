# Jobs as a context store: UI suggestions

Since 7 Nov 2026 agents reach jobs without the board. Session start lists the five most recently
touched open jobs, a prompt hook pulls a job's note and docs when it's mentioned, and the daily dream
closes finished jobs. Jobs are treated as open or closed; the stored statuses are left as they were.
The UI still presents a kanban. These are notes for a dedicated pass on what that should become,
not decisions.

## Smallest change

- Sort the searchable rail by `updatedAt` descending instead of `railRank(status)` (`jobs.html`,
  around line 940), so the rail matches what sessions see at start.
- Hide the board button that opens the board modal (`renderBoardPane` / `BOARD_COLS`).

## Questions for the UI pass

- Does the status field still earn a place on the card, or does open/closed plus "last touched" say enough?
- Is the commit graph still useful once the board goes, or is the branch pin enough?
- Should closed jobs stay in search by default? Agents find them through the prompt hook
  (`~/.claude/hooks/jobs-prompt-context.py` matches closed jobs too).
- Should the dream's closing notes (`[dream <date>] Closed: ...`) show differently from hand-written notes?
