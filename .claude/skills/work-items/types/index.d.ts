export type WorkItem = {
  reference: string
  project: string
  // 'personal' for a project listed in `personalProjects`: ranked after all assigned work and shown
  // in a section of its own. Optional: a brief stored before this field existed does not have it.
  lane?: 'work' | 'personal'
  title: string
  severitySource: string
  idleDays: number
  dueDate: string | null
  webUrl: string
  // State in the Huddle office (NEW … DELIVERED, PARKED, BLOCKED); null or absent when the item was
  // never taken. `officeStage` is the state the progress bar is drawn from: the same, except that a
  // PARKED or BLOCKED item keeps the stage it was held at.
  officeState?: string | null
  officeStage?: string | null
  // Open MRs that close this item when merged (it waits for review or merge, not for me to start).
  // Optional: a brief stored before this field existed does not have it.
  openMrs?: OpenMr[]
}

export type OpenMr = { iid: number; webUrl: string; draft: boolean }

export type JiraIssue = {
  key: string
  title: string
  status: string
  priority: string
  idleDays: number
  dueDate: string | null
  webUrl: string
  // The open GitLab work item assigned to me whose description links the key
  // ([KEY](https://<jiraHost>/browse/KEY), the rule CI jira-link-check uses), if any.
  gitlab: string | null
}

// `error` is set when Jira could not be read; `total` is larger than issues.length when the list was cut.
export type JiraBrief = { host: string; error: string | null; total: number; issues: JiraIssue[] }

export type Brief =
  | {
      ok: true
      fetchedAt: string
      host: string
      items: WorkItem[]
      // True when `personalProjects` is configured: the personal section is then shown even when
      // empty. Optional: a brief stored before this field existed does not have it.
      personalLane?: boolean
      // References whose MR lookup failed; they are shown as having no open MR, unconfirmed.
      mrLookupFailed?: string[]
      // Jira issues where I am the assignee; present only when `jiraHost` is configured.
      jira?: JiraBrief
    }
  | { ok: false; error: string; check?: string }
  | { ok: 'loading' }

declare module 'claude-code' {
  interface PluginState {
    'work-items': { brief: Shaped<Brief> }
  }
}
