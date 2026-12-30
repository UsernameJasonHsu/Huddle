// The Huddle loop agents, plus the Office Manager (the main session running Huddle scripts).
export type Role = 'intake' | 'builder' | 'tester' | 'security' | 'reviewer' | 'office'

// waiting: the agent's turn ended without handing back (it stopped for its own background work).
export type SeatStatus = 'idle' | 'working' | 'waiting' | 'done' | 'blocked'

// A command the agent left running in the background (the engine moved it there, or the agent asked):
// what it is, as classify() names it, and the ISO time it started. `id` is the engine's task id.
export type Background = { id: string; action: string; target: string; since: string }

export type Seat = {
  role: Role
  item: string | null
  status: SeatStatus
  // What the agent is doing now (or did last), e.g. 寫程式 / 測試中, and on what.
  action: string
  target: string
  // The last command failed and no test run has passed since: shown as debugging.
  isDebugging: boolean
  // ISO time the current status began.
  since: string
  // The agent's own one-line summary when it finished.
  summary: string
  // What it waits for, while a command of its own still runs in the background; null otherwise.
  background: Background | null
}

// One line of office/work/<id>/events.jsonl: replay-ready, append-only.
export type BoardEvent = {
  ts: string
  item: string | null
  role: Role
  agentId?: string
  // pause: a turn ended without a hand-back; done: the agent's final reply arrived.
  kind: 'spawn' | 'tool' | 'pause' | 'done'
  tool?: string
  action?: string
  target?: string
  ok?: boolean
  ms?: number
  summary?: string
  // Watchdog fingerprints of a tool event (SPEC §3.16): SHA-256 hex, never the text itself.
  // callId: the tool_use_id; fpv: the normalizeError rules version; inHash: tool + its input;
  // outHash: the result as the model read it (a call without error); errHash / errClass: the
  // normalized error text and its kind (a failed or refused call).
  callId?: string
  fpv?: number
  inHash?: string
  outHash?: string
  errHash?: string
  errClass?: string
}

// One thread.md entry: who talked to whom.
export type Bubble = { at: string; from: string; to: string; kind: string; text: string }

export type Board = {
  focus: string | null
  state: string | null
  title: string | null
  // One seat per role, for the pane: it follows the agent of that role that acted last.
  seats: Record<Role, Seat>
  // What each running loop agent does, by agent id. Two agents of a role can run at once, each on its
  // own item (maxActiveBuilds), and one seat cannot hold both: live.json is written from here.
  works: Record<string, Seat>
  feed: BoardEvent[]
  thread: Bubble[]
}

declare module 'claude-code' {
  interface PluginState {
    'huddle-board': { board: Shaped<Board> }
  }
}
