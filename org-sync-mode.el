;;; org-sync-mode.el --- Automatically sync Org notes with Git -*- lexical-binding: t; -*-

;; Author: zauberen
;; URL: https://github.com/zauberen/org-sync-mode
;; Keywords: outlines, vc, convenience
;; Version: 0.2.0
;; Package-Requires: ((emacs "27.1"))

;;; Commentary:

;; `org-sync-mode' is a global minor mode that commits, and optionally
;; pulls and pushes, the Git repository containing an Org file some time
;; after you save that file.  It also syncs when Emacs starts and, if pulling
;; is enabled, regularly from then on.
;;
;; Saves are debounced: a sync runs once you have not saved anything in the
;; repository for `org-sync-mode-wait-seconds', or as soon as you have saved
;; `org-sync-mode-save-threshold' times.  State is kept per repository, so
;; notes in different repositories are synced independently.
;;
;; A sync commits first and only then merges the upstream branch, so local
;; changes are always safely committed before anything touches them.  If the
;; merge conflicts, syncing stops with a warning until you have resolved it;
;; conflict markers are never committed.  Git runs in the background and does
;; not block Emacs.
;;
;; Only files below `org-directory' trigger a sync, unless you change
;; `org-sync-mode-directories'.  But note that the *whole* repository is then
;; committed, not just the file you saved.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defvar org-directory)                  ; Org is not loaded just for this.

;;;; Options

(defgroup org-sync-mode nil
  "Automatically sync Org notes with Git."
  :group 'org
  :prefix "org-sync-mode-")

(defcustom org-sync-mode-directories 'org-directory
  "Directories whose Org files are synced automatically.
This is either a list of directories, or the symbol `org-directory' for the
directory that the variable of that name specifies, along with any
`org-sync-mode-startup-directories'.  Saving an Org file elsewhere does not
trigger a sync.

If this is t, saving any Org file inside any Git repository triggers a sync
of that repository, including for example the README of a project.

Note that a sync always commits the whole repository containing the file,
even if only a subdirectory of it is listed here."
  :type '(choice (const :tag "The value of `org-directory'" org-directory)
                 (repeat :tag "These directories" directory)
                 (const :tag "Any Git repository" t)))

