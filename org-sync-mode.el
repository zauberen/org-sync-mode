;;; org-sync-mode.el --- Automatically sync Org notes with Git -*- lexical-binding: t; -*-

;; Author: zauberen
;; Keywords: org, git, sync
;; Version: 0.1.0

;;; Commentary:
;; This package automatically commits and syncs Org-mode notes to a Git repository
;; when Emacs starts and on save.
;; It includes debouncing to prevent commit spam.
;;
;; State (save counts and timers) is tracked per Git repo root, so multiple
;; org files in different repos are handled independently.

;;; Code:

(require 'cl-lib)
(require 'org)

(defgroup org-sync-mode nil
  "Settings for org-sync-mode."
  :group 'org)

(defcustom org-sync-mode-wait-seconds 60
  "Number of seconds to wait after a save before committing."
  :type 'integer
  :group 'org-sync-mode)

(defcustom org-sync-mode-auto-push nil
  "If non-nil, automatically push when syncing.
This includes earlier commits that have not been pushed yet."
  :type 'boolean
  :group 'org-sync-mode)

(defcustom org-sync-mode-auto-pull nil
  "If non-nil, automatically pull before committing."
  :type 'boolean
  :group 'org-sync-mode)

(defcustom org-sync-mode-commit-message nil
  "Commit message to use for automatic commits.
If nil, describe the changed files, e.g. \"edit: work\" for work.org."
  :type '(choice (const :tag "Describe the changed files" nil)
                 (string :tag "Fixed message"))
  :group 'org-sync-mode)

(defcustom org-sync-mode-save-threshold 5
  "Number of saves to trigger an immediate sync regardless of timer."
  :type 'integer
  :group 'org-sync-mode)

(defcustom org-sync-mode-startup-directories nil
  "Directories whose Git repos are synced when Emacs starts.
If nil, use `org-directory'.  Directories that do not exist or are not
inside a Git repo are ignored."
  :type '(repeat directory)
  :group 'org-sync-mode)

(defconst org-sync-mode--summary-length 50
  "Recommended maximum length of a Git commit summary line.")

;; Defined by `define-minor-mode' below; declared here for the byte-compiler.
(defvar org-sync-mode)

;; Per-repo state, keyed by repo root directory string.
(defvar org-sync-mode--save-counts (make-hash-table :test 'equal)
  "Hash table mapping repo root directories to save counts since last sync.")

(defvar org-sync-mode--timers (make-hash-table :test 'equal)
  "Hash table mapping repo root directories to their debounce timers.")

(defun org-sync-mode--git-run (dir &rest args)
  "Run git with ARGS in DIR.  Returns the exit code (integer)."
  (let ((default-directory dir))
    (apply #'call-process "git" nil nil nil args)))

(defun org-sync-mode--get-repo-root (dir)
  "Return the absolute git repo root for DIR, or nil if not in a git repo."
  (let ((default-directory dir))
    (with-temp-buffer
      (when (= 0 (call-process "git" nil t nil "rev-parse" "--show-toplevel"))
        (let ((root (string-trim (buffer-string))))
          (when (file-directory-p root)
            root))))))

(defun org-sync-mode--cancel-timer (repo-root)
  "Cancel any pending debounce timer for REPO-ROOT."
  (when-let ((timer (gethash repo-root org-sync-mode--timers)))
    (cancel-timer timer))
  (remhash repo-root org-sync-mode--timers))

(defun org-sync-mode--git-lines (dir &rest args)
  "Run git with ARGS in DIR and return its output as a list of lines."
  (let ((default-directory dir))
    (with-temp-buffer
      (apply #'call-process "git" nil '(t nil) nil args)
      (split-string (buffer-string) "\n" t))))

(defun org-sync-mode--blocked-reason (repo-root)
  "Return a string saying why REPO-ROOT is unsafe to commit, or nil if it is safe.
Committing with unresolved conflicts would record the conflict markers,
and committing during a merge or rebase would interfere with it."
  (let ((conflicts (org-sync-mode--git-lines
                    repo-root "-c" "core.quotePath=false"
                    "diff" "--name-only" "--diff-filter=U"))
        (git-dir (expand-file-name
                  (or (car (org-sync-mode--git-lines repo-root "rev-parse" "--git-dir"))
                      ".git")
                  repo-root)))
    (cond
     (conflicts
      (format "unresolved conflicts in %s" (string-join conflicts ", ")))
     ((cl-some (lambda (name) (file-exists-p (expand-file-name name git-dir)))
               '("MERGE_HEAD" "CHERRY_PICK_HEAD" "REVERT_HEAD"
                 "rebase-merge" "rebase-apply"))
      "a merge or rebase is still in progress"))))

(defun org-sync-mode--safe-to-commit-p (repo-root)
  "Return non-nil if REPO-ROOT can be committed, otherwise warn and return nil."
  (let ((reason (org-sync-mode--blocked-reason repo-root)))
    (when reason
      (display-warning
       'org-sync-mode
       (format "Sync stopped for %s: %s.
Nothing was committed or pushed.  Syncing resumes once you resolve this and
commit the result (or abort the merge or rebase)."
               repo-root reason)))
    (not reason)))

(defun org-sync-mode--pull (repo-root)
  "Pull in REPO-ROOT, reporting the result."
  (if (= 0 (org-sync-mode--git-run repo-root "pull"))
      (message "Org-sync-mode: Pulled latest changes.")
    (message "Org-sync-mode: WARNING - git pull failed for %s." repo-root)))

(defun org-sync-mode--staged-changes (repo-root)
  "Return the staged changes in REPO-ROOT as a list of (TYPE . FILE).
TYPE is \"new\", \"edit\" or \"deleted\", and FILE is relative to REPO-ROOT.
A renamed file counts as one deleted file and one new file."
  (let* ((default-directory repo-root)
         (coding-system-for-read 'utf-8)
         ;; With -z the output is STATUS NUL FILE NUL, with FILE unquoted.
         (fields (with-temp-buffer
                   (call-process "git" nil '(t nil) nil "diff" "--cached"
                                 "--name-status" "--no-renames" "-z")
                   (split-string (buffer-string) "\0" t))))
    (cl-loop for (status file) on fields by #'cddr
             collect (cons (pcase status
                             ("A" "new")
                             ("D" "deleted")
                             (_ "edit"))
                           file))))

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

(defun org-sync-mode--commit-message (repo-root)
  "Return the message for committing the staged changes in REPO-ROOT."
  (or org-sync-mode-commit-message
      (org-sync-mode--describe-changes
       (org-sync-mode--staged-changes repo-root))))

(defun org-sync-mode--commit (repo-root)
  "Commit any changes in REPO-ROOT.  Return non-nil if a commit was made."
  (org-sync-mode--git-run repo-root "add" ".")
  ;; Only commit if there are staged changes
  (cond
   ((= 0 (org-sync-mode--git-run repo-root "diff-index" "--quiet" "HEAD" "--"))
    (message "Org-sync-mode: No changes to commit.")
    nil)
   ((= 0 (let ((coding-system-for-write 'utf-8)) ; for non-ASCII file names
           (org-sync-mode--git-run repo-root "commit" "-m"
                                   (org-sync-mode--commit-message repo-root))))
    (message "Org-sync-mode: Committed changes.")
    t)
   (t
    (message "Org-sync-mode: WARNING - git commit failed for %s." repo-root)
    nil)))

(defun org-sync-mode--unpushed-p (repo-root)
  "Return non-nil if REPO-ROOT has commits its remote branch lacks.
This compares against the last known state of the remote, without network
access.  Return nil if the current branch has no remote branch."
  (org-sync-mode--git-lines repo-root "rev-list" "--max-count=1" "@{push}..HEAD"))

(defun org-sync-mode--push (repo-root)
  "Push in REPO-ROOT, reporting the result."
  (if (= 0 (org-sync-mode--git-run repo-root "push"))
      (message "Org-sync-mode: Pushed changes.")
    (message "Org-sync-mode: WARNING - git push failed for %s." repo-root)))

(defun org-sync-mode-sync (repo-root)
  "Perform the git sync operations for the repo at REPO-ROOT.
Stop with a warning, committing nothing, if the repo has unresolved
conflicts or a merge or rebase in progress.  If a pull fails for another
reason, such as being offline, still commit locally.

Safe to call from a timer — the directory is explicit, not inferred
from the current buffer."
  (message "Org-sync-mode: Starting sync for %s..." repo-root)
  (puthash repo-root 0 org-sync-mode--save-counts)
  (when (and (= 0 (org-sync-mode--git-run repo-root "rev-parse" "--is-inside-work-tree"))
             (org-sync-mode--safe-to-commit-p repo-root))
    (when org-sync-mode-auto-pull
      (org-sync-mode--pull repo-root))
    ;; Check again after pulling, whatever its exit code: an autostash can
    ;; leave conflicts behind even when the pull itself succeeds.
    (when (or (not org-sync-mode-auto-pull)
              (org-sync-mode--safe-to-commit-p repo-root))
      (let ((committed (org-sync-mode--commit repo-root)))
        ;; Also push commits left over from earlier, e.g. made while offline.
        (when (and org-sync-mode-auto-push
                   (or committed (org-sync-mode--unpushed-p repo-root)))
          (org-sync-mode--push repo-root)))))
  (org-sync-mode--cancel-timer repo-root))

(defun org-sync-mode-after-save ()
  "Hook function called after saving a buffer.
Only acts on org-mode buffers that belong to a Git repository."
  (when (and (derived-mode-p 'org-mode) (buffer-file-name))
    (let* ((file-dir  (file-name-directory (buffer-file-name)))
           (repo-root (org-sync-mode--get-repo-root file-dir)))
      (when repo-root
        (let ((count (1+ (gethash repo-root org-sync-mode--save-counts 0))))
          (puthash repo-root count org-sync-mode--save-counts)
          (if (>= count org-sync-mode-save-threshold)
              ;; Threshold hit — sync immediately, cancelling any pending timer.
              (progn
                (org-sync-mode--cancel-timer repo-root)
                (org-sync-mode-sync repo-root))
            ;; Otherwise restart the debounce timer for this repo.
            (org-sync-mode--cancel-timer repo-root)
            (puthash repo-root
                     (run-with-timer org-sync-mode-wait-seconds nil
                                     #'org-sync-mode-sync repo-root)
                     org-sync-mode--timers)))))))

(defun org-sync-mode--startup-repo-roots ()
  "Return the distinct Git repo roots to sync when Emacs starts."
  (let (roots)
    (dolist (dir (or org-sync-mode-startup-directories (list org-directory)))
      (let ((dir (file-name-as-directory (expand-file-name dir))))
        (when (file-directory-p dir)
          (when-let ((root (org-sync-mode--get-repo-root dir)))
            (cl-pushnew root roots :test #'equal)))))
    (nreverse roots)))

(defun org-sync-mode--startup-sync ()
  "Sync every repo in `org-sync-mode-startup-directories'.
Errors are reported as messages so they cannot interrupt Emacs startup."
  ;; The mode may have been turned off again since this was scheduled.
  (when org-sync-mode
    (with-demoted-errors "Org-sync-mode: Startup sync failed: %S"
      (mapc #'org-sync-mode-sync (org-sync-mode--startup-repo-roots)))))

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
  "Minor mode to automatically sync Org notes with Git.
Syncs as soon as Emacs has started (or right away, if the mode is
enabled later), and then after saves."
  :lighter " OrgSync"
  :global t
  (if org-sync-mode
      (progn
        (add-hook 'after-save-hook #'org-sync-mode-after-save)
        (org-sync-mode--schedule-startup-sync))
    (remove-hook 'after-save-hook #'org-sync-mode-after-save)
    ;; Cancel all pending timers and reset state on disable.
    (maphash (lambda (_root timer) (cancel-timer timer)) org-sync-mode--timers)
    (clrhash org-sync-mode--timers)
    (clrhash org-sync-mode--save-counts)))

(provide 'org-sync-mode)
;;; org-sync-mode.el ends here
