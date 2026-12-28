# org-sync-mode

An Emacs package to automatically sync Org-mode notes on save with smart debouncing and Git integration.

## Features
- **Sync on startup**: Syncs your notes as soon as Emacs starts.
- **Auto-commit on save**: Triggers a git commit when Org files are saved.
- **Smart Debouncing**: Batches multiple saves within a short window into a single commit to prevent commit spam.
- **Auto Push/Pull**: Configurable options to automatically sync with remote repositories.
- **Configurable Thresholds**: Set the number of saves or the time window for syncing.

## Installation

### Using Elpaca
Add the following to your Emacs configuration:
```elisp
(use-package org-sync-mode
  :ensure (:repo "zauberen/org-sync-mode" :host github)
  :config
  (org-sync-mode 1))
```

## Configuration
Example configuration:
```elisp
(setq org-sync-mode-auto-push t)
(setq org-sync-mode-auto-pull t)
(setq org-sync-mode-wait-seconds 60)
```

### Sync on startup
When `org-sync-mode` is enabled in your configuration, it syncs once Emacs has finished starting. By default it syncs the repository containing `org-directory`. If your notes live elsewhere, or in several repositories, list them:
```elisp
(setq org-sync-mode-startup-directories '("~/notes" "~/work/org"))
```

The startup sync follows the same settings as any other sync, so set `org-sync-mode-auto-pull` to `t` to fetch changes from your other machines when Emacs starts. Emacs waits for the pull to finish.

### Commit messages
Commit messages say what changed, using `new`, `edit` or `deleted`:

| Change | Summary |
| --- | --- |
| Edit `work.org` | `edit: work` |
| Add the Denote file `20240131T093000--my-title__tag.org` | `new: my title` |
| Edit several files | `edit: multiple files` |
| Add, edit and delete files | `new/edit/deleted: multiple files` |

When there are multiple files, the commit body lists each one with its path. A summary longer than 50 characters is cut short with `...`, and the full file name goes in the body. A renamed file counts as one deleted file and one new file.

To use a fixed message instead:
```elisp
(setq org-sync-mode-commit-message "Auto-sync Org notes")
```

### Merge conflicts
If a pull hits a merge conflict, syncing stops for that repository and Emacs shows a warning naming the conflicted files. Nothing is committed or pushed. Resolve the conflict and commit the result (or abort the merge), and syncing resumes. If a pull fails for another reason, such as being offline, your changes are still committed locally. With `org-sync-mode-auto-push` on, the next sync that can reach the remote pushes them.