(defcustom org-sync-mode-startup-directories nil
  "Directories whose Git repositories are synced when Emacs starts.
If nil, use the directories that `org-sync-mode-directories' specifies, or
`org-directory' if that is t.  Directories that do not exist or are not
inside a Git repository are ignored."
  :type '(repeat directory))

(defcustom org-sync-mode-wait-seconds 60
  "Number of seconds to wait after the last save before syncing."
  :type 'number)

(defcustom org-sync-mode-save-threshold 5
  "Number of saves that triggers a sync without waiting any longer.
If nil, always wait for `org-sync-mode-wait-seconds'."
  :type '(choice (const :tag "Never" nil) integer))

(defcustom org-sync-mode-auto-pull nil
  "If non-nil, merge the upstream branch after committing.
If the merge conflicts, syncing stops until the conflict is resolved.

While `org-sync-mode' is enabled this also syncs regularly, even if you do
not save anything: every five times `org-sync-mode-wait-seconds', but at most
once a minute.  Repositories with unsaved edits are skipped until you save."
  :type 'boolean)

(defcustom org-sync-mode-auto-push nil
  "If non-nil, push whenever there are commits the upstream lacks."
  :type 'boolean)

(defcustom org-sync-mode-commit-message nil
  "Commit message to use for automatic commits.
If nil, describe the changed files, e.g. \"edit: work\" for work.org."
  :type '(choice (const :tag "Describe the changed files" nil)
                 (string :tag "Fixed message")))

(defcustom org-sync-mode-network-timeout 120
  "Seconds after which a fetch or push is given up on."
  :type 'number)

(defconst org-sync-mode--pull-factor 5
  "How many times `org-sync-mode-wait-seconds' to wait between regular pulls.")

(defconst org-sync-mode--min-pull-interval 60
  "Minimum number of seconds between regular pulls.")

(defconst org-sync-mode--summary-length 50
  "Recommended maximum length of a Git commit summary line.")

;;;; State

(cl-defstruct (org-sync-mode--repo (:constructor org-sync-mode--repo-create)
                                   (:copier nil))
  "Sync state of one repository."
  root          ; Top-level directory, absolute, with a trailing slash.
  (saves 0)     ; Number of saves since the last sync started.
  timer         ; Pending debounce timer.
  unsynced      ; Non-nil if there was a save that is not yet committed.
  running       ; Non-nil while a sync is in progress.
  queued        ; Non-nil if another sync should follow the running one.
  process       ; The current Git process.
  network       ; Non-nil if that process talks to a remote.
  verbose       ; Non-nil to report even if there was nothing to do.
  auto          ; Non-nil if this is synced automatically, not just on demand.
  regular       ; Non-nil if the running sync is merely a regular pull.
  problem       ; Why the last sync was cut short, or nil if it was not.
  blocked       ; Non-nil if the last sync ended with a warning.
  git-dir       ; The repository's Git directory.
  done)         ; What this sync did so far, most recent first.

(defvar org-sync-mode--repos (make-hash-table :test 'equal)
  "Hash table mapping top-level directories to `org-sync-mode--repo's.")

(defvar org-sync-mode--pull-timer nil
  "Timer for the next regular pull.")

(defvar org-sync-mode--exiting nil
  "Non-nil while Emacs exits.
Git then runs synchronously, and steps that need the network are skipped.")

(defvar org-sync-mode--hint-shown nil
  "Non-nil if the user was told that a file is outside of `org-directory'.")

(defconst org-sync-mode--log-buffer "*org-sync-mode-log*"
  "Name of the buffer that Git's output is logged to.")

(defconst org-sync-mode--pathspec
  '("." ":(exclude,glob)**/.#*" ":(exclude,glob)**/#*#" ":(exclude,glob)**/*~")
  "What to stage: everything but Emacs's lock, auto-save and backup files.")

(defun org-sync-mode--find-root (file)
  "Return the top-level directory of the Git repository containing FILE.
Symlinks are followed.  Return nil if there is none or FILE is remote."
  (unless (file-remote-p file)
    (when-let ((root (locate-dominating-file (file-truename file) ".git")))
      (file-name-as-directory (expand-file-name root)))))

(defun org-sync-mode--get-repo (root)
  "Return the state of the repository at ROOT, creating it if necessary."
  (or (gethash root org-sync-mode--repos)
      (puthash root (org-sync-mode--repo-create :root root)
               org-sync-mode--repos)))

(defun org-sync-mode--cancel-timer (repo)
  "Cancel the pending debounce timer of REPO, if any."
  (when (org-sync-mode--repo-timer repo)
    (cancel-timer (org-sync-mode--repo-timer repo))
    (setf (org-sync-mode--repo-timer repo) nil)))

;;;; Running Git

(defun org-sync-mode--log (repo args code output)
  "Log that Git was run in REPO with ARGS and exited with CODE and OUTPUT."
  (with-current-buffer (get-buffer-create org-sync-mode--log-buffer)
    (unless (derived-mode-p 'special-mode)
      (special-mode))
    (let ((inhibit-read-only t))
      (save-excursion
        (goto-char (point-max))
        (insert (format-time-string "%F %T ")
                (abbreviate-file-name (org-sync-mode--repo-root repo))
                (format " [%s] git %s\n" code (string-join args " "))
                ;; Some commands separate file names with NUL.
                (subst-char-in-string ?\0 ?\s output))
        (unless (bolp) (insert "\n"))
        ;; Drop the oldest entries so that the log cannot grow forever.
        (when (> (buffer-size) 200000)
          (goto-char (- (point-max) 100000))
          (delete-region (point-min) (line-beginning-position)))))))

(defun org-sync-mode--git (repo args callback &optional network)
  "Run Git with ARGS in REPO, then call CALLBACK with exit code and output.
NETWORK non-nil means that the command talks to a remote.  It is then
interrupted after `org-sync-mode-network-timeout' seconds.  If Git cannot be
run at all the exit code is -1."
  (let* ((default-directory (org-sync-mode--repo-root repo))
         ;; Nobody is there to answer a prompt, so fail instead of hanging.
         (process-environment (cons "GIT_TERMINAL_PROMPT=0"
                                    process-environment))
         (args (append '("-c" "core.quotePath=false") args))
         (buffer (generate-new-buffer " *org-sync-mode-git*"))
         (finish
          (lambda (code)
            (let ((output (with-current-buffer buffer (buffer-string))))
              (kill-buffer buffer)
              (setf (org-sync-mode--repo-process repo) nil)
              (org-sync-mode--log repo (cddr args) code output)
              (condition-case err
                  (funcall callback code output)
                (error (org-sync-mode--finish
                        repo (error-message-string err))))))))
    (condition-case err
        (if org-sync-mode--exiting
            (let* ((coding-system-for-read 'utf-8)
                   (coding-system-for-write 'utf-8)
                   (code (apply #'call-process "git" nil buffer nil args)))
              (funcall finish (if (integerp code) code -1)))
          (let* ((timer nil)
                 (process
                  (make-process
                   :name "org-sync-mode-git"
                   :buffer buffer
                   :command (cons "git" args)
                   :connection-type 'pipe
                   :coding 'utf-8
                   :noquery t
                   :sentinel
                   (lambda (process _event)
                     (unless (process-live-p process)
                       (when timer (cancel-timer timer))
                       (funcall finish (process-exit-status process)))))))
            (setf (org-sync-mode--repo-process repo) process
                  (org-sync-mode--repo-network repo) network)
            (when network
              (setq timer
                    (run-with-timer
                     org-sync-mode-network-timeout nil
                     (lambda ()
                       (when (process-live-p process)
                         (with-current-buffer buffer
                           (goto-char (point-max))
                           (insert "\nTimed out\n"))
                         (interrupt-process process))))))
            ;; Hooks and the like must not wait for input either.
            (ignore-errors (process-send-eof process))))
      (file-error
       (with-current-buffer buffer (insert (error-message-string err)))
       (funcall finish -1)))))

(defun org-sync-mode--error-text (output)
  "Return the most relevant line of Git's OUTPUT for an error message."
  (let ((lines (split-string output "\n" t "[ \t\r]+")))
    (or (seq-find (lambda (line) (string-match-p "\\`\\(fatal\\|error\\):" line))
                  lines)
        (car (last lines))
        "unknown error")))

;;;; Commit messages

(defun org-sync-mode--parse-changes (output)
  "Return the changes in OUTPUT as a list of (TYPE . FILE).
OUTPUT is that of \"git diff --name-status --no-renames -z\".  TYPE is
\"new\", \"edit\" or \"deleted\"."
  (let ((start 0) changes)
    ;; Matching, rather than splitting, skips any warnings Git printed.
    (while (string-match "\\([A-Z]\\)\0\\([^\0]+\\)\0" output start)
      (setq start (match-end 0))
      (push (cons (pcase (match-string 1 output)
                    ("A" "new")
                    ("D" "deleted")
                    (_ "edit"))
                  (match-string 2 output))
            changes))
    (nreverse changes)))

(defun org-sync-mode--display-name (file)
  "Return a short name for FILE, without its directory or .org extension.
For a Denote file, such as 20240131T093000--my-title__tag.org, return the
title with spaces between words."
  (let ((name (file-name-nondirectory file)))
    (if (and (string-match-p
              "\\(?:\\`\\|@@\\)[0-9]\\{8\\}T[0-9]\\{6\\}\\(?:--\\|==\\|__\\|@@\\|\\.\\|\\'\\)"
              name)
             (string-match "--\\([^.]+?\\)\\(?:==\\|__\\|@@\\|\\.\\|\\'\\)" name))
        (subst-char-in-string ?- ?\s (match-string 1 name))
      (string-remove-suffix ".org" name))))

(defun org-sync-mode--describe-changes (changes)
  "Return a commit message describing CHANGES, a list of (TYPE . FILE).
The body lists the full file names if there are several files, or if the
summary had to be shortened."
  (if (= 1 (length changes))
      (let* ((file (cdar changes))
             (summary (format "%s: %s" (caar changes)
                              (org-sync-mode--display-name file))))
        (if (<= (length summary) org-sync-mode--summary-length)
            summary
          (format "%s...\n\n%s"
                  (substring summary 0 (- org-sync-mode--summary-length 3))
                  file)))
    (format "%s: multiple files\n\n%s"
            (string-join (cl-remove-if-not (lambda (type) (assoc type changes))
                                           '("new" "edit" "deleted"))
                         "/")
            (mapconcat (lambda (change)
                         (format "%s: %s" (car change) (cdr change)))
                       changes "\n"))))

;;;; The steps of a sync

(defun org-sync-mode--start (repo)
  "Start syncing REPO, or arrange for that if a sync is already running."
  (org-sync-mode--cancel-timer repo)
  (if (org-sync-mode--repo-running repo)
      (setf (org-sync-mode--repo-queued repo) t)
    (setf (org-sync-mode--repo-running repo) t
          (org-sync-mode--repo-saves repo) 0
          (org-sync-mode--repo-done repo) nil)
    (org-sync-mode--git
     repo '("rev-parse" "--absolute-git-dir")
     (lambda (code output)
       (if (/= code 0)
           (org-sync-mode--finish repo (org-sync-mode--error-text output))
         (setf (org-sync-mode--repo-git-dir repo)
               (car (last (split-string output "\n" t))))
         (org-sync-mode--commit repo))))))

(defun org-sync-mode--finish (repo &optional problem)
  "End the running sync of REPO and report what happened.
PROBLEM is a string describing why the sync was cut short, if it was."
  (let ((name (abbreviate-file-name (org-sync-mode--repo-root repo)))
        (done (string-join (reverse (org-sync-mode--repo-done repo)) ", ")))
    (cond
     ;; Being offline for a while should not lead to a message every time.
     ((and problem
           (string-empty-p done)
           (org-sync-mode--repo-regular repo)
           (not (org-sync-mode--repo-verbose repo))
           (equal problem (org-sync-mode--repo-problem repo))))
     (problem
      (message "org-sync: %s: %s%s (see %s)" name
               (if (string-empty-p done) "" (concat done ", but "))
               problem org-sync-mode--log-buffer))
     ((not (string-empty-p done))
      (message "org-sync: %s: %s" name done))
     ((org-sync-mode--repo-verbose repo)
      (message "org-sync: %s: nothing to do" name))))
  (setf (org-sync-mode--repo-running repo) nil
        (org-sync-mode--repo-verbose repo) nil
        (org-sync-mode--repo-regular repo) nil
        (org-sync-mode--repo-problem repo) problem
        (org-sync-mode--repo-blocked repo) nil)
  (when (org-sync-mode--repo-queued repo)
    (setf (org-sync-mode--repo-queued repo) nil)
    (org-sync-mode--start repo)))

(defun org-sync-mode--block (repo reason)
  "End the running sync of REPO and warn that it is blocked because of REASON."
  ;; Regular pulls must not nag someone who is busy resolving a conflict.
  (let ((known (and (org-sync-mode--repo-regular repo)
                    (not (org-sync-mode--repo-verbose repo))
                    (org-sync-mode--repo-blocked repo))))
    (org-sync-mode--finish repo (concat "not syncing: " reason))
    (setf (org-sync-mode--repo-blocked repo) t)
    (unless (or known org-sync-mode--exiting)
      (display-warning
       'org-sync-mode
       (format "Sync stopped for %s: %s.
Syncing resumes once you resolve this and commit the result (or abort the
operation)."
               (abbreviate-file-name (org-sync-mode--repo-root repo))
               reason)))))

(defun org-sync-mode--conflicts (status)
  "Return the files with unresolved conflicts in STATUS.
STATUS is the output of \"git status --porcelain=v2\"."
  (cl-loop for line in (split-string status "\n" t)
           when (string-match "\\`u \\(?:[^ ]+ \\)\\{9\\}\\(.+\\)" line)
           collect (match-string 1 line)))

(defun org-sync-mode--operation-in-progress (repo)
  "Return a description of the Git operation in progress in REPO, or nil."
  (cl-loop for (file . description)
           in '(("MERGE_HEAD" . "a merge") ("rebase-merge" . "a rebase")
                ("rebase-apply" . "a rebase") ("BISECT_LOG" . "a bisection")
                ("CHERRY_PICK_HEAD" . "a cherry-pick")
                ("REVERT_HEAD" . "a revert"))
           when (file-exists-p
                 (expand-file-name file (org-sync-mode--repo-git-dir repo)))
           return description))

(defun org-sync-mode--status (repo callback)
  "Call CALLBACK with the state of REPO if it is fit to be synced.
CALLBACK receives a plist with the keys `:upstream', the name of the
upstream branch or nil, and `:ahead' and `:behind', which are nil if the
upstream branch does not exist yet.  If REPO is in the middle of something
that a sync would interfere with, finish the sync instead."
  (org-sync-mode--git
   repo '("status" "--porcelain=v2" "--branch" "--untracked-files=no")
   (lambda (code output)
     (let ((operation (org-sync-mode--operation-in-progress repo))
           (conflicts (org-sync-mode--conflicts output)))
       (cond
        ((/= code 0)
         (org-sync-mode--finish repo (org-sync-mode--error-text output)))
        ((or operation conflicts)
         (org-sync-mode--block
          repo (string-join
                (delq nil
                      (list (and operation
                                 (format "%s is still in progress" operation))
                            (and conflicts
                                 (format "unresolved conflicts in %s"
                                         (string-join conflicts ", ")))))
                ", ")))
        ((string-match-p "^# branch\\.head (detached)$" output)
         (org-sync-mode--finish repo "not syncing while HEAD is detached"))
        (t
         (funcall
          callback
          (append
           (when (string-match "^# branch\\.upstream \\(.+\\)$" output)
             (list :upstream (match-string 1 output)))
           (when (string-match "^# branch\\.ab \\+\\([0-9]+\\) -\\([0-9]+\\)$"
                               output)
             (list :ahead (string-to-number (match-string 1 output))
                   :behind (string-to-number (match-string 2 output))))))))))))

(defun org-sync-mode--commit (repo)
  "Commit everything in REPO, then go on to pull."
  (org-sync-mode--status
   repo
   (lambda (_status)
     ;; Saves from here on may miss this commit and count as unsynced again.
     (setf (org-sync-mode--repo-unsynced repo) nil)
     (cl-flet ((fail (output)
                 (setf (org-sync-mode--repo-unsynced repo) t)
                 (org-sync-mode--finish
                  repo (concat "commit failed: "
                               (org-sync-mode--error-text output)))))
       (org-sync-mode--git
        repo `("add" "--all" "--" ,@org-sync-mode--pathspec)
        (lambda (code output)
          (if (/= code 0)
              (fail output)
            (org-sync-mode--git
             repo '("diff" "--cached" "--name-status" "--no-renames" "-z")
             (lambda (code output)
               (let ((changes (org-sync-mode--parse-changes output)))
                 (cond
                  ((/= code 0) (fail output))
                  ((null changes) (org-sync-mode--pull repo))
                  (t
                   (org-sync-mode--git
                    repo (list "commit" "-m"
                               (or org-sync-mode-commit-message
                                   (org-sync-mode--describe-changes changes)))
                    (lambda (code output)
                      (if (/= code 0)
                          (fail output)
                        (push "committed" (org-sync-mode--repo-done repo))
                        (org-sync-mode--pull repo))))))))))))))))

(defun org-sync-mode--pull (repo)
  "Fetch and merge the upstream branch of REPO if desired, then push."
  (cond
   (org-sync-mode--exiting (org-sync-mode--finish repo))
   ((not org-sync-mode-auto-pull) (org-sync-mode--push repo))
   (t
    (org-sync-mode--status
     repo
     (lambda (status)
       (if (not (plist-get status :upstream))
           (org-sync-mode--push repo)
         (org-sync-mode--git
          repo '("fetch")
          (lambda (code output)
            (if (/= code 0)
                (org-sync-mode--finish
                 repo (concat "fetch failed: "
                              (org-sync-mode--error-text output)))
              (org-sync-mode--merge repo)))
          'network)))))))

(defun org-sync-mode--merge (repo)
  "Merge the already fetched upstream branch of REPO, then push."
  ;; This checks the status again because the user may have started a merge of
  ;; their own during the fetch.
  (org-sync-mode--status
   repo
   (lambda (status)
     (if (zerop (or (plist-get status :behind) 0))
         (org-sync-mode--push repo)
       (org-sync-mode--git
        repo '("merge" "--ff" "--no-edit" "@{upstream}")
        (lambda (code output)
          ;; Even if the merge conflicts, show what is in the files now.
          (org-sync-mode--revert-buffers repo)
          (cond
           ((= code 0)
            (push "pulled" (org-sync-mode--repo-done repo))
            (org-sync-mode--push repo))
           (t
            ;; If this left an unfinished merge behind, warn about that.
            (org-sync-mode--status
             repo
             (lambda (_status)
               (org-sync-mode--finish
                repo (concat "merge failed: "
                             (org-sync-mode--error-text output)))))))))))))

(defun org-sync-mode--push (repo)
  "Push REPO if desired and necessary, then finish the sync."
  (if (or org-sync-mode--exiting (not org-sync-mode-auto-push))
      (org-sync-mode--finish repo)
    (cl-flet ((push-now ()
                (org-sync-mode--git
                 repo '("push")
                 (lambda (code output)
                   (if (/= code 0)
                       (org-sync-mode--finish
                        repo (concat "push failed: "
                                     (org-sync-mode--error-text output)))
                     (push "pushed" (org-sync-mode--repo-done repo))
                     (org-sync-mode--finish repo)))
                 'network)))
      (org-sync-mode--status
       repo
       (lambda (status)
         (cond
          ((eql (plist-get status :ahead) 0)
           (org-sync-mode--finish repo))
          ((plist-get status :upstream)
           (push-now))
          (t
           ;; Without an upstream, pushing works if `push.autoSetupRemote' is
           ;; set, and otherwise fails with instructions.  But if there is no
           ;; remote whatsoever this is simply a local repository.
           (org-sync-mode--git
            repo '("remote")
            (lambda (_code output)
              (if (string-empty-p (string-trim output))
                  (org-sync-mode--finish repo)
                (push-now)))))))))))

(defun org-sync-mode--buffers (repo)
  "Return all buffers that visit files of REPO."
  (seq-filter (lambda (buffer)
                (when-let ((file (buffer-file-name buffer)))
                  (and (not (file-remote-p file))
                       (string-prefix-p (org-sync-mode--repo-root repo)
                                        (file-truename file)))))
              (buffer-list)))

(defun org-sync-mode--revert-buffers (repo)
  "Revert unmodified buffers visiting files of REPO that changed on disk."
  (dolist (buffer (org-sync-mode--buffers repo))
    (with-current-buffer buffer
      (when (and (not (buffer-modified-p))
                 (file-exists-p buffer-file-name)
                 (not (verify-visited-file-modtime buffer)))
        (with-demoted-errors "org-sync: Could not revert buffer: %S"
          (revert-buffer t t t))))))

;;;; Entry points

(defvar org-sync-mode)                  ; Defined by the minor mode below.

(defun org-sync-mode--wanted-p (file)
  "Return non-nil if saving FILE should trigger a sync.
See `org-sync-mode-directories'."
  (or (eq org-sync-mode-directories t)
      (let ((file (file-truename file)))
        (seq-some (lambda (dir)
                    (and (not (file-remote-p dir))
                         (file-in-directory-p file dir)))
                  (if (eq org-sync-mode-directories 'org-directory)
                      (cons org-directory org-sync-mode-startup-directories)
                    org-sync-mode-directories)))))

(defun org-sync-mode-after-save ()
  "Schedule a sync if the current buffer visits an Org file in a repository.
This is meant for `after-save-hook'."
  (when-let ((file (and (derived-mode-p 'org-mode) buffer-file-name))
             (root (org-sync-mode--find-root file)))
    (if (not (org-sync-mode--wanted-p file))
        ;; Someone who keeps notes elsewhere should not have to find out the
        ;; hard way that they are not synced, but once is enough.
        (when (and (eq org-sync-mode-directories 'org-directory)
                   (not org-sync-mode--hint-shown))
          (setq org-sync-mode--hint-shown t)
          (message "org-sync: not syncing %s, which is outside of %s; \
see `org-sync-mode-directories'"
                   (abbreviate-file-name file)
                   (abbreviate-file-name org-directory)))
      (let ((repo (org-sync-mode--get-repo root)))
        (setf (org-sync-mode--repo-unsynced repo) t
              (org-sync-mode--repo-auto repo) t)
        (cl-incf (org-sync-mode--repo-saves repo))
        (if (and org-sync-mode-save-threshold
                 (>= (org-sync-mode--repo-saves repo)
                     org-sync-mode-save-threshold))
            (org-sync-mode--start repo)
          (org-sync-mode--cancel-timer repo)
          (setf (org-sync-mode--repo-timer repo)
                (run-with-timer org-sync-mode-wait-seconds nil
                                #'org-sync-mode--start repo)))))))

;;;###autoload
(defun org-sync-mode-sync (directory)
  "Sync the Git repository containing DIRECTORY now, in the background.
Interactively, sync the repository of the current buffer.  This works
regardless of whether `org-sync-mode' is enabled, but like automatic syncs it
only pulls and pushes if `org-sync-mode-auto-pull' and
`org-sync-mode-auto-push' say so."
  (interactive (list (or buffer-file-name default-directory)))
  (let ((root (org-sync-mode--find-root directory)))
    (unless root
      (user-error "Not in a local Git repository: %s" directory))
    (let ((repo (org-sync-mode--get-repo root)))
      (setf (org-sync-mode--repo-verbose repo) t)
      (org-sync-mode--start repo))))

(defun org-sync-mode--commit-before-exit ()
  "Commit everything that was saved but not committed yet.
This is meant for `kill-emacs-hook'.  It never uses the network, so that
exiting is quick; the commits are pushed by the next sync."
  (let ((org-sync-mode--exiting t))
    (dolist (repo (hash-table-values org-sync-mode--repos))
      (with-demoted-errors "org-sync: Error while exiting: %S"
        (org-sync-mode--cancel-timer repo)
        (let ((process (org-sync-mode--repo-process repo))
              (deadline (+ (float-time) 10)))
          ;; Do not check whether the process is live: it may have exited
          ;; already without its sentinel having had a chance to run.
          (when (org-sync-mode--repo-running repo)
            (if (and process (org-sync-mode--repo-network repo))
                (progn
                  (set-process-sentinel process #'ignore)
                  (delete-process process)
                  (setf (org-sync-mode--repo-running repo) nil))
              ;; Let local steps complete, as interrupting them could leave a
              ;; lock file or a half-finished merge behind.
              (while (and (org-sync-mode--repo-running repo)
                          (< (float-time) deadline))
                (accept-process-output nil 0.05)))))
        (when (and (org-sync-mode--repo-unsynced repo)
                   (not (org-sync-mode--repo-running repo)))
          (org-sync-mode--start repo))))))

(defun org-sync-mode--startup-roots ()
  "Return the distinct repositories to sync when Emacs starts."
  (let ((dirs (cond
               (org-sync-mode-startup-directories)
               ((consp org-sync-mode-directories) org-sync-mode-directories)
               (t
                ;; The user's value may not be in effect until Org is loaded.
                (require 'org)
                (list org-directory)))))
    (delete-dups
     (delq nil (mapcar (lambda (dir)
                         (and (not (file-remote-p dir))
                              (file-directory-p dir)
                              (org-sync-mode--find-root dir)))
                       dirs)))))

(defun org-sync-mode--startup-sync ()
  "Sync the repositories in `org-sync-mode-startup-directories'.
Also schedule the first regular pull.  Errors are reported as messages so
they cannot interrupt Emacs startup."
  ;; The mode may have been turned off again since this was scheduled.
  (when org-sync-mode
    (org-sync-mode--schedule-pull)
    (with-demoted-errors "org-sync: Startup sync failed: %S"
      (dolist (root (org-sync-mode--startup-roots))
        (let ((repo (org-sync-mode--get-repo root)))
          (setf (org-sync-mode--repo-auto repo) t)
          (org-sync-mode--start repo))))))

(defun org-sync-mode--cancel-pull ()
  "Cancel the next regular pull, if one is scheduled."
  (when org-sync-mode--pull-timer
    (cancel-timer org-sync-mode--pull-timer)
    (setq org-sync-mode--pull-timer nil)))

(defun org-sync-mode--schedule-pull ()
  "Schedule the next regular pull, replacing any that is scheduled already.
This does not use a repeating timer so that changes to
`org-sync-mode-wait-seconds' take effect."
  (org-sync-mode--cancel-pull)
  (setq org-sync-mode--pull-timer
        (run-with-timer (max org-sync-mode--min-pull-interval
                             (* org-sync-mode--pull-factor
                                org-sync-mode-wait-seconds))
                        nil #'org-sync-mode--regular-pull)))

(defun org-sync-mode--regular-pull ()
  "Sync all automatically synced repositories if pulling is enabled.
Then do so again after a while.  This is a complete sync, because local
changes have to be committed before merging."
  (org-sync-mode--schedule-pull)
  (when org-sync-mode-auto-pull
    (dolist (repo (hash-table-values org-sync-mode--repos))
      (with-demoted-errors "org-sync: Regular pull failed: %S"
        (unless (or (not (org-sync-mode--repo-auto repo))
                    ;; A sync is running, or will after the last save.
                    (org-sync-mode--repo-running repo)
                    (org-sync-mode--repo-timer repo)
                    ;; Do not change files under someone who is editing them.
                    ;; Saving leads to a sync anyway.
                    (seq-some #'buffer-modified-p
                              (org-sync-mode--buffers repo)))
          (setf (org-sync-mode--repo-regular repo) t)
          (org-sync-mode--start repo))))))

(defun org-sync-mode--schedule-startup-sync ()
  "Arrange for `org-sync-mode--startup-sync' to run once init is done.
Waiting until then means settings made after the mode is enabled still apply."
  (if after-init-time
      ;; Init is already over, e.g. a package manager such as Elpaca loaded
      ;; us asynchronously, so `emacs-startup-hook' may never run again.
      (run-with-timer 0 nil #'org-sync-mode--startup-sync)
    (add-hook 'emacs-startup-hook #'org-sync-mode--startup-sync)))

;;;###autoload
(define-minor-mode org-sync-mode
  "Global minor mode to automatically sync Org notes with Git.
Saving an Org file inside a Git repository commits that repository after a
short delay, and optionally pulls and pushes.  This also happens as soon as
Emacs has started, or right away if the mode is enabled later, and regularly
from then on if `org-sync-mode-auto-pull' is non-nil.
See the customization group `org-sync-mode', in particular
`org-sync-mode-directories'."
  :lighter " OrgSync"
  :global t
  (if org-sync-mode
      (progn
        (add-hook 'after-save-hook #'org-sync-mode-after-save)
        (add-hook 'kill-emacs-hook #'org-sync-mode--commit-before-exit)
        (unless (executable-find "git")
          (message "org-sync: cannot find git, so nothing will be synced"))
        (org-sync-mode--schedule-startup-sync))
    (remove-hook 'after-save-hook #'org-sync-mode-after-save)
    (remove-hook 'kill-emacs-hook #'org-sync-mode--commit-before-exit)
    (org-sync-mode--cancel-pull)
    ;; A sync that is already running is left to complete.
    (dolist (repo (hash-table-values org-sync-mode--repos))
      (org-sync-mode--cancel-timer repo)
      (setf (org-sync-mode--repo-saves repo) 0
            (org-sync-mode--repo-unsynced repo) nil
            (org-sync-mode--repo-auto repo) nil
            (org-sync-mode--repo-queued repo) nil))))

(provide 'org-sync-mode)
;;; org-sync-mode.el ends here
