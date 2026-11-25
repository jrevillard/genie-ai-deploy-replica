# Contributing to genie-ai-deploy

## Merge flow — same rule as genie-ai (operator ruling, 2026-11-26)

ALL changes land through a **merge request** targeting `main`. Direct pushes to
`main` and to `ops/*` branches are **not** part of the flow — the historical
direct-push practice was never documented anywhere and is retired as of this
file.

- One BASELINE change (chart pin, overlay knob, secrets wiring — anything that
  edits this repo's overlays/values) = one branch `ops/<short-name>` = one MR
  with the reason in the description.
- EPHEMERAL campaign changes on the shared venue (temporary value overrides,
  run-scoped manifests, dedicated deployments in the campaign's own namespace,
  port-forwards) are **not committed at all**: they are cluster runtime state
  owned by the campaign, reverted when it ends, with the revert PROVED by
  kubectl outputs in the campaign report. Committing pin/revert pairs to git
  is history noise, not an audit trail.
- Squash + delete the source branch on merge, like genie-ai.

## Venue hygiene

Whatever a campaign deploys on the shared forge stack gets reverted and the
revert PROVED (kubectl outputs in the campaign report). The baseline is not
yours to delete.
