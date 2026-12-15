# homelab-monitoring - notes for a coding session

**Start from the code reference, not the repo.** The system's vault (Obsidian,
`AI Things\homelab-monitoring`) has a `Code reference` folder written from a
full read of this code: repo layout, API reference, data shapes, code maps for
the backend, frontend and scripts, internals of the alert pipeline and the
update chain, and dev and test recipes. Open its index note
(`Code reference/Code reference.md`), read the one or two notes your change
touches, then open only the files they name.

Rules for working here:

- **The code wins.** If a note disagrees with the code, fix the note in the same
  change and say so in the PR. Every note ends in a *Verify this note* block of
  commands to run from this repo's root; run the ones for the notes you relied
  on, and the ones for the code you changed.
- `README.md` holds the design and the reasons; `docs/` the deploy guide, the
  PVE schema and the service contract. Commit bodies carry the measurements.
- Nothing runs Docker or Proxmox in the dev environment. What can be checked
  here (syntax, the Python services, rendering config) is in the *Dev and test
  recipes* note.
- Never commit `.env`, tokens, webhook URLs or the generated
  `contact-points.yml` / `notification-policies.yml` (all gitignored).
- Adding a setting means adding it to `.env.example`: `update.sh` and
  `status.sh` use that file to find keys a node is missing.
