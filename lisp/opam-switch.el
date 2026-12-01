;;; opam-switch.el --- Manage OCaml opam switches locally and over TRAMP -*- lexical-binding: t; -*-

;; Author: Bongjun Jang
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1"))
;; Keywords: languages, ocaml, tools, processes

;; This file is not part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; `opam-switch' manages OCaml opam switches inside Emacs with first-class
;; support for both local sessions and remote TRAMP hosts (`tramp-sh' and
;; direct-async processes).
;;
;; State is isolated per host (local vs. each canonical TRAMP remote prefix):
;;
;; - Locally, selecting a switch updates `process-environment' and `exec-path'
;;   while saving the original values so `opam-switch-reset' can restore them.
;; - On TRAMP, selecting a switch never modifies local Emacs environment
;;   variables or `exec-path'.  Instead, it registers a connection-local TRAMP
;;   profile for `tramp-remote-path' and `tramp-remote-process-environment',
;;   updates any live `tramp-sh' shell immediately, and propagates non-PATH
;;   variables to direct-async processes.
;;
;; Interactive commands:
;; - `opam-switch-set'     Select and activate a switch (empty string resets).
;; - `opam-switch-reset'   Reset the active switch for the current host.
;; - `opam-switch-sync'    Sync with opam's currently active switch on this host.
;; - `opam-switch-current' Show the active switch name for the current host.
;; - `opam-switch-mode'    Minor mode displaying the active switch in the mode
;;                         line and optionally auto-syncing remote TRAMP hosts.

;;; Code:

