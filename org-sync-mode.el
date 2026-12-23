;;; org-sync-mode.el --- Automatically sync Org notes with Git -*- lexical-binding: t; -*-

;; Author: zauberen
;; URL: https://github.com/zauberen/org-sync-mode
;; Keywords: outlines, vc, convenience
;; Version: 0.2.0
;; Package-Requires: ((emacs "27.1"))

;;; Commentary:

;; `org-sync-mode' is a global minor mode that commits, and optionally
;; pulls and pushes, the Git repository containing an Org file some time
;; after you save that file.
;;
;; Saves are debounced: a sync runs once you have not saved anything in the
;; repository for `org-sync-mode-wait-seconds', or as soon as you have saved
;; `org-sync-mode-save-threshold' times.  State is kept per repository, so
;; notes in different repositories are synced independently.
;;
;; A sync commits first and only then merges the upstream branch, so local
;; changes are always safely committed before anything touches them.  If the
;; merge conflicts it is undone and reported; conflict markers never end up
;; in your notes.  Git runs in the background and does not block Emacs.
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
directory that the variable of that name specifies.  Saving an Org file
elsewhere does not trigger a sync.

If this is t, saving any Org file inside any Git repository triggers a sync
of that repository, including for example the README of a project.

Note that a sync always commits the whole repository containing the file,
even if only a subdirectory of it is listed here."
  :type '(choice (const :tag "The value of `org-directory'" org-directory)
                 (repeat :tag "These directories" directory)
                 (const :tag "Any Git repository" t)))

(defcustom org-sync-mode-wait-seconds 60
  "Number of seconds to wait after the last save before syncing."
  :type 'number)

(defcustom org-sync-mode-save-threshold 5
  "Number of saves that triggers a sync without waiting any longer.
If nil, always wait for `org-sync-mode-wait-seconds'."
  :type '(choice (const :tag "Never" nil) integer))

(defcustom org-sync-mode-auto-pull nil
  "If non-nil, merge the upstream branch after committing.
A merge that conflicts is undone, leaving the local commits in place."
  :type 'boolean)

(defcustom org-sync-mode-auto-push nil
  "If non-nil, push whenever there are commits the upstream lacks."
  :type 'boolean)

(defcustom org-sync-mode-commit-message "Auto-sync Org notes"
  "Commit message to use for automatic commits."
  :type 'string)

(defcustom org-sync-mode-network-timeout 120
  "Seconds after which a fetch or push is given up on."
  :type 'number)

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
  git-dir       ; The repository's Git directory.
  done)         ; What this sync did so far, most recent first.

(defvar org-sync-mode--repos (make-hash-table :test 'equal)
  "Hash table mapping top-level directories to `org-sync-mode--repo's.")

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
                output)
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
     (problem
      (message "org-sync: %s: %s%s (see %s)" name
               (if (string-empty-p done) "" (concat done ", but "))
               problem org-sync-mode--log-buffer))
     ((not (string-empty-p done))
      (message "org-sync: %s: %s" name done))
     ((org-sync-mode--repo-verbose repo)
      (message "org-sync: %s: nothing to do" name))))
  (setf (org-sync-mode--repo-running repo) nil
        (org-sync-mode--repo-verbose repo) nil)
  (when (org-sync-mode--repo-queued repo)
    (setf (org-sync-mode--repo-queued repo) nil)
    (org-sync-mode--start repo)))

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
     (let ((operation (org-sync-mode--operation-in-progress repo)))
       (cond
        ((/= code 0)
         (org-sync-mode--finish repo (org-sync-mode--error-text output)))
        (operation
         (org-sync-mode--finish
          repo (format "not syncing while %s is in progress" operation)))
        ((string-match-p "^u " output)
         (org-sync-mode--finish
          repo "not syncing while there are unresolved conflicts"))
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
             repo '("diff" "--cached" "--quiet")
             (lambda (code output)
               (pcase code
                 (0 (org-sync-mode--pull repo))
                 (1 (org-sync-mode--git
                     repo (list "commit" "-m" org-sync-mode-commit-message)
                     (lambda (code output)
                       (if (/= code 0)
                           (fail output)
                         (push "committed" (org-sync-mode--repo-done repo))
                         (org-sync-mode--pull repo)))))
                 (_ (fail output))))))))))))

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
  ;; their own during the fetch, which must not be aborted below.
  (org-sync-mode--status
   repo
   (lambda (status)
     (if (zerop (or (plist-get status :behind) 0))
         (org-sync-mode--push repo)
       (let ((buffers (seq-filter #'verify-visited-file-modtime
                                  (org-sync-mode--buffers repo))))
         (org-sync-mode--git
          repo '("merge" "--ff" "--no-edit" "@{upstream}")
          (lambda (code output)
            (cond
             ((= code 0)
              (push "pulled" (org-sync-mode--repo-done repo))
              (org-sync-mode--revert-buffers repo)
              (org-sync-mode--push repo))
             ((org-sync-mode--operation-in-progress repo)
              (org-sync-mode--abort-merge repo buffers))
             (t
              (org-sync-mode--finish
               repo (concat "merge failed: "
                            (org-sync-mode--error-text output))))))))))))

