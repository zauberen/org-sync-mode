;;; org-sync-mode-test.el --- Tests for org-sync-mode -*- lexical-binding: t; -*-

;;; Commentary:

;; These tests use real Git repositories in a temporary directory.  Run them
;; from the top-level directory with:
;;
;;   emacs -Q --batch -L . -l test/org-sync-mode-test.el \
;;     -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'org)
(require 'org-sync-mode)

(defvar org-sync-mode-test--dir nil "Temporary directory of the current test.")
(defvar org-sync-mode-test--messages nil "Messages of the current test.")

(defun org-sync-mode-test--sh (dir command)
  "Run shell COMMAND in DIR below the test directory and return its output.
Signal an error if it fails."
  (let ((default-directory
         (file-name-as-directory
          (expand-file-name dir org-sync-mode-test--dir))))
    (with-temp-buffer
      (unless (eql 0 (call-process "sh" nil t nil "-c" command))
        (error "Command failed: %s\n%s" command (buffer-string)))
      (string-trim (buffer-string)))))

(defun org-sync-mode-test--file (name)
  "Return the absolute name of file NAME below the test directory."
  (expand-file-name name org-sync-mode-test--dir))

(defmacro org-sync-mode-test--with-repos (&rest body)
  "Run BODY with clones \"a\" and \"b\" of the bare repository \"remote\".
Both contain a file \"n.org\"."
  (declare (indent 0) (debug t))
  `(let* ((org-sync-mode-test--dir
           (file-name-as-directory
            (file-truename (make-temp-file "org-sync-mode-test" t))))
          (org-sync-mode-test--messages nil)
          (process-environment
           (append (list "GIT_CONFIG_NOSYSTEM=1"
                         (concat "GIT_CONFIG_GLOBAL="
                                 org-sync-mode-test--dir "gitconfig"))
                   process-environment))
          (org-sync-mode--repos (make-hash-table :test 'equal))
          (org-sync-mode-directories t)
          (org-sync-mode-startup-directories nil)
          (org-sync-mode-commit-message nil)
          (org-sync-mode--hint-shown nil)
          (org-sync-mode-auto-pull t)
          (org-sync-mode-auto-push t)
          (org-sync-mode-wait-seconds 60)
          (org-sync-mode-save-threshold 5)
          (make-backup-files nil)
          (record (lambda (format &rest args)
                    (when format
                      (push (apply #'format-message format args)
                            org-sync-mode-test--messages)))))
     (unwind-protect
         (progn
           (org-sync-mode-test--sh
            "" "git config --global user.name Test
                git config --global user.email test@example.com
                git config --global init.defaultBranch main
                git init -q --bare remote
                git clone -q remote a 2>/dev/null
                printf '* One\\none\\n* Two\\ntwo\\n' > a/n.org
                cd a && git add . && git commit -qm init && git push -q
                cd .. && git clone -q remote b")
           (advice-add 'message :before record)
           ,@body)
       (advice-remove 'message record)
       (org-sync-mode -1)
       (dolist (buffer (buffer-list))
         (when (string-prefix-p org-sync-mode-test--dir
                                (or (buffer-file-name buffer) ""))
           (with-current-buffer buffer (set-buffer-modified-p nil))
           (kill-buffer buffer)))
       (delete-directory org-sync-mode-test--dir t))))

(defun org-sync-mode-test--repo (name)
  "Return the state of the repository called NAME."
  (org-sync-mode--get-repo
   (file-name-as-directory (org-sync-mode-test--file name))))

(defun org-sync-mode-test--wait (name)
  "Wait for the running sync of the repository called NAME."
  (let ((repo (org-sync-mode-test--repo name))
        (deadline (+ (float-time) 20)))
    (while (org-sync-mode--repo-running repo)
      (when (> (float-time) deadline)
        (error "Sync does not finish"))
      (accept-process-output nil 0.02))))

(defun org-sync-mode-test--sync (name)
  "Sync the repository called NAME and wait for that."
  (org-sync-mode-sync (org-sync-mode-test--file name))
  (org-sync-mode-test--wait name))

(defun org-sync-mode-test--said-p (regexp)
  "Return non-nil if there was a message matching REGEXP."
  (seq-some (lambda (message) (string-match-p regexp message))
            org-sync-mode-test--messages))

(defun org-sync-mode-test--edit (name text)
  "Append TEXT to file NAME in a buffer, save it, and return the buffer."
  (with-current-buffer (find-file-noselect (org-sync-mode-test--file name))
    (goto-char (point-max))
    (insert text)
    (save-buffer)
    (current-buffer)))

;;;; Scheduling

(ert-deftest org-sync-mode-test-debounce ()
  "Several saves lead to one commit after the delay."
  (org-sync-mode-test--with-repos
    (let ((org-sync-mode-wait-seconds 0.3))
      (org-sync-mode 1)
      (dotimes (_ 3) (org-sync-mode-test--edit "a/n.org" "x\n"))
      (should (equal (org-sync-mode-test--sh "a" "git rev-list --count HEAD")
                     "1"))
      (sleep-for 0.5)
      (org-sync-mode-test--wait "a")
      (should (equal (org-sync-mode-test--sh "a" "git rev-list --count HEAD")
                     "2"))
      (should (equal (org-sync-mode-test--sh "remote" "git rev-list --count main")
                     "2")))))

(ert-deftest org-sync-mode-test-threshold ()
  "Enough saves trigger a sync right away, and nil disables that."
  (org-sync-mode-test--with-repos
    (org-sync-mode 1)
    (let ((org-sync-mode-save-threshold nil))
      (dotimes (_ 7) (org-sync-mode-test--edit "a/n.org" "x\n"))
      (should-not (org-sync-mode--repo-running (org-sync-mode-test--repo "a"))))
    (setf (org-sync-mode--repo-saves (org-sync-mode-test--repo "a")) 0)
    (dotimes (_ 5) (org-sync-mode-test--edit "a/n.org" "x\n"))
    (should (org-sync-mode--repo-running (org-sync-mode-test--repo "a")))
    (should-not (org-sync-mode--repo-timer (org-sync-mode-test--repo "a")))
    (org-sync-mode-test--wait "a")
    (should (equal (org-sync-mode-test--sh "a" "git status --porcelain") ""))))

(ert-deftest org-sync-mode-test-save-during-sync ()
  "A save during a sync is not lost, and syncs do not overlap."
  (org-sync-mode-test--with-repos
    (let ((org-sync-mode-save-threshold 1))
      (org-sync-mode 1)
      (org-sync-mode-test--edit "a/n.org" "x\n")
      (accept-process-output nil 0.01)
      (org-sync-mode-test--edit "a/n.org" "y\n")
      (should (org-sync-mode--repo-queued (org-sync-mode-test--repo "a")))
      (org-sync-mode-test--wait "a")
      (should (equal (org-sync-mode-test--sh "a" "git status --porcelain -b")
                     "## main...origin/main")))))

(ert-deftest org-sync-mode-test-which-files ()
  "Only Org files in repositories and wanted directories count."
  (org-sync-mode-test--with-repos
    (org-sync-mode 1)
    (make-directory (org-sync-mode-test--file "plain"))
    (org-sync-mode-test--edit "plain/n.org" "x\n")
    (org-sync-mode-test--edit "a/n.txt" "x\n")
    (let ((org-sync-mode-directories (list (org-sync-mode-test--file "b"))))
      (org-sync-mode-test--edit "a/n.org" "x\n")
      (should (= 0 (hash-table-count org-sync-mode--repos)))
      (org-sync-mode-test--edit "b/n.org" "x\n")
      (should (org-sync-mode--repo-timer (org-sync-mode-test--repo "b"))))
    ;; Notes are often symlinked to from elsewhere.
    (make-symbolic-link (org-sync-mode-test--file "a/n.org")
                        (org-sync-mode-test--file "plain/link.org"))
    (kill-buffer (find-buffer-visiting (org-sync-mode-test--file "a/n.org")))
    (org-sync-mode-test--edit "plain/link.org" "x\n")
    (should (org-sync-mode--repo-timer (org-sync-mode-test--repo "a")))))

(ert-deftest org-sync-mode-test-disable ()
  "Disabling the mode cancels what is pending."
  (org-sync-mode-test--with-repos
    (org-sync-mode 1)
    (org-sync-mode-test--edit "a/n.org" "x\n")
    (let ((timer (org-sync-mode--repo-timer (org-sync-mode-test--repo "a"))))
      (should (memq timer timer-list))
      (org-sync-mode -1)
      (should-not (memq timer timer-list)))
    (org-sync-mode-test--edit "a/n.org" "x\n")
    (should-not (org-sync-mode--repo-timer (org-sync-mode-test--repo "a")))))

(ert-deftest org-sync-mode-test-default-directories ()
  "By default only files below `org-directory' count."
  (org-sync-mode-test--with-repos
    (should (eq (eval (car (get 'org-sync-mode-directories 'standard-value)) t)
                'org-directory))
    (let ((org-sync-mode-directories 'org-directory)
          (org-directory (org-sync-mode-test--file "missing")))
      (org-sync-mode 1)
      (org-sync-mode-test--edit "b/n.org" "x\n")
      (should (org-sync-mode-test--said-p "not syncing .*b/n\\.org"))
      ;; Say so only once.
      (setq org-sync-mode-test--messages nil)
      (org-sync-mode-test--edit "b/n.org" "x\n")
      (should-not (org-sync-mode-test--said-p "not syncing"))
      (should (= 0 (hash-table-count org-sync-mode--repos)))
      ;; The variable may be set late, and point to a symlink.
      (make-symbolic-link (org-sync-mode-test--file "a")
                          (org-sync-mode-test--file "notes"))
      (setq org-directory (org-sync-mode-test--file "notes"))
      (org-sync-mode-test--edit "a/n.org" "x\n")
      (should (org-sync-mode--repo-timer (org-sync-mode-test--repo "a")))
      (should (= 1 (hash-table-count org-sync-mode--repos))))))

;;;; Starting

(ert-deftest org-sync-mode-test-startup ()
  "Enabling the mode syncs, which includes pulling."
  (org-sync-mode-test--with-repos
    (org-sync-mode-test--sh
     "b" "echo theirs >> n.org; git commit -qam b; git push -q")
    (let ((org-sync-mode-startup-directories
           (list (org-sync-mode-test--file "a")
                 (org-sync-mode-test--file "missing")))
          (after-init-time (current-time)))
      (org-sync-mode 1)
      (sleep-for 0.1)
      (org-sync-mode-test--wait "a")
      (should (org-sync-mode-test--said-p "a/: pulled\\'")))
    ;; During init, wait until it is over.
    (let ((after-init-time nil)
          (emacs-startup-hook nil))
      (org-sync-mode 1)
      (should (memq #'org-sync-mode--startup-sync emacs-startup-hook)))))

(ert-deftest org-sync-mode-test-startup-directories ()
  "The directories to sync at startup have sensible defaults."
  (org-sync-mode-test--with-repos
    (let ((a (org-sync-mode-test--file "a/"))
          (b (org-sync-mode-test--file "b/")))
      (let ((org-directory a))
        (should (equal (org-sync-mode--startup-roots) (list a)))
        (let ((org-sync-mode-directories (list b b)))
          (should (equal (org-sync-mode--startup-roots) (list b))))
        (let ((org-sync-mode-directories 'org-directory)
              (org-sync-mode-startup-directories (list b)))
          (should (equal (org-sync-mode--startup-roots) (list b)))
          ;; Files that are synced at startup are also synced when saved.
          (should (org-sync-mode--wanted-p (concat a "n.org")))
          (should (org-sync-mode--wanted-p (concat b "n.org"))))))))

;;;; Regular pulls

(defun org-sync-mode-test--regular-pull (name)
  "Do a regular pull and wait for the repository called NAME."
  (org-sync-mode--regular-pull)
  (org-sync-mode-test--wait name))

(ert-deftest org-sync-mode-test-regular-pull ()
  "Changes are pulled regularly, but only if wanted and unless editing."
  (org-sync-mode-test--with-repos
    (let ((org-sync-mode-startup-directories
           (list (org-sync-mode-test--file "a"))))
      (org-sync-mode 1)
      (org-sync-mode--startup-sync)
      (org-sync-mode-test--wait "a"))
    ;; This was only synced on demand, so leave it alone from now on.
    (org-sync-mode-test--sync "b")
    (org-sync-mode-test--sh
     "b" "echo theirs >> n.org; git commit -qam b; git push -q; echo x > new")
    (let ((org-sync-mode-auto-pull nil))
      (org-sync-mode--regular-pull)
      (should-not (org-sync-mode--repo-running (org-sync-mode-test--repo "a"))))
    (with-current-buffer
        (find-file-noselect (org-sync-mode-test--file "a/n.org"))
      (insert "x")
      (org-sync-mode--regular-pull)
      (should-not (org-sync-mode--repo-running (org-sync-mode-test--repo "a")))
      ;; Now the sync that follows the save takes care of it.
      (save-buffer)
      (org-sync-mode--regular-pull)
      (should-not (org-sync-mode--repo-running (org-sync-mode-test--repo "a")))
      (org-sync-mode--cancel-timer (org-sync-mode-test--repo "a"))
      (org-sync-mode-test--regular-pull "a")
      (should (org-sync-mode-test--said-p "a/: committed, pulled, pushed\\'"))
      (should (string-match-p "theirs" (buffer-string))))
    (should (equal (org-sync-mode-test--sh "b" "git status --porcelain")
                   "?? new"))))

(ert-deftest org-sync-mode-test-regular-pull-timer ()
  "The timer for regular pulls follows the options and the mode."
  (org-sync-mode-test--with-repos
    (cl-flet ((delay () (- (float-time (timer--time org-sync-mode--pull-timer))
                           (float-time))))
      (org-sync-mode 1)
      (org-sync-mode--startup-sync)
      (should (memq org-sync-mode--pull-timer timer-list))
      (should (< 295 (delay) 301))
      ;; Each pull schedules the next one, and there is only ever one timer.
      (let ((org-sync-mode-wait-seconds 0)
            (old org-sync-mode--pull-timer))
        (org-sync-mode--regular-pull)
        (should-not (memq old timer-list))
        (should (memq org-sync-mode--pull-timer timer-list))
        (should (< 55 (delay) 61)))
      (let ((old org-sync-mode--pull-timer))
        (org-sync-mode -1)
        (should-not org-sync-mode--pull-timer)
        (should-not (memq old timer-list))))))

(ert-deftest org-sync-mode-test-regular-pull-quiet ()
  "Regular pulls report the same problem only once."
  (org-sync-mode-test--with-repos
    (org-sync-mode 1)
    (setf (org-sync-mode--repo-auto (org-sync-mode-test--repo "a")) t)
    (org-sync-mode-test--sh "" "mv remote gone")
    (org-sync-mode-test--regular-pull "a")
    (should (org-sync-mode-test--said-p "fetch failed"))
    (setq org-sync-mode-test--messages nil)
    (org-sync-mode-test--regular-pull "a")
    (should-not (org-sync-mode-test--said-p "fetch failed"))
    ;; Someone who asks gets an answer.
    (org-sync-mode-test--sync "a")
    (should (org-sync-mode-test--said-p "fetch failed"))
    (org-sync-mode-test--sh
     "" "mv gone remote; echo mine >> a/n.org
         cd b; echo theirs >> n.org; git commit -qam b; git push -q")
    (let ((warnings 0))
      (cl-letf (((symbol-function 'display-warning)
                 (lambda (&rest _) (cl-incf warnings))))
        (dotimes (_ 3) (org-sync-mode-test--regular-pull "a"))
        (should (= 1 warnings))
        (org-sync-mode-test--sync "a")
        (should (= 2 warnings))
        ;; A new conflict is worth another warning.
        (org-sync-mode-test--sh
         "a" "echo both > n.org; git commit -qam resolved")
        (org-sync-mode-test--regular-pull "a")
        (org-sync-mode-test--sh
         "b" "git pull -q; echo theirs >> n.org; git commit -qam b; git push -q")
        (org-sync-mode-test--sh "a" "echo mine >> n.org")
        (org-sync-mode-test--regular-pull "a")
        (should (= 3 warnings))))))

;;;; Committing

(ert-deftest org-sync-mode-test-commit-content ()
  "Attachments and deletions are committed, Emacs's own files are not."
  (org-sync-mode-test--with-repos
    (org-sync-mode-test--sh
     "a" "echo '*.log' > .gitignore; echo x > x.log
          mkdir -p data sub; echo x > 'data/ü 1.png'; echo x > sub/s.org
          for d in . sub; do echo x > $d/n.org~; echo x > \"$d/#n.org#\"
          ln -s me@host.1 $d/.#n.org; done; rm n.org")
    (org-sync-mode-test--sync "a")
    (should (equal (org-sync-mode-test--sh
                    "remote" "git -c core.quotePath=false ls-tree -r --name-only main")
                   ".gitignore\ndata/ü 1.png\nsub/s.org"))))

(ert-deftest org-sync-mode-test-new-local-repo ()
  "A repository without commits and remotes is synced without complaints."
  (org-sync-mode-test--with-repos
    (org-sync-mode-test--sh "" "git init -q c; echo x > c/n.org")
    (org-sync-mode-test--sync "c")
    (should (org-sync-mode-test--said-p "c/: committed\\'"))
    (org-sync-mode-test--sync "c")
    (should (org-sync-mode-test--said-p "c/: nothing to do\\'"))))

(ert-deftest org-sync-mode-test-empty-remote ()
  "The first push to an empty remote works."
  (org-sync-mode-test--with-repos
    (org-sync-mode-test--sh
     "" "git init -q --bare r2; git clone -q r2 c 2>/dev/null; echo x > c/n.org")
    (org-sync-mode-test--sync "c")
    (should (org-sync-mode-test--said-p "c/: committed, pushed\\'"))))

(ert-deftest org-sync-mode-test-hands-off ()
  "Do not commit when that would interfere with what the user is doing."
  (org-sync-mode-test--with-repos
    (org-sync-mode-test--sh
     "a" "git switch -qc other; echo other > n.org; git commit -qam other
          git switch -q main; echo main > n.org; git commit -qam main")
    (dolist (case '(("git merge other || true" "git merge --abort" "a merge")
                    ("git rebase other || true" "git rebase --abort" "a rebase")
                    ("git cherry-pick other || true" "git cherry-pick --abort"
                     "a cherry-pick")
                    ("git switch -q --detach; echo x > n.org"
                     "git checkout -q n.org; git switch -q main" "detached")
                    ("echo x > n.org; git stash -q; echo y > n.org
                      git commit -qam y; git stash pop || true"
                     "git reset -q --hard" "unresolved conflicts")))
      (org-sync-mode-test--sh "a" (car case))
      (let ((before (org-sync-mode-test--sh "a" "git rev-parse HEAD; git status")))
        (setq org-sync-mode-test--messages nil)
        (org-sync-mode-test--sync "a")
        (should (org-sync-mode-test--said-p (nth 2 case)))
        (should (equal before (org-sync-mode-test--sh
                               "a" "git rev-parse HEAD; git status"))))
      (org-sync-mode-test--sh "a" (nth 1 case)))))

(ert-deftest org-sync-mode-test-commit-failure ()
  "A failing commit is reported, not pushed, and counts as unsynced."
  (org-sync-mode-test--with-repos
    (org-sync-mode-test--sh
     "a" "printf '#!/bin/sh\necho no way >&2; exit 1' > .git/hooks/pre-commit
          chmod +x .git/hooks/pre-commit; echo x >> n.org")
    (org-sync-mode-test--sync "a")
    (should (org-sync-mode-test--said-p "commit failed: no way"))
    (should (org-sync-mode--repo-unsynced (org-sync-mode-test--repo "a")))))

(ert-deftest org-sync-mode-test-no-git ()
  "Without Git, saving still works and the problem is reported."
  (org-sync-mode-test--with-repos
    (org-sync-mode 1)
    (let ((org-sync-mode-save-threshold 1)
          (vc-handled-backends nil)
          (exec-path nil))
      (org-sync-mode-test--edit "a/n.org" "x\n")
      (should (org-sync-mode-test--said-p "Searching for program"))
      (should-not (org-sync-mode--repo-running (org-sync-mode-test--repo "a"))))))

;;;; Commit messages

(ert-deftest org-sync-mode-test-display-name ()
  "Names are short, and Denote files are called by their title."
  (dolist (case '(("work.org" . "work")
                  ("some dir/work.org" . "work")
                  ("img.png" . "img.png")
                  ("not-denote--x.org" . "not-denote--x")
                  ("20240131T093000--my-title__tag1_tag2.org" . "my title")
                  ("20240131T093000--my-title.org" . "my title")
                  ("20240131T093000==1a--my-title__tag.org" . "my title")
                  ("--my-title__tag@@20240131T093000.org" . "my title")
                  ("20240131T093000__tag.org" . "20240131T093000__tag")))
    (should (equal (org-sync-mode--display-name (car case)) (cdr case)))))

(ert-deftest org-sync-mode-test-summary-length ()
  "A summary that is too long is cut, with the full name in the body."
  (let ((fits (make-string 44 ?a))
        (long (make-string 45 ?a)))
    (should (equal (org-sync-mode--describe-changes
                    `(("edit" . ,(concat fits ".org"))))
                   (concat "edit: " fits)))
    (should (equal (org-sync-mode--describe-changes
                    `(("edit" . ,(concat "d/" long ".org"))))
                   (concat "edit: " (make-string 41 ?a) "...\n\nd/"
                           long ".org")))))

(ert-deftest org-sync-mode-test-commit-message ()
  "Commit messages describe what changed, unless a fixed one is set."
  (org-sync-mode-test--with-repos
    (dolist (case
             '(("echo x >> n.org" "edit: n")
               ("mkdir d; echo x > 'd/ü 1.org'" "new: ü 1")
               ("rm d/*.org" "deleted: ü 1")
               ("echo 1 > o.org; echo 2 > p.org"
                "new: multiple files\n\nnew: o.org\nnew: p.org")
               ("echo x >> n.org; rm o.org; echo 3 > q.org"
                "new/edit/deleted: multiple files\n
edit: n.org\ndeleted: o.org\nnew: q.org")
               ("mv q.org r.org"
                "new/deleted: multiple files\n\ndeleted: q.org\nnew: r.org")))
      (org-sync-mode-test--sh "a" (car case))
      (org-sync-mode-test--sync "a")
      (should (equal (org-sync-mode-test--sh "a" "git log -1 --format=%B")
                     (cadr case))))
    (let ((org-sync-mode-commit-message "Fixed"))
      (org-sync-mode-test--sh "a" "echo x >> n.org")
      (org-sync-mode-test--sync "a")
      (should (equal (org-sync-mode-test--sh "a" "git log -1 --format=%B")
                     "Fixed")))))

;;;; Pulling and pushing

(ert-deftest org-sync-mode-test-diverged ()
  "Changes to different places are merged, pushed and shown."
  (org-sync-mode-test--with-repos
    (org-sync-mode-test--sh
     "b" "sed -i.bak 's/^one/ONE/' n.org; rm n.org.bak
          git commit -qam b; git push -q")
    (let ((buffer (org-sync-mode-test--edit "a/n.org" "mine\n")))
      (org-sync-mode-test--sync "a")
      (should (org-sync-mode-test--said-p "a/: committed, pulled, pushed\\'"))
      (should (equal (org-sync-mode-test--sh "remote" "git show main:n.org")
                     "* One\nONE\n* Two\ntwo\nmine"))
      (with-current-buffer buffer
        (should (derived-mode-p 'org-mode))
        (should (string-match-p "ONE" (buffer-string)))
        (should (verify-visited-file-modtime))
        (should-not (buffer-modified-p))))))

(ert-deftest org-sync-mode-test-modified-buffer-kept ()
  "Pulling does not discard unsaved edits."
  (org-sync-mode-test--with-repos
    (org-sync-mode-test--sh
     "b" "echo theirs >> n.org; git commit -qam b; git push -q")
    (with-current-buffer
        (find-file-noselect (org-sync-mode-test--file "a/n.org"))
      (insert "unsaved")
      (org-sync-mode-test--sync "a")
      (should (org-sync-mode-test--said-p "a/: pulled\\'"))
      (should (buffer-modified-p))
      (should (string-prefix-p "unsaved" (buffer-string)))
      ;; Emacs must still notice that the file changed when saving.
      (should-not (verify-visited-file-modtime)))))

(ert-deftest org-sync-mode-test-conflict ()
  "A conflicting merge stops syncing, with a warning, until it is resolved."
  (org-sync-mode-test--with-repos
    (org-sync-mode-test--sh
     "b" "echo theirs >> n.org; git commit -qam b; git push -q")
    (let ((buffer (org-sync-mode-test--edit "a/n.org" "mine\n"))
          warnings)
      (cl-letf (((symbol-function 'display-warning)
                 (lambda (_type message &rest _) (push message warnings))))
        (dotimes (_ 2)
          (org-sync-mode-test--sync "a")))
      (should (= 2 (length warnings)))
      (should (string-match-p "a merge .*unresolved conflicts in n\\.org"
                              (car warnings)))
      ;; The user can see the conflict, but it is not committed or pushed.
      (with-current-buffer buffer
        (should (string-match-p "^<<<<<<<" (buffer-string)))
        (should (verify-visited-file-modtime)))
      (should (equal (org-sync-mode-test--sh "a" "git status --porcelain -b")
                     "## main...origin/main [ahead 1, behind 1]\nUU n.org"))
      (should (equal (org-sync-mode-test--sh
                      "remote" "git show main:n.org | tail -n 1")
                     "theirs"))
      ;; Syncing resumes after the conflict is resolved.
      (org-sync-mode-test--sh
       "a" "echo both > n.org; git commit -qam resolved")
      (org-sync-mode-test--sync "a")
      (should (equal (org-sync-mode-test--sh "remote" "git show main:n.org")
                     "both")))))

(ert-deftest org-sync-mode-test-offline-then-online ()
  "Commits made while offline are pushed later, even without new changes."
  (org-sync-mode-test--with-repos
    (org-sync-mode-test--sh "" "mv remote gone; echo x >> a/n.org")
    (org-sync-mode-test--sync "a")
    (should (org-sync-mode-test--said-p "committed, but fetch failed: fatal:"))
    (let ((org-sync-mode-auto-pull nil))
      (org-sync-mode-test--sync "a")
      (should (org-sync-mode-test--said-p "a/: push failed: fatal:")))
    (org-sync-mode-test--sh "" "mv gone remote")
    (org-sync-mode-test--sync "a")
    (should (org-sync-mode-test--said-p "a/: pushed\\'"))))

(ert-deftest org-sync-mode-test-defaults-stay-local ()
  "Nothing is pulled or pushed unless asked for."
  (org-sync-mode-test--with-repos
    (let ((org-sync-mode-auto-pull nil)
          (org-sync-mode-auto-push nil))
      (org-sync-mode-test--sh "" "mv remote gone; echo x >> a/n.org")
      (org-sync-mode-test--sync "a")
      (should (org-sync-mode-test--said-p "a/: committed\\'")))))

(ert-deftest org-sync-mode-test-slow-network ()
  "A slow remote does not block Emacs, and a hanging one is given up on."
  (org-sync-mode-test--with-repos
    (let ((org-sync-mode-network-timeout 1)
          (start (float-time)))
      (org-sync-mode-test--sh
       "a" "git config remote.origin.uploadpack 'sleep 15; git-upload-pack'
            echo x >> n.org")
      (org-sync-mode-sync (org-sync-mode-test--file "a"))
      (should (< (- (float-time) start) 0.5))
      (org-sync-mode-test--wait "a")
      (should (< (- (float-time) start) 8))
      (should (org-sync-mode-test--said-p "committed, but fetch failed")))))

;;;; Exiting

(ert-deftest org-sync-mode-test-exit ()
  "Pending saves are committed on exit, whatever is going on."
  (org-sync-mode-test--with-repos
    (org-sync-mode 1)
    (should (memq #'org-sync-mode--commit-before-exit kill-emacs-hook))
    ;; Waiting for the timer.
    (org-sync-mode-test--edit "a/n.org" "x\n")
    (org-sync-mode--commit-before-exit)
    (should (equal (org-sync-mode-test--sh "a" "git status --porcelain -b")
                   "## main...origin/main [ahead 1]"))
    ;; In the middle of a local step.
    (org-sync-mode-test--edit "a/n.org" "x\n")
    (org-sync-mode-sync (org-sync-mode-test--file "a"))
    (org-sync-mode--commit-before-exit)
    (should (equal (org-sync-mode-test--sh "a" "git status --porcelain -b")
                   "## main...origin/main [ahead 2]"))
    ;; While waiting for the network.
    (org-sync-mode-test--sh
     "a" "git config remote.origin.uploadpack 'sleep 5; git-upload-pack'")
    (org-sync-mode-sync (org-sync-mode-test--file "a"))
    (let ((repo (org-sync-mode-test--repo "a")))
      (while (not (and (org-sync-mode--repo-process repo)
                       (org-sync-mode--repo-network repo)))
        (accept-process-output nil 0.02)))
    (org-sync-mode-test--edit "a/n.org" "x\n")
    (let ((start (float-time)))
      (org-sync-mode--commit-before-exit)
      (should (< (- (float-time) start) 2)))
    (should (equal (org-sync-mode-test--sh "a" "git status --porcelain -b")
                   "## main...origin/main [ahead 3]"))))

(provide 'org-sync-mode-test)
;;; org-sync-mode-test.el ends here