(require 'cl-lib)
(require 'seq)

(declare-function tramp-dissect-file-name "tramp" (name &optional nodefault))
(declare-function tramp-make-tramp-file-name "tramp" (&rest args))
(declare-function tramp-get-connection-local-criteria "tramp" (vec))
(declare-function tramp-get-connection-buffer "tramp" (vec))
(declare-function tramp-get-connection-process "tramp" (vec))
(declare-function tramp-set-connection-local-variables "tramp" (vec))
(declare-function tramp-flush-connection-property "tramp-cache" (key property))
(declare-function tramp-shell-quote-argument "tramp" (s))
(declare-function tramp-sh-file-name-handler-p "tramp-sh" (vec))
(declare-function tramp-set-remote-path "tramp-sh" (vec))
(declare-function tramp-send-command "tramp-sh" (vec command &optional neveropen nooutput))

(defvar tramp-remote-path)
(defvar tramp-remote-process-environment)
(defvar connection-local-profile-alist)
(defvar connection-local-variables-alist)

;;; Customization

(defgroup opam-switch nil
  "Manage OCaml opam switches locally and over TRAMP."
  :group 'external
  :prefix "opam-switch-")

(defcustom opam-switch-program "opam"
  "Name or path of the opam executable."
  :type 'string
  :group 'opam-switch)

(defcustom opam-switch-common-options nil
  "Extra command-line options passed to every opam invocation."
  :type '(repeat string)
  :group 'opam-switch)

(defcustom opam-switch-common-environment
  '("OPAMUTF8=never"
    "OPAMCOLOR=never"
    "LC_ALL=C")
  "Environment variables bound when invoking opam to query switch state.
These ensure opam emits plain ASCII output in English."
  :type '(repeat string)
  :group 'opam-switch)

(defcustom opam-switch-auto-sync-remote t
  "When non-nil, auto-sync a remote TRAMP host's active switch once.
Syncing runs when `opam-switch-mode' is first enabled in a buffer on that
remote host, matching how local Emacs inherits its shell's opam switch."
  :type 'boolean
  :group 'opam-switch)

(defcustom opam-switch-lighter-prefix " opam:"
  "Prefix used in the `opam-switch-mode' mode-line lighter."
  :type 'string
  :group 'opam-switch)

(defcustom opam-switch-before-change-hook nil
  "Hook run before changing or resetting an opam switch."
  :type 'hook
  :group 'opam-switch)

(defcustom opam-switch-after-change-hook nil
  "Hook run after changing or resetting an opam switch."
  :type 'hook
  :group 'opam-switch)

;;; Internal state

(cl-defstruct (opam-switch--state
               (:constructor opam-switch--make-state)
               (:copier nil))
  "Per-host opam switch state (for local host or one TRAMP remote)."
  root
  env
  non-path-env
  bin-dir
  prefix
  vars
  saved-env
  saved-exec-path
  profile
  lighter
  initialized)

(defvar opam-switch--contexts (make-hash-table :test #'equal)
  "Map from host context key (nil for local, or canonical TRAMP prefix)
to an `opam-switch--state' struct.")

(defvar opam-switch--history nil
  "Minibuffer history for `opam-switch-set'.")

(defvar opam-switch--tramp-hooks-installed nil
  "Non-nil once TRAMP process advice has been installed.")

(defun opam-switch--context (&optional dir)
  "Return the host context key for DIR (default `default-directory').
Returns nil for local directories, or the canonical TRAMP remote prefix
string for remote directories."
  (let ((d (or dir default-directory)))
    (when (and (stringp d) (file-remote-p d))
      (require 'tramp)
      (tramp-make-tramp-file-name (tramp-dissect-file-name d) 'noloc))))

(defun opam-switch--state-for (ctx &optional create)
  "Return the `opam-switch--state' for CTX.
When CREATE is non-nil, allocate and store a new state if absent."
  (or (gethash ctx opam-switch--contexts)
      (when create
        (puthash ctx (opam-switch--make-state) opam-switch--contexts))))

;;; Invoking opam

(defun opam-switch--run (sub-cmd &optional switch sexp &rest args)
  "Run opam SUB-CMD and insert stdout into the current buffer.
Stderr is discarded so opam warnings do not corrupt output.  When SWITCH
is non-nil, pass `--switch=SWITCH' and `--set-switch'.  When SEXP is
non-nil, pass `--sexp'.  ARGS are appended before `opam-switch-common-options'.
Returns the process exit code."
  (let ((process-environment
         (append opam-switch-common-environment process-environment))
        (options (append args opam-switch-common-options)))
    (when switch
      (push (format "--switch=%s" switch) options)
      (push "--set-switch" options))
    (when sexp
      (push "--sexp" options))
    (apply #'process-file opam-switch-program
           nil '(t nil) nil sub-cmd options)))

(defun opam-switch--command-output (sub-cmd &optional switch sexp &rest args)
  "Run opam SUB-CMD and return stdout as a string, or nil on failure.
SWITCH, SEXP, and ARGS are passed to `opam-switch--run'."
  (with-temp-buffer
    (when (eql (apply #'opam-switch--run sub-cmd switch sexp args) 0)
      (buffer-string))))

(defun opam-switch--parse-env (output)
  "Parse sexp OUTPUT from `opam env --sexp' into a list of (VAR VAL) lists.
Signals an error if OUTPUT is not a valid non-empty env list."
  (let ((parsed (condition-case err
                    (car (read-from-string output))
                  (error
                   (error "Failed to parse `opam env --sexp' output: %s"
                          (error-message-string err))))))
    (unless (and (consp parsed)
                 (seq-every-p (lambda (entry)
                                (and (consp entry)
                                     (stringp (car entry))
                                     (stringp (cadr entry))))
                              parsed))
      (error "Unexpected `opam env --sexp' output format"))
    parsed))

(defun opam-switch--query-root ()
  "Query `opam var root' in `default-directory' and return the trimmed path."
  (let ((output (condition-case err
                    (opam-switch--command-output "var" nil nil "root")
                  (file-missing
                   (error "Cannot run %s: %s"
                          opam-switch-program (error-message-string err))))))
    (unless (and (stringp output) (not (string-empty-p (string-trim output))))
      (error "Command `%s var root' failed" opam-switch-program))
    (string-trim-right output "\r?\n")))

(defun opam-switch--root (&optional ctx)
  "Return cached opam root directory for CTX (default current context)."
  (let* ((ctx (or ctx (opam-switch--context)))
         (state (opam-switch--state-for ctx t)))
    (or (opam-switch--state-root state)
        (setf (opam-switch--state-root state)
              (opam-switch--query-root)))))

(defun opam-switch--list-switches ()
  "Return list of available opam switch names in `default-directory'."
  (let ((output (opam-switch--command-output "switch" nil nil "-s")))
    (unless output
      (error "Command `%s switch -s' failed" opam-switch-program))
    (split-string output "\r?\n" t)))

;;; Pure environment helpers

(defun opam-switch--prefix-from-env (opam-env)
  "Return the OPAM_SWITCH_PREFIX value from OPAM-ENV, or nil."
  (cadr (assoc "OPAM_SWITCH_PREFIX" opam-env)))

(defun opam-switch--extract-bin-dir (opam-env)
  "Extract the switch bin directory from OPAM-ENV without a trailing slash.
Signals an error if no directory under OPAM_SWITCH_PREFIX is found in PATH."
  (let* ((prefix (opam-switch--prefix-from-env opam-env))
         (path-str (cadr (assoc "PATH" opam-env)))
         (dirs (and (stringp path-str) (split-string path-str path-separator t)))
         (bin-dir (and prefix
                       (seq-find (lambda (dir) (string-prefix-p prefix dir))
                                 dirs))))
    (unless bin-dir
      (error "No OPAM_SWITCH_PREFIX directory in PATH"))
    (directory-file-name bin-dir)))

(defun opam-switch--non-path-env (opam-env)
  "Return list of \"VAR=VALUE\" strings from OPAM-ENV excluding PATH."
  (cl-loop for (var val) in opam-env
           unless (string= var "PATH")
           collect (format "%s=%s" var val)))

(defun opam-switch--env-var-names (env-entries)
  "Return variable names from ENV-ENTRIES of the form \"VAR=VALUE\"."
  (cl-loop for entry in env-entries
           for pos = (and (stringp entry) (string-search "=" entry))
           when pos
           collect (substring entry 0 pos)))

(defun opam-switch--merge-env (base overrides)
  "Return BASE env list with OVERRIDES replacing matching variable names."
  (let* ((override-names (opam-switch--env-var-names overrides))
         (filtered
          (seq-remove
           (lambda (entry)
             (let* ((pos (and (stringp entry) (string-search "=" entry)))
                    (name (if pos (substring entry 0 pos) entry)))
               (member name override-names)))
           base)))
    (append filtered (copy-sequence overrides))))

(defun opam-switch--remote-path-with-bin (base-path bin-dir)
  "Return BASE-PATH with BIN-DIR prepended and deduplicated."
  (cons bin-dir
        (seq-remove (lambda (dir) (equal dir bin-dir)) base-path)))

(defun opam-switch--valid-shell-var-p (name)
  "Return non-nil if NAME is a valid POSIX shell variable identifier."
  (and (stringp name)
       (string-match-p "\\`[A-Za-z_][A-Za-z0-9_]*\\'" name)))

(defun opam-switch--shell-commands (non-path-env unset-vars)
  "Return (UNSET-CMD . EXPORT-CMD) shell strings for a live TRAMP shell.
Either element is nil when there is nothing to unset or export."
  (let* ((valid-unsets (seq-filter #'opam-switch--valid-shell-var-p unset-vars))
         (unset-cmd
          (when valid-unsets
            (format "unset %s" (string-join valid-unsets " "))))
         (export-parts
          (cl-loop for entry in non-path-env
                   for pos = (and (stringp entry) (string-search "=" entry))
                   for var = (and pos (substring entry 0 pos))
                   for val = (and pos (substring entry (1+ pos)))
                   when (opam-switch--valid-shell-var-p var)
                   collect (format "export %s=%s"
                                   var (tramp-shell-quote-argument val))))
         (export-cmd
          (when export-parts
            (string-join export-parts " && "))))
    (cons unset-cmd export-cmd)))

(defun opam-switch--name-from-prefix (prefix root)
  "Derive a human-readable switch name from PREFIX and opam ROOT."
  (cond
   ((not prefix) "<none>")
   ((and root (string-prefix-p root prefix))
    (file-name-nondirectory (directory-file-name prefix)))
   (t
    (directory-file-name (file-name-directory (directory-file-name prefix))))))

;;; Local host environment management

(defun opam-switch--save-local-vars (state opam-env)
  "Record original values in STATE for any variables in OPAM-ENV not yet saved."
  (unless (opam-switch--state-saved-exec-path state)
    (setf (opam-switch--state-saved-exec-path state) (copy-sequence exec-path)))
  (let ((saved (opam-switch--state-saved-env state)))
    (dolist (entry opam-env)
      (let ((var (car entry)))
        (unless (assoc var saved)
          (push (cons var (getenv var)) saved))))
    (setf (opam-switch--state-saved-env state) saved)))

(defun opam-switch--apply-local (opam-env)
  "Apply OPAM-ENV to the local Emacs session."
  (let* ((state (opam-switch--state-for nil t))
         (bin-dir (opam-switch--extract-bin-dir opam-env))
         (prefix (opam-switch--prefix-from-env opam-env))
         (prev-prefix (or (opam-switch--state-prefix state)
                          (getenv "OPAM_SWITCH_PREFIX")))
         (root (opam-switch--root nil))
         (new-vars (mapcar #'car opam-env))
         (old-vars (opam-switch--state-vars state))
         (removed-vars (cl-set-difference old-vars new-vars :test #'string=)))
    (opam-switch--save-local-vars state opam-env)
    ;; Restore any variable set by the previous switch but absent in the new one.
    (dolist (var removed-vars)
      (when-let* ((orig (assoc var (opam-switch--state-saved-env state))))
        (setenv var (cdr orig))))
    (dolist (entry opam-env)
      (setenv (car entry) (cadr entry)))
    (setq exec-path
          (cons bin-dir
                (seq-remove
                 (lambda (dir)
                   (and (stringp dir)
                        (or (equal (directory-file-name dir) bin-dir)
                            (and root (string-prefix-p root dir))
                            (and prev-prefix (string-prefix-p prev-prefix dir)))))
                 exec-path)))
    (setf (opam-switch--state-env state) opam-env
          (opam-switch--state-bin-dir state) bin-dir
          (opam-switch--state-prefix state) prefix
          (opam-switch--state-vars state) new-vars
          (opam-switch--state-lighter state) nil
          (opam-switch--state-initialized state) t)))

(defun opam-switch--reset-local ()
  "Restore local Emacs environment to its state before the first switch."
  (let ((state (opam-switch--state-for nil)))
    (unless (and state (opam-switch--state-saved-env state))
      (error "No saved local opam environment; cannot reset"))
    (dolist (pair (opam-switch--state-saved-env state))
      (setenv (car pair) (cdr pair)))
    (when (opam-switch--state-saved-exec-path state)
      (setq exec-path (copy-sequence (opam-switch--state-saved-exec-path state))))
    (setf (opam-switch--state-env state) nil
          (opam-switch--state-bin-dir state) nil
          (opam-switch--state-prefix state) nil
          (opam-switch--state-vars state) nil
          (opam-switch--state-saved-env state) nil
          (opam-switch--state-saved-exec-path state) nil
          (opam-switch--state-lighter state) nil
          (opam-switch--state-initialized state) t)))

;;; TRAMP host environment management

(defun opam-switch--tramp-profile (remote)
  "Return the connection-local profile symbol dedicated to REMOTE."
  (intern (concat "opam-switch-tramp-profile-" remote)))

(defun opam-switch--tramp-non-path-env (remote)
  "Return active non-PATH env list for TRAMP REMOTE, or nil."
  (when-let* ((remote)
              (state (opam-switch--state-for remote)))
    (opam-switch--state-non-path-env state)))

(defun opam-switch--around-tramp-make-process (orig-fn &rest args)
  "Propagate remote opam env vars in direct-async `tramp-handle-make-process'."
  (let ((non-path (opam-switch--tramp-non-path-env (opam-switch--context))))
    (if non-path
        (let ((tramp-remote-process-environment
               (opam-switch--merge-env tramp-remote-process-environment non-path)))
          (apply orig-fn args))
      (apply orig-fn args))))

(defun opam-switch--ensure-tramp-hooks ()
  "Install TRAMP direct-async process advice once when managing a remote host."
  (unless opam-switch--tramp-hooks-installed
    (setq opam-switch--tramp-hooks-installed t)
    (with-eval-after-load 'tramp
      (advice-add 'tramp-handle-make-process
                  :around #'opam-switch--around-tramp-make-process))))

(defun opam-switch--tramp-refresh-buffers (remote vec)
  "Clear cached connection-local vars on buffers belonging to REMOTE."
  (let ((conn-buf (ignore-errors (tramp-get-connection-buffer vec))))
    (dolist (buf (buffer-list))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (when (or (eq buf conn-buf)
                    (equal (opam-switch--context) remote))
            (kill-local-variable 'connection-local-variables-alist)
            (kill-local-variable 'tramp-remote-path)
            (kill-local-variable 'tramp-remote-process-environment)
            (when (eq buf conn-buf)
              (tramp-set-connection-local-variables vec))))))))

(defun opam-switch--tramp-sync-live (vec non-path-env unset-vars)
  "Sync any open `tramp-sh' connection for VEC with NON-PATH-ENV and UNSET-VARS."
  (when (and (fboundp 'tramp-sh-file-name-handler-p)
             (tramp-sh-file-name-handler-p vec))
    (let ((proc (ignore-errors (tramp-get-connection-process vec))))
      (when (and proc (process-live-p proc))
        (tramp-flush-connection-property proc "remote-path")
        (tramp-set-remote-path vec)
        (pcase-let ((`(,unset-cmd . ,export-cmd)
                     (opam-switch--shell-commands non-path-env unset-vars)))
          (when unset-cmd
            (tramp-send-command vec unset-cmd t))
          (when export-cmd
            (tramp-send-command vec export-cmd t)))))))

(defun opam-switch--apply-remote (remote opam-env)
  "Apply OPAM-ENV to TRAMP host REMOTE without modifying local Emacs env."
  (require 'tramp)
  (opam-switch--ensure-tramp-hooks)
  (let* ((state (opam-switch--state-for remote t))
         (vec (tramp-dissect-file-name remote))
         (criteria (tramp-get-connection-local-criteria vec))
         (profile (opam-switch--tramp-profile remote))
         (bin-dir (opam-switch--extract-bin-dir opam-env))
         (prefix (opam-switch--prefix-from-env opam-env))
         (non-path-env (opam-switch--non-path-env opam-env))
         (new-vars (opam-switch--env-var-names non-path-env))
         (old-vars (opam-switch--state-vars state))
         (unset-vars (cl-set-difference old-vars new-vars :test #'string=))
         (remote-path (opam-switch--remote-path-with-bin
                       (default-value 'tramp-remote-path) bin-dir))
         (remote-env (opam-switch--merge-env
                      (default-value 'tramp-remote-process-environment)
                      non-path-env)))
    (connection-local-set-profile-variables
     profile
     `((tramp-remote-path . ,remote-path)
       (tramp-remote-process-environment . ,remote-env)))
    (connection-local-set-profiles criteria profile)
    (setf (opam-switch--state-env state) opam-env
          (opam-switch--state-non-path-env state) non-path-env
          (opam-switch--state-bin-dir state) bin-dir
          (opam-switch--state-prefix state) prefix
          (opam-switch--state-vars state) new-vars
          (opam-switch--state-profile state) profile
          (opam-switch--state-lighter state) nil
          (opam-switch--state-initialized state) t)
    (opam-switch--tramp-refresh-buffers remote vec)
    (opam-switch--tramp-sync-live vec non-path-env unset-vars)))

(defun opam-switch--reset-remote (remote)
  "Reset TRAMP opam environment for REMOTE without touching local Emacs env."
  (require 'tramp)
  (let ((state (opam-switch--state-for remote)))
    (unless (and state (opam-switch--state-prefix state))
      (error "No active remote opam switch for %s; cannot reset" remote))
    (let* ((old-vars (opam-switch--state-vars state))
           (profile (or (opam-switch--state-profile state)
                        (opam-switch--tramp-profile remote)))
           (vec (tramp-dissect-file-name remote)))
      (when (assq profile connection-local-profile-alist)
        (connection-local-set-profile-variables profile nil))
      (setf (opam-switch--state-env state) nil
            (opam-switch--state-non-path-env state) nil
            (opam-switch--state-bin-dir state) nil
            (opam-switch--state-prefix state) nil
            (opam-switch--state-vars state) nil
            (opam-switch--state-lighter state) nil
            (opam-switch--state-initialized state) t)
      (opam-switch--tramp-refresh-buffers remote vec)
      (opam-switch--tramp-sync-live vec nil old-vars))))

;;; Status & mode-line

(defun opam-switch--current-prefix (&optional ctx)
  "Return the active OPAM_SWITCH_PREFIX for CTX, or nil."
  (let* ((ctx (or ctx (opam-switch--context)))
         (state (opam-switch--state-for ctx)))
    (if ctx
        (and state (opam-switch--state-prefix state))
      (or (and state (opam-switch--state-prefix state))
          (getenv "OPAM_SWITCH_PREFIX")))))

(defun opam-switch--current-name (&optional ctx)
  "Return the active switch name for CTX, or \"<none>\"."
  (let* ((ctx (or ctx (opam-switch--context)))
         (prefix (opam-switch--current-prefix ctx)))
    (if (not prefix)
        "<none>"
      (let ((root (condition-case nil
                      (opam-switch--root ctx)
                    (error nil))))
        (opam-switch--name-from-prefix prefix root)))))

(defun opam-switch--lighter ()
  "Return the mode-line lighter string for the current buffer's host."
  (let* ((ctx (opam-switch--context))
         (state (opam-switch--state-for ctx t)))
    (or (opam-switch--state-lighter state)
        (let* ((name (opam-switch--current-name ctx))
               (shortened (replace-regexp-in-string ".*/" "…/" name t t)))
          (setf (opam-switch--state-lighter state)
                (concat opam-switch-lighter-prefix shortened))))))

;;; Public commands

;;;###autoload
(defun opam-switch-current ()
  "Return the active opam switch name for the current buffer's host.
When called interactively, also display it in the echo area."
  (interactive)
  (let* ((ctx (opam-switch--context))
         (name (opam-switch--current-name ctx)))
    (when (called-interactively-p 'any)
      (message "opam switch (%s): %s" (or ctx "local") name))
    name))

;;;###autoload
(defun opam-switch-reset ()
  "Reset the opam switch for the current buffer's host."
  (interactive)
  (let ((ctx (opam-switch--context)))
    (run-hooks 'opam-switch-before-change-hook)
    (if ctx
        (opam-switch--reset-remote ctx)
      (opam-switch--reset-local))
    (force-mode-line-update t)
    (run-hooks 'opam-switch-after-change-hook)
    (when (called-interactively-p 'any)
      (message "Reset opam switch (%s)" (or ctx "local")))))

;;;###autoload
(defun opam-switch-set (switch-name)
  "Select and activate opam SWITCH-NAME for the current buffer's host.
When SWITCH-NAME is the empty string, reset the switch via
`opam-switch-reset'.  When called interactively, prompt with all
available switches on the current host."
  (interactive
   (let* ((switches (opam-switch--list-switches))
          (current (opam-switch--current-name)))
     (list
      (completing-read
       (format "opam switch (current %s; empty to reset): " current)
       switches nil t "" 'opam-switch--history))))
  (if (equal switch-name "")
      (opam-switch-reset)
    (let* ((ctx (opam-switch--context))
           (output (opam-switch--command-output "env" switch-name t)))
      (unless output
        (error "Command `%s env --switch=%s --set-switch --sexp' failed"
               opam-switch-program switch-name))
      (let ((opam-env (opam-switch--parse-env output)))
        (run-hooks 'opam-switch-before-change-hook)
        (if ctx
            (opam-switch--apply-remote ctx opam-env)
          (opam-switch--apply-local opam-env))
        (force-mode-line-update t)
        (run-hooks 'opam-switch-after-change-hook)
        (when (called-interactively-p 'any)
          (message "Switched opam (%s) to %s" (or ctx "local") switch-name))))))

;;;###autoload
(defun opam-switch-sync ()
  "Sync the current buffer's host with opam's active switch (`opam env --sexp').
Respects project-local `_opam' switches in `default-directory'."
  (interactive)
  (let* ((ctx (opam-switch--context))
         (output (opam-switch--command-output "env" nil t)))
    (unless output
      (error "Command `%s env --sexp' failed" opam-switch-program))
    (let ((opam-env (opam-switch--parse-env output)))
      (unless (opam-switch--prefix-from-env opam-env)
        (error "No active opam switch reported by `%s env --sexp'"
               opam-switch-program))
      (run-hooks 'opam-switch-before-change-hook)
      (if ctx
          (opam-switch--apply-remote ctx opam-env)
        (opam-switch--apply-local opam-env))
      (force-mode-line-update t)
      (run-hooks 'opam-switch-after-change-hook)
      (when (called-interactively-p 'any)
        (message "Synced opam (%s) to %s"
                 (or ctx "local") (opam-switch--current-name ctx))))))

;;; Minor mode

(defvar-keymap opam-switch-mode-map
  :doc "Keymap for `opam-switch-mode'.")

(defun opam-switch--maybe-auto-sync-remote ()
  "Auto-sync the remote TRAMP host's active opam switch once if enabled."
  (when opam-switch-auto-sync-remote
    (when-let* ((ctx (opam-switch--context)))
      (let ((state (opam-switch--state-for ctx t)))
        (unless (opam-switch--state-initialized state)
          (setf (opam-switch--state-initialized state) t)
          (condition-case err
              (when-let* ((output (opam-switch--command-output "env" nil t))
                          (opam-env (opam-switch--parse-env output))
                          ((opam-switch--prefix-from-env opam-env)))
                (opam-switch--apply-remote ctx opam-env)
                (force-mode-line-update t))
            (error
             (message "opam-switch: could not sync remote switch for %s: %s"
                      ctx (error-message-string err)))))))))

;;;###autoload
(define-minor-mode opam-switch-mode
  "Display and manage the active opam switch for the current host.
Works both locally and over TRAMP without modifying local environment
variables for remote buffers.  Turning off this minor mode only disables
the indicator in the current buffer; use `opam-switch-reset' to reset
the host's environment."
  :lighter (:eval (opam-switch--lighter))
  :keymap opam-switch-mode-map
  (when opam-switch-mode
    (opam-switch--maybe-auto-sync-remote)))

(provide 'opam-switch)
;;; opam-switch.el ends here