(defun org-sync-mode--abort-merge (repo buffers)
  "Undo the conflicting merge in REPO and report the conflicting files.
BUFFERS are the buffers that were in sync with their files before the merge."
  (org-sync-mode--git
   repo '("diff" "--name-only" "--diff-filter=U")
   (lambda (_code output)
     (let ((files (string-join (split-string output "\n" t) ", ")))
       (org-sync-mode--git
        repo '("merge" "--abort")
        (lambda (code output)
          (when (= code 0)
            ;; The files are back to what they were but have new timestamps.
            ;; Do not let Emacs mistake that for a change by someone else.
            (dolist (buffer buffers)
              (when (and (buffer-live-p buffer)
                         (file-exists-p (buffer-file-name buffer)))
                (with-current-buffer buffer
                  (set-visited-file-modtime)))))
          (org-sync-mode--finish
           repo
           (if (= code 0)
               (format "%s; merge undone, please merge by hand"
                       (if (string-empty-p files)
                           "merging upstream failed"
                         (concat "upstream changes conflict in " files)))
             (concat "could not undo a failed merge: "
                     (org-sync-mode--error-text output))))))))))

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

(defun org-sync-mode--wanted-p (file)
  "Return non-nil if saving FILE should trigger a sync.
See `org-sync-mode-directories'."
  (or (eq org-sync-mode-directories t)
      (let ((file (file-truename file)))
        (seq-some (lambda (dir)
                    (and (not (file-remote-p dir))
                         (file-in-directory-p file dir)))
                  (if (eq org-sync-mode-directories 'org-directory)
                      (list org-directory)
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
        (setf (org-sync-mode--repo-unsynced repo) t)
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

;;;###autoload
(define-minor-mode org-sync-mode
  "Global minor mode to automatically sync Org notes with Git.
Saving an Org file inside a Git repository commits that repository after a
short delay, and optionally pulls and pushes.  See the customization group
`org-sync-mode', in particular `org-sync-mode-directories'."
  :lighter " OrgSync"
  :global t
  (if org-sync-mode
      (progn
        (add-hook 'after-save-hook #'org-sync-mode-after-save)
        (add-hook 'kill-emacs-hook #'org-sync-mode--commit-before-exit)
        (unless (executable-find "git")
          (message "org-sync: cannot find git, so nothing will be synced")))
    (remove-hook 'after-save-hook #'org-sync-mode-after-save)
    (remove-hook 'kill-emacs-hook #'org-sync-mode--commit-before-exit)
    ;; A sync that is already running is left to complete.
    (dolist (repo (hash-table-values org-sync-mode--repos))
      (org-sync-mode--cancel-timer repo)
      (setf (org-sync-mode--repo-saves repo) 0
            (org-sync-mode--repo-unsynced repo) nil
            (org-sync-mode--repo-queued repo) nil))))

(provide 'org-sync-mode)
;;; org-sync-mode.el ends here
