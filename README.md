# org-sync-mode

An Emacs minor mode that keeps your Org notes in sync with Git. Save a note, and
a little later the repository it lives in is committed and, if you want, merged
with and pushed to its remote.

- **Synced on startup**: get changes from your other computers as soon as Emacs
  starts, and regularly while it is running.
- **Debounced**: several saves in a row become a single commit.
- **In the background**: Git never blocks Emacs, even if the network is slow.
- **Careful with your notes**: local changes are committed before anything is
  merged, and conflict markers are never committed.
- **Readable history**: commit messages say which note changed.
- **Per repository**: notes in different repositories are synced independently.

Requires Emacs 27.1 or later and Git.

## Installation

With [Elpaca](https://github.com/progfolio/elpaca):

```elisp
(use-package org-sync-mode
  :ensure (:host github :repo "zauberen/org-sync-mode")
  :custom
  (org-sync-mode-auto-pull t)
  (org-sync-mode-auto-push t)
  :config
  (org-sync-mode 1))
```

With the `use-package` built into Emacs 30, replace the `:ensure` line with
`:vc (:url "https://github.com/zauberen/org-sync-mode")`.

> [!IMPORTANT]
> Only files below `org-directory` (`~/org` unless you changed it) trigger a
> sync. If you keep your notes elsewhere, set `org-sync-mode-directories`, for
> example to `'("~/notes" "~/work/notes")`.
>
> A sync commits **everything** in the repository, so that attachments and
> images are included, not just the file you saved. So keep your notes in a
> repository of their own, and think twice before setting the option to `t`,
> which syncs any repository in which you save an Org file.

## Options

| Option                          | Default                 | Meaning                                                             |
|---------------------------------|-------------------------|---------------------------------------------------------------------|
| `org-sync-mode-directories`     | `'org-directory`        | Only sync for files below these directories; `t` means everywhere   |
| `org-sync-mode-startup-directories` | `nil`               | Sync these when Emacs starts; `nil` to use the directories above    |
| `org-sync-mode-wait-seconds`    | `60`                    | Sync this long after the last save                                  |
| `org-sync-mode-save-threshold`  | `5`                     | Sync right away after this many saves; `nil` to always wait         |
| `org-sync-mode-auto-pull`       | `nil`                   | Fetch and merge the upstream branch after committing, and regularly |
| `org-sync-mode-auto-push`       | `nil`                   | Push if there are commits the upstream lacks                        |
| `org-sync-mode-commit-message`  | `nil`                   | Fixed commit message; `nil` to describe the changed files           |
| `org-sync-mode-network-timeout` | `120`                   | Give up on a fetch or push after this many seconds                  |

`M-x org-sync-mode-sync` syncs the current repository right away.

## Sync on startup

Once Emacs has finished starting, the repositories containing the directories in
`org-sync-mode-directories` are synced, or that of `org-directory` if the option
is `t`. To sync others instead, list them:

```elisp
(setq org-sync-mode-startup-directories '("~/notes" "~/work/org"))
```

Unless you changed `org-sync-mode-directories`, saving a file below these
directories then triggers a sync, too.

The startup sync follows the same settings as any other, so set
`org-sync-mode-auto-pull` to `t` to fetch changes from your other computers. This
happens in the background.

## Regular pulls

If `org-sync-mode-auto-pull` is `t`, Emacs also syncs regularly while you are not
saving anything, so that changes from your other computers keep coming in. This
happens every five times `org-sync-mode-wait-seconds`, so every 5 minutes by
default, but at most once a minute.

It applies to the repositories synced on startup and any in which you have saved
a note since. Like any sync, it first commits whatever changed in the repository,
and pushes if `org-sync-mode-auto-push` is `t`. A repository is skipped while you
have unsaved edits to one of its files, so that files do not change while you are
editing them; it is synced after you save.

## Commit messages

Commit messages say what changed, using `new`, `edit` or `deleted`:

| Change                                                   | Summary                            |
|----------------------------------------------------------|------------------------------------|
| Edit `work.org`                                          | `edit: work`                       |
| Add the Denote file `20240131T093000--my-title__tag.org` | `new: my title`                    |
| Edit several files                                       | `edit: multiple files`             |
| Add, edit and delete files                               | `new/edit/deleted: multiple files` |

When there are multiple files, the commit body lists each one with its path. A
summary longer than 50 characters is cut short with `...`, and the full file name
goes in the body. A renamed file counts as one deleted file and one new file.

To use a fixed message instead:

```elisp
(setq org-sync-mode-commit-message "Auto-sync Org notes")
```

## Good to know

- **Authentication** has to work without a prompt in the terminal, for example
  through an SSH agent or a Git credential helper.
- **Pushing** needs an upstream branch: run `git push -u origin main` once, or
  set Git's `push.autoSetupRemote`.
- **Conflicts** stop syncing for that repository, and Emacs shows a warning
  naming the conflicting files. Your own changes are already committed. Resolve
  the conflict and commit the result, and syncing resumes. If you abort the merge
  instead, the next pull runs into the same conflict.
- **Offline**, commits pile up locally and are pushed by the next sync that gets
  through.
- **Pulled changes** show up in open buffers, unless they have unsaved edits.
  In that case Emacs warns you that the file changed on disk when you save.
- **Quitting Emacs** commits what is pending, but does not wait for the network.
  The commits are pushed by the next sync.
- **Nothing is committed** during a merge, rebase, cherry-pick, revert or
  bisection, with unresolved conflicts, or on a detached `HEAD`.
- **Emacs's own files** (`.#lock`, `#autosave#` and `backup~` files) are never
  staged. Version 0.1.0 did commit them; if that happened to you, remove them
  once with `git rm --cached`.
- **Remote files** (TRAMP) are ignored.

If something does not work, look at the buffer `*org-sync-mode-log*`, which
shows every Git command and its output.

## Development

Run the tests with:

```sh
emacs -Q --batch -L . -l test/org-sync-mode-test.el -f ert-run-tests-batch-and-exit
```
