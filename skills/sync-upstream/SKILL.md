---
name: sync-upstream
description: Update the upstream skill clones in ~/Dev Projects/upstream-skills and the skills installed from them, then review upstream changes to rewritten skills. Use when the user asks to sync or update upstream skills.
disable-model-invocation: true
---

# sync-upstream

`scripts/sync-upstream.ps1` (in this skill's folder) does the mechanical work, driven by
`~/Dev Projects/upstream-skills/sync-manifest.json`. Run it with Windows PowerShell:
`powershell -NoProfile -ExecutionPolicy Bypass -File <this skill>/scripts/sync-upstream.ps1 [flags]`.

Each clone in the manifest has a kind:

- **copy**: skills installed unchanged. The script copies them into `~/.claude/skills` and
  `~/.gemini/config/skills` and verifies every file hash.
- **cli**: installed by a CLI (graphify, notebooklm). The script runs the manifest's `commands`.
- **review**: rewritten by the user, or copied into one project. The script only reports what upstream changed
  since `reviewedAt`. Porting a change is the user's call.
- **reference**: pull only.

Any clone can also list `projects`: copies of its skills inside other repos. The script compares each copy with
upstream and reports it current or STALE, and never writes to it.

Two optional top-level lists close manual-copy drift on local files (both run unless `-Only` is set):

- **`localSkills`**: local skill folder paths (for example in the Obsidian vault) copied into `~/.claude/skills` and
  `~/.gemini/config/skills` with every file hash verified.
- **`mirrors`**: `{ "from", "to" }` file pairs (for example `~/.claude/CLAUDE.md` to
  `upstream-skills/global-CLAUDE.md`) copied and hash-verified.

The script fast-forwards only a clean clone that is behind. A dirty, diverged or ahead clone is **blocked**: it is
reported and left alone.

## Steps

1. **Dry run.** Run the script with `-DryRun` and show the user:
   - how many clones are behind and how many are blocked;
   - the "Installed copies" lines;
   - the "For your review" headings, with each clone's commit count.

   Done when the user says apply, or names clones to skip (pass the rest with `-Only a,b,c`).

2. **Blocked clones.** For each blocked clone, tell the user the state and the fix:
   - *diverged* usually means upstream rewrote its history. The fix is
     `git -C <clone> -c core.symlinks=false reset --hard '@{u}'`.
   - *dirty* or *ahead*: show `git -C <clone> status --short` and `git log '@{u}..'`.

   Run a reset only after the user says yes to that clone. Done when each blocked clone is reset with consent, or
   left blocked by the user's choice.

3. **Apply.** Run the script with no flags. It saves the report to `upstream-skills/sync-reports/`. Done when it exits
   0 and every "Installed copies" line ends in "every file hash matches". On exit 1, read "Needs attention", fix the
   cause, and rerun.

   "Removed upstream, still installed" and "not upstream any more" lines are the user's to delete by hand. List them
   in your summary.

4. **Review.** Each clone under "For your review" with new commits:
   1. Read its upstream diff: `git -C <clone> diff <reviewedAt> HEAD -- <watched paths>`.
   2. Read the user's version, named in the entry's notes.
   3. Offer the user a `/grilling` session on that clone: one question per upstream change, each answered port,
      adapt or skip. Every port or adapt is a change in `antigravity-guardrails` (or the named project), made on its
      own branch after this run.
   4. Once the user has decided every change, run the script with `-MarkReviewed <clone>`.

   Done when every such clone is either marked reviewed or deferred by the user. A deferred clone keeps showing in
   later reports.

5. **Project copies.** For each line under "Project copies" that is not *current*:
   - *STALE*: show the user the files it names (*differs*, *not upstream*, *missing*) and the diff against upstream.
     A copy the user edited on purpose stays. For a whole-repo copy (`from` is `""`), *missing* lists only files
     upstream added in this run, so name them in your summary.
   - *not found* or *not a folder*: the project moved or the manifest path is wrong; ask which, then fix the
     manifest.
   - *not checked*: its clone is blocked; it is checked once step 2 clears the clone.

   Update a copy only after the user says yes: replace the folder with upstream's in that project, on a short
   branch, through the project's usual PR flow. Done when each line is current, or the user chose to keep it.

6. **Close.**
   - Give the report path, the list of decisions from steps 4 and 5, and the hand-deletes from step 3.
   - Check the "Local mirrors" lines (`localSkills` and `mirrors`, including `global-CLAUDE.md`) are current or
     copied with matching hashes.
   - Remind the user to run `~/Dev Projects/backup-to-e.ps1` once drive E: is plugged in.

## Adding or changing a clone

Clone it into `upstream-skills` (the script reports any clone on disk that the manifest lacks). Then add a manifest
entry:

- `name` (the folder name) and `kind`;
- `syncedAt`: the clone's HEAD;
- for copy: `skills`, a list of repo-relative folders, where `dir/*` means every child folder;
- for cli: `commands`;
- for review: `reviewedAt` (the clone's HEAD), plus optional `watch` paths and `notes` naming where the user's
  version lives;
- for any kind, optional `projects`: a list of `{ "from": <repo-relative skill folder, "" for the repo root>,
  "to": <the project's copy> }`.

Pick copy only after checking that the installed copies are byte-identical to upstream. An edited copy is review.
