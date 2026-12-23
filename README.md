# org-sync-mode

An Emacs minor mode that keeps your Org notes in sync with Git. Save a note, and
a little later the repository it lives in is committed and, if you want, merged
with and pushed to its remote.

- **Debounced**: several saves in a row become a single commit.
- **In the background**: Git never blocks Emacs, even if the network is slow.
- **Careful with your notes**: local changes are committed before anything is
  merged, and a merge that conflicts is undone rather than leaving conflict
  markers in your files.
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
| `org-sync-mode-wait-seconds`    | `60`                    | Sync this long after the last save                                  |
| `org-sync-mode-save-threshold`  | `5`                     | Sync right away after this many saves; `nil` to always wait         |
| `org-sync-mode-auto-pull`       | `nil`                   | Fetch and merge the upstream branch after committing                |
| `org-sync-mode-auto-push`       | `nil`                   | Push if there are commits the upstream lacks                        |
| `org-sync-mode-commit-message`  | `"Auto-sync Org notes"` | Message of the automatic commits                                    |
| `org-sync-mode-network-timeout` | `120`                   | Give up on a fetch or push after this many seconds                  |

`M-x org-sync-mode-sync` syncs the current repository right away. This is handy
for getting changes from another computer before you start editing, since
nothing is pulled until you save something.

## Good to know

- **Authentication** has to work without a prompt in the terminal, for example
  through an SSH agent or a Git credential helper.
- **Pushing** needs an upstream branch: run `git push -u origin main` once, or
  set Git's `push.autoSetupRemote`.
- **Conflicts** are reported in the echo area. Your commits stay in place; run
  `git pull` (or use Magit) to resolve the conflict by hand. Until then, syncs
  keep committing locally but do not push.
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
