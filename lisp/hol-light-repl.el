;;; hol-light-repl.el --- HOL Light REPL launcher and CAPF completion -*- lexical-binding: t; -*-

;;; Commentary:
;; Launch HOL Light's `hol.sh' inside `neocaml-repl' from any verification
;; project, and provide `completion-at-point' (CAPF) completion backed by:
;;   - HOL Light's `Help/*.hlp' docs (tactics, rules, conversions, functions)
;;   - HOL Light's `database.ml' (core theorems)
;;   - Live `!theorems' refreshed from a running HOL Light REPL
;;
;; Works with `company-capf' in both `.ml' source buffers and the REPL buffer.

;;; Code:

(require 'cl-lib)
(require 'project)
(require 'subr-x)

(defvar neocaml-repl-flavor)
(defvar neocaml-repl-program-name)
(defvar neocaml-repl-program-args)

(declare-function neocaml-repl-switch-to-repl "neocaml-repl")
(declare-function comint-send-string "comint" (process string))
(declare-function company-doc-buffer "company" (&optional string))
(declare-function cape-capf-super "cape" (&rest capfs))
(declare-function cape-dabbrev "cape" (&optional interactive))
(declare-function cape-keyword "cape" (&optional interactive))
(declare-function cape-file "cape" (&optional interactive))

;;; Customization

(defgroup hol-light-repl nil
  "HOL Light REPL launcher and CAPF completion for `neocaml'."
  :group 'neocaml
  :prefix "hol-light-")

(defcustom hol-light-directory
  (expand-file-name "~/research/hol-light")
  "Root directory of the HOL Light installation."
  :type 'directory
  :group 'hol-light-repl)

(defcustom hol-light-script
  (expand-file-name "hol.sh" hol-light-directory)
  "Path to the HOL Light launcher script."
  :type 'file
  :group 'hol-light-repl)

(defcustom hol-light-refresh-timeout 30
  "Seconds to wait for `hol-light-refresh-theorems' output from the REPL."
  :type 'number
  :group 'hol-light-repl)

;;; Internal state

(defvar hol-light--help-files nil
  "Hash table mapping HOL Light symbol names to `.hlp' file paths.")

(defvar hol-light--help-doc-cache (make-hash-table :test #'equal)
  "Hash table mapping HOL Light symbol names to (TYPE . SYNOPSIS) pairs.")

(defvar hol-light--database-theorems nil
  "Hash table of core theorem names parsed from `database.ml'.")

(defvar hol-light--live-theorems (make-hash-table :test #'equal)
  "Hash table mapping live theorem names from `!theorems' to statements.")

(defvar hol-light--candidates nil
  "Cached list of all HOL Light completion candidates.")

(defvar-local hol-light--repl-p nil
  "Non-nil in a `neocaml-repl' buffer running HOL Light.")

(defvar-local hol-light--repl-project nil
  "Project root directory associated with this HOL Light REPL buffer.")

(defvar-local hol-light--saved-capfs nil
  "Saved `completion-at-point-functions' state for `hol-light-completion-mode'.")

;;; Indexing Help/*.hlp and database.ml

(defun hol-light--normalize-help-name (filename)
  "Derive the HOL Light identifier name from `.hlp' FILENAME, or nil."
  (when (and (string-suffix-p ".hlp" filename)
             (not (string-prefix-p "." filename)))
    (let ((stem (string-remove-suffix ".hlp" filename)))
      (cond
       ((string= stem "copverb") "metisverb")
       ((string-suffix-p "_UPPERCASE" stem)
        (string-remove-suffix "_UPPERCASE" stem))
       ((string-suffix-p "_prime" stem)
        (concat (string-remove-suffix "_prime" stem) "'"))
       (t stem)))))

(defun hol-light--ensure-help-files ()
  "Populate and return `hol-light--help-files' from `hol-light-directory'."
  (unless hol-light--help-files
    (let ((table (make-hash-table :test #'equal :size 1200))
          (help-dir (expand-file-name "Help" hol-light-directory)))
      (when (file-directory-p help-dir)
        (dolist (file (directory-files help-dir nil "\\.hlp\\'" t))
          (when-let* ((sym (hol-light--normalize-help-name file)))
            (puthash sym (expand-file-name file help-dir) table))))
      (setq hol-light--help-files table)))
  hol-light--help-files)

(defun hol-light--ensure-database-theorems ()
  "Populate and return `hol-light--database-theorems' from `database.ml'."
  (unless hol-light--database-theorems
    (let ((table (make-hash-table :test #'equal :size 3200))
          (db-file (expand-file-name "database.ml" hol-light-directory)))
      (when (file-readable-p db-file)
        (with-temp-buffer
          (insert-file-contents db-file)
          (goto-char (point-min))
          (while (re-search-forward
                  "^\"\\([A-Za-z_][A-Za-z0-9_.']*\\)\"," nil t)
            (puthash (match-string-no-properties 1) t table))))
      (setq hol-light--database-theorems table)))
  hol-light--database-theorems)

(defun hol-light--candidates ()
  "Return the cached list of all HOL Light completion candidates."
  (unless hol-light--candidates
    (let ((seen (make-hash-table :test #'equal :size 5000))
          (result nil))
      (dolist (table (list (hol-light--ensure-help-files)
                           hol-light--live-theorems
                           (hol-light--ensure-database-theorems)))
        (maphash (lambda (sym _val)
                   (unless (gethash sym seen)
                     (puthash sym t seen)
                     (push sym result)))
                 table))
      (setq hol-light--candidates (sort result #'string<))))
  hol-light--candidates)

(defun hol-light-reset-completion-cache ()
  "Clear cached HOL Light completion symbols and help metadata."
  (interactive)
  (setq hol-light--help-files nil
        hol-light--database-theorems nil
        hol-light--candidates nil)
  (clrhash hol-light--help-doc-cache)
  (clrhash hol-light--live-theorems)
  (when (called-interactively-p 'any)
    (message "HOL Light completion cache cleared")))

;;; Lazy documentation & metadata for company-capf

(defun hol-light--parse-help-file (sym)
  "Return cached (TYPE . SYNOPSIS) for SYM from its `.hlp' file, or nil."
  (let ((cached (gethash sym hol-light--help-doc-cache :miss)))
    (if (not (eq cached :miss))
        cached
      (let ((path (gethash sym (hol-light--ensure-help-files)))
            (result nil))
        (when (and path (file-readable-p path))
          (with-temp-buffer
            (insert-file-contents path)
            (let ((type-str nil)
                  (synopsis nil))
              (goto-char (point-min))
              (when (re-search-forward "\\\\TYPE[ \t\n]*{\\(\\(?:.\\|\n\\)*?\\)}" nil t)
                (setq type-str
                      (replace-regexp-in-string
                       "[ \t\n]+" " "
                       (string-trim (match-string-no-properties 1)))))
              (goto-char (point-min))
              (when (re-search-forward
                     "\\\\SYNOPSIS[ \t]*\n\\(\\(?:.\\|\n\\)*?\\)\\(?:\n[ \t]*\n\\|\n\\\\\\|\\'\\)"
                     nil t)
                (setq synopsis
                      (replace-regexp-in-string
                       "[ \t\n]+" " "
                       (string-trim (match-string-no-properties 1)))))
              (setq result (cons type-str synopsis)))))
        (puthash sym result hol-light--help-doc-cache)
        result))))

(defun hol-light--annotation (cand)
  "Return completion annotation string for CAND."
  (cond
   ((gethash cand (hol-light--ensure-help-files)) " <hol>")
   ((or (gethash cand hol-light--live-theorems)
        (gethash cand (hol-light--ensure-database-theorems)))
    " <thm>")
   (t nil)))

(defun hol-light--company-kind (cand)
  "Return `company' kind symbol for CAND."
  (if (gethash cand (hol-light--ensure-help-files))
      'function
    'constant))

(defun hol-light--docsig (cand)
  "Return echo-area signature or theorem statement for CAND."
  (cond
   ((gethash cand (hol-light--ensure-help-files))
    (let ((info (hol-light--parse-help-file cand)))
      (or (car info) (cdr info))))
   ((gethash cand hol-light--live-theorems))
   ((gethash cand (hol-light--ensure-database-theorems))
    "thm (run M-x hol-light-refresh-theorems for statement)")
   (t nil)))

(defun hol-light--doc-buffer (cand)
  "Return a `company' documentation buffer for CAND."
  (when (fboundp 'company-doc-buffer)
    (let ((help-path (gethash cand (hol-light--ensure-help-files)))
          (live-stmt (gethash cand hol-light--live-theorems)))
      (cond
       ((and help-path (file-readable-p help-path))
        (company-doc-buffer
         (with-temp-buffer
           (insert-file-contents help-path)
           (buffer-string))))
       (live-stmt
        (company-doc-buffer (format "%s : thm\n\n%s" cand live-stmt)))
       ((gethash cand (hol-light--ensure-database-theorems))
        (company-doc-buffer
         (format "%s : thm\n\nRun `M-x hol-light-refresh-theorems' with a live REPL to inspect theorem statements."
                 cand)))
       (t nil)))))

;;; Completion-at-point function & minor mode

(defun hol-light-completion-at-point ()
  "CAPF completing HOL Light tactics, functions, and theorems."
  (let ((ppss (syntax-ppss)))
    (unless (or (eq (nth 3 ppss) ?\")
                (nth 4 ppss))
      (let* ((end (save-excursion
                    (skip-chars-forward "A-Za-z0-9_.'")
                    (point)))
             (start (save-excursion
                      (skip-chars-backward "A-Za-z0-9_.'")
                      (skip-chars-forward ".")
                      (point))))
        (when (and (< start (point))
                   (string-match-p "\\`[A-Za-z_]"
                                   (buffer-substring-no-properties start (1+ start))))
          (list start end (hol-light--candidates)
                :exclusive 'no
                :annotation-function #'hol-light--annotation
                :company-kind #'hol-light--company-kind
                :company-docsig #'hol-light--docsig
                :company-doc-buffer #'hol-light--doc-buffer))))))

(defun hol-light--install-capf ()
  "Install `hol-light-completion-at-point' in the current buffer."
  (setq hol-light--saved-capfs
        (cons (local-variable-p 'completion-at-point-functions)
              (copy-sequence completion-at-point-functions)))
  (if (fboundp 'cape-capf-super)
      (let ((super (cape-capf-super #'hol-light-completion-at-point
                                    #'cape-dabbrev
                                    #'cape-keyword)))
        (setq-local completion-at-point-functions
                    (list super #'cape-file t)))
    (add-hook 'completion-at-point-functions
              #'hol-light-completion-at-point nil t)))

(defun hol-light--uninstall-capf ()
  "Restore `completion-at-point-functions' in the current buffer."
  (when hol-light--saved-capfs
    (if (car hol-light--saved-capfs)
        (setq-local completion-at-point-functions (cdr hol-light--saved-capfs))
      (kill-local-variable 'completion-at-point-functions))
    (setq hol-light--saved-capfs nil)))

;;;###autoload
(define-minor-mode hol-light-completion-mode
  "Enable HOL Light CAPF completion (for `company-capf') in this buffer."
  :lighter " HOL"
  (if hol-light-completion-mode
      (hol-light--install-capf)
    (hol-light--uninstall-capf)))

;;; REPL launcher & live `!theorems' refresh

(defun hol-light--project-key (&optional dir)
  "Return canonical project root directory for DIR, or expanded DIR."
  (let* ((default-directory (or dir default-directory))
         (proj (project-current nil)))
    (expand-file-name (if proj (project-root proj) default-directory))))

(defun hol-light--live-repl-buffers ()
  "Return all live buffers running a HOL Light REPL."
  (cl-loop for buf in (buffer-list)
           when (and (buffer-live-p buf)
                     (buffer-local-value 'hol-light--repl-p buf)
                     (get-buffer-process buf)
                     (process-live-p (get-buffer-process buf)))
           collect buf))

(defun hol-light--find-repl-buffer (&optional proj-key)
  "Find the active HOL Light REPL buffer for PROJ-KEY (or current project)."
  (let ((key (or proj-key (hol-light--project-key)))
        (live (hol-light--live-repl-buffers)))
    (cond
     ((and hol-light--repl-p
           (get-buffer-process (current-buffer))
           (process-live-p (get-buffer-process (current-buffer))))
      (current-buffer))
     ((cl-find-if (lambda (buf)
                    (equal (buffer-local-value 'hol-light--repl-project buf) key))
                  live))
     ((= (length live) 1)
      (car live))
     ((> (length live) 1)
      (get-buffer
       (completing-read "HOL Light REPL buffer: "
                        (mapcar #'buffer-name live) nil t)))
     (t nil))))

(defun hol-light--maybe-enable-completion ()
  "Enable `hol-light-completion-mode' when this project has a live HOL Light REPL."
  (let ((key (hol-light--project-key)))
    (when (cl-some (lambda (buf)
                     (equal (buffer-local-value 'hol-light--repl-project buf) key))
                   (hol-light--live-repl-buffers))
      (hol-light-completion-mode 1))))

(defun hol-light--enable-project-buffers (proj-key)
  "Enable `hol-light-completion-mode' in open OCaml buffers for PROJ-KEY."
  (dolist (buf (buffer-list))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (and (derived-mode-p 'neocaml-base-mode)
                   (equal (hol-light--project-key) proj-key))
          (hol-light-completion-mode 1))))))

;;;###autoload
(defun hol-light-repl ()
  "Start or switch to the current project's `neocaml' REPL running HOL Light."
  (interactive)
  (require 'neocaml-repl)
  (let* ((proj-key (hol-light--project-key))
         (args (list "LINE_EDITOR=env" hol-light-script))
         (neocaml-repl-flavor 'ocaml)
         (neocaml-repl-program-name "env")
         (neocaml-repl-program-args args))
    (neocaml-repl-switch-to-repl)
    ;; Keep `neocaml-repl-restart' using HOL Light inside this REPL buffer.
    (setq-local neocaml-repl-flavor 'ocaml
                neocaml-repl-program-name "env"
                neocaml-repl-program-args args
                hol-light--repl-p t
                hol-light--repl-project proj-key)
    (hol-light-completion-mode 1)
    (hol-light--enable-project-buffers proj-key)))

(defalias 'bongjun/hol-light-repl #'hol-light-repl)

(defun hol-light--ocaml-escape-string (s)
  "Escape string S for inclusion inside an OCaml string literal."
  (replace-regexp-in-string
   "\"" "\\\""
   (replace-regexp-in-string "\\\\" "\\\\" s nil t)
   nil t))

(defun hol-light--load-theorems-tsv (file)
  "Load theorem names and statements from TSV FILE into `hol-light--live-theorems'."
  (let ((count 0))
    (clrhash hol-light--live-theorems)
    (with-temp-buffer
      (insert-file-contents file)
      (goto-char (point-min))
      (while (not (eobp))
        (let* ((line (buffer-substring-no-properties
                      (line-beginning-position) (line-end-position)))
               (sep (string-search "\t" line)))
          (when sep
            (let ((name (substring line 0 sep))
                  (stmt (substring line (1+ sep))))
              (unless (or (string-empty-p name) (string= name "it"))
                (puthash name stmt hol-light--live-theorems)
                (setq count (1+ count))))))
        (forward-line 1)))
    (setq hol-light--candidates nil)
    count))

;;;###autoload
(defun hol-light-refresh-theorems (&optional skip-update-db)
  "Refresh HOL Light theorem completions from `!theorems' in the live REPL.
By default, runs `needs \"update_database.ml\";; update_database ();;' first
so newly loaded libraries (e.g. `Multivariate/') and proved theorems are
included.  With prefix argument SKIP-UPDATE-DB, dump `!theorems' as-is."
  (interactive "P")
  (require 'comint)
  (let ((repl-buf (hol-light--find-repl-buffer)))
    (unless repl-buf
      (user-error "No live HOL Light REPL buffer found (start one with M-x hol-light-repl)"))
    (let* ((proc (get-buffer-process repl-buf))
           (base (let ((default-directory
                        (buffer-local-value 'default-directory repl-buf)))
                   (make-nearby-temp-file "hol-light-theorems-")))
           (tmp-file (concat base ".tmp"))
           (out-file (concat base ".tsv"))
           (tmp-local (hol-light--ocaml-escape-string (file-local-name tmp-file)))
           (out-local (hol-light--ocaml-escape-string (file-local-name out-file)))
           (prefix (if skip-update-db
                       ""
                     "needs \"update_database.ml\";; update_database ();; "))
           (code
            (format
             "%s(let oc = open_out \"%s\" in List.iter (fun (n, th) -> let s = String.map (fun c -> if c = '\\n' || c = '\\r' || c = '\\t' then ' ' else c) (string_of_thm th) in output_string oc n; output_char oc '\\t'; output_string oc s; output_char oc '\\n') !theorems; close_out oc; Sys.rename \"%s\" \"%s\");;\n"
             prefix tmp-local tmp-local out-local))
           (deadline (+ (float-time) hol-light-refresh-timeout))
           (timer nil))
      (ignore-errors (delete-file base))
      (comint-send-string proc code)
      (message "HOL Light: refreshing theorems from %s..." (buffer-name repl-buf))
      (setq timer
            (run-with-timer
             0.25 0.25
             (lambda ()
               (cond
                ((file-exists-p out-file)
                 (cancel-timer timer)
                 (unwind-protect
                     (let ((count (hol-light--load-theorems-tsv out-file)))
                       (message "HOL Light: loaded %d theorems from %s"
                                count (buffer-name repl-buf)))
                   (ignore-errors (delete-file out-file))
                   (ignore-errors (delete-file tmp-file))))
                ((> (float-time) deadline)
                 (cancel-timer timer)
                 (ignore-errors (delete-file tmp-file))
                 (message "HOL Light: timed out waiting for `!theorems' refresh (is the REPL busy?)")))))))))

(provide 'hol-light-repl)
;;; hol-light-repl.el ends here
