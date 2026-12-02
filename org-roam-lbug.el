;;; org-roam-lbug.el --- LadybugDB knowledge graph mirror of org-roam -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Semyon Sinchenko

;; Author: Semyon Sinchenko <ssinchenko@apache.org>
;; Version: 0.1.0
;; Package-Requires: ((emacs "30.1") (org-roam "2.3.0"))
;; Keywords: outlines, hypermedia, tools
;; URL: https://github.com/SemyonSinchenko/org-roam-ladybug

;; This file is not part of GNU Emacs.
;; SPDX-License-Identifier: WTFPL

;;; Commentary:

;; Keeps a LadybugDB (https://ladybugdb.com) graph database in sync with
;; an org-roam directory, so that LLM agents can query the knowledge
;; graph with Cypher through the `lbug' CLI.
;;
;; The org files stay the single source of truth.  The .lbug file is a
;; disposable, derived snapshot: every sync rebuilds it from scratch into
;; a temporary file and atomically renames it into place, so readers
;; (opened read-only) never see a half-written database.
;;
;; Extraction runs in a separate `emacs --batch' process
;; (see `org-roam-lbug-build') which runs the real `org-roam-db-sync'
;; against a private SQLite cache.  The user's own org-roam.db is never
;; touched, and node/link semantics are exactly org-roam's.
;;
;; Entry points:
;;   `org-roam-lbug-sync-db'        - (re)build the snapshot, async.
;;   `org-roam-lbug-autosync-mode'  - rebuild after org-roam updates.
;;   `org-roam-lbug-query'          - run a read-only Cypher query.
;;   `org-roam-lbug-staleness'      - which files changed since the build.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'org-roam)

(defgroup org-roam-lbug nil
  "LadybugDB mirror of the org-roam graph."
  :group 'org-roam
  :prefix "org-roam-lbug-")

(defcustom org-roam-lbug-executable "lbug"
  "Name or path of the LadybugDB CLI."
  :type 'string)

(defcustom org-roam-lbug-db-file
  (locate-user-emacs-file "org-roam-lbug/org-roam.lbug")
  "Path of the LadybugDB snapshot."
  :type 'file)

(defcustom org-roam-lbug-cache-db-file
  (locate-user-emacs-file "org-roam-lbug/cache.db")
  "Private org-roam SQLite cache used by the extractor.
This is never the user's `org-roam-db-location'."
  :type 'file)

(defcustom org-roam-lbug-emacs-executable
  (expand-file-name invocation-name invocation-directory)
  "Emacs binary used to run the batch extractor."
  :type 'file)

(defcustom org-roam-lbug-batch-init-file nil
  "Optional elisp file loaded by the batch extractor before parsing.
Use it for settings that change how Org parses your files and that
cannot be forwarded via `org-roam-lbug-batch-variables'."
  :type '(choice (const nil) file))

(defcustom org-roam-lbug-batch-variables
  '(org-roam-file-exclude-regexp
    org-roam-file-extensions
    org-roam-db-extra-links-elements
    org-roam-db-extra-links-exclude-keys
    org-roam-db-node-include-function
    org-roam-list-files-commands
    org-todo-keywords
    org-use-tag-inheritance
    org-tags-exclude-from-inheritance
    org-link-abbrev-alist
    ;; Export rules (see `org-roam-lbug-export').
    org-export-exclude-tags
    org-export-select-tags
    org-export-with-tasks
    org-export-with-archived-trees
    org-export-with-drawers
    org-export-with-planning
    org-export-with-clocks
    org-export-with-inlinetasks
    org-export-use-babel
    org-babel-default-header-args
    org-roam-lbug-export-backend
    org-roam-lbug-export-keep-blocks)
  "Variables whose values are forwarded to the batch extractor.
Only values that can be printed readably are forwarded."
  :type '(repeat symbol))

(defcustom org-roam-lbug-hub-tags '("umbrella")
  "Tags that mark hub nodes (Node.is_hub in the graph)."
  :type '(repeat string))

(defcustom org-roam-lbug-query-timeout 30
  "Seconds before a `lbug' query is killed."
  :type 'integer)

(defcustom org-roam-lbug-sync-timeout 600
  "Seconds before a sync process is killed."
  :type 'integer)

(defcustom org-roam-lbug-autosync-idle-delay 3
  "Idle seconds to wait after an org-roam update before syncing."
  :type 'number)

(defconst org-roam-lbug-indexer-version "2"
  "Version of the extraction logic and graph schema.
Bump this when the schema or the extractor output changes, so existing
snapshots are recognized as outdated.")

(define-error 'org-roam-lbug-error "org-roam-lbug error")
(define-error 'org-roam-lbug-query-error "LadybugDB query failed" 'org-roam-lbug-error)
(define-error 'org-roam-lbug-rejected "Query rejected" 'org-roam-lbug-error)

;;;; Schema

(defconst org-roam-lbug-schema-ddl
  '("CREATE NODE TABLE Node(id STRING PRIMARY KEY, title STRING, file STRING, level INT64, pos INT64, olp STRING[], todo STRING, priority STRING, scheduled STRING, deadline STRING, tags STRING[], aliases STRING[], refs STRING[], is_hub BOOLEAN, created TIMESTAMP, modified TIMESTAMP, body STRING)"
    "CREATE NODE TABLE File(path STRING PRIMARY KEY, title STRING, hash STRING, mtime DOUBLE)"
    "CREATE REL TABLE LINKS(FROM Node TO Node, count INT64, context STRING)"
    "CREATE REL TABLE CHILD_OF(FROM Node TO Node)"
    "CREATE NODE TABLE _Meta(key STRING PRIMARY KEY, value STRING)")
  "DDL statements of the graph schema.")

(defconst org-roam-lbug-schema-description
  "Graph schema (LadybugDB, Cypher):
  (:Node {id, title, file, level, pos, olp, todo, priority, scheduled, deadline,
          tags, aliases, refs, is_hub, created, modified, body})
    - one org-roam node: a file (level 0) or a headline with an :ID: (level > 0)
    - id: org-roam UUID; file: path relative to the roam directory
    - tags, aliases, refs, olp: STRING[] (tags include inherited/file tags)
    - is_hub: BOOLEAN, true for hub (umbrella) nodes that group related notes
    - created, modified: TIMESTAMP (created may be NULL)
    - body: the note's org-mode text (may be long; prefer selecting title first)
  (:Node)-[:LINKS {count, context}]->(:Node)
    - an org [[id:...]] link written in the source note;
      count = occurrences, context = text around the first occurrence
  (:Node)-[:CHILD_OF]->(:Node)   headline node -> its enclosing node
  (:File {path, title, hash, mtime})  bookkeeping, rarely needed
Cypher dialect (LadybugDB, Kuzu-like; NOT Neo4j):
  - string match is case-sensitive: lower(n.title) CONTAINS 'rust';
    concatenation: 'a' + 'b' or concat('a', 'b') (no ||); regexp_matches(s, re)
  - lists: 'llm' IN n.tags, size(n.tags), list_transform(xs, x -> x.title);
    list comprehensions [x IN xs | ...] are NOT supported
  - dates: n.created >= timestamp('2026-04-01'), date_part('month', n.created)
  - subqueries: COUNT { MATCH (m)-[:LINKS]->(n) }, EXISTS { MATCH (n)-[:LINKS]-() }
  - paths: (a)-[:LINKS*1..3]-(b); shortest: (a)-[:LINKS* SHORTEST 1..6]-(b);
    titles along a path p: properties(nodes(p), 'title'); hops: length(p)
  - NOT supported: pattern comprehensions [(a)-->(b) | ...], count(*) FILTER (...),
    APOC, shortestPath(), SQL. Use COUNT {...}, sum(CASE WHEN ... THEN 1 ELSE 0 END)
    or collect() instead."
  "Human/LLM-readable description of the graph schema.")

;;;; Text helpers

(defun org-roam-lbug-plain-links (text)
  "Replace Org links in TEXT by their description (or target)."
  (replace-regexp-in-string
   "\\[\\[\\([^]]+\\)\\]\\(?:\\[\\([^]]+\\)\\]\\)?\\]"
   (lambda (m)
     (save-match-data
       (string-match "\\[\\[\\([^]]+\\)\\]\\(?:\\[\\([^]]+\\)\\]\\)?\\]" m)
       (or (match-string 2 m) (match-string 1 m))))
   text t t))

(defun org-roam-lbug-json (object)
  "Serialize OBJECT to a JSON (multibyte) string.
`json-serialize' returns unibyte UTF-8 bytes in Emacs 30, which would
be mangled when inserted into buffers or re-encoded by callers."
  (decode-coding-string (json-serialize object :null-object :null :false-object :false)
                        'utf-8 t))

;;;; Process plumbing

(defun org-roam-lbug--history-dir ()
  "Directory for lbug shell history, kept out of the user's cwd."
  (let ((dir (expand-file-name "org-roam-lbug-history" temporary-file-directory)))
    (make-directory dir t)
    dir))

(defun org-roam-lbug--lbug-args (db-file &optional read-only)
  "Command-line arguments to run `lbug' on DB-FILE non-interactively.
With READ-ONLY, open the database read-only."
  (append (list (expand-file-name db-file))
          (when read-only '("-r"))
          (list "--no_agent" "-m" "csv" "-s" "-b"
                "-p" (org-roam-lbug--history-dir))))

(defun org-roam-lbug--call (program args input timeout)
  "Run PROGRAM with ARGS feeding INPUT on stdin; wait at most TIMEOUT s.
Return (EXIT-CODE STDOUT STDERR).
Works in batch and interactive sessions.  Signal `org-roam-lbug-error'
on timeout."
  (let* ((buf (generate-new-buffer " *org-roam-lbug-out*"))
         (err (generate-new-buffer " *org-roam-lbug-err*"))
         (stderr (make-pipe-process :name "org-roam-lbug-stderr"
                                    :buffer err :noquery t
                                    :sentinel #'ignore))
         (proc (make-process :name "org-roam-lbug"
                             :buffer buf
                             :command (cons program args)
                             :connection-type 'pipe
                             :noquery t
                             :coding 'utf-8
                             :stderr stderr
                             :sentinel #'ignore))
         (deadline (+ (float-time) timeout)))
    (unwind-protect
        (progn
          (when input (process-send-string proc input))
          (process-send-eof proc)
          (while (and (process-live-p proc) (< (float-time) deadline))
            (accept-process-output proc 0.05))
          (when (process-live-p proc)
            (delete-process proc)
            (signal 'org-roam-lbug-error
                    (list (format "%s timed out after %ss" program timeout))))
          ;; Drain any output that arrived together with the exit.
          (while (accept-process-output proc 0))
          (list (process-exit-status proc)
                (with-current-buffer buf (buffer-string))
                (with-current-buffer err (buffer-string))))
      (when (process-live-p proc) (delete-process proc))
      (delete-process stderr)
      (kill-buffer buf)
      (kill-buffer err))))

(defun org-roam-lbug--parse-csv (text)
  "Parse RFC 4180 CSV TEXT into a list of rows (lists of strings)."
  (let ((rows nil) (row nil) (i 0) (n (length text)))
    (while (< i n)
      (if (eq (aref text i) ?\")
          (let ((parts nil) (j (1+ i)) (done nil))
            (while (not done)
              (let ((q (string-search "\"" text j)))
                (cond
                 ((null q) (push (substring text j) parts) (setq j n done t))
                 ((and (< (1+ q) n) (eq (aref text (1+ q)) ?\"))
                  (push (substring text j (1+ q)) parts) (setq j (+ q 2)))
                 (t (push (substring text j q) parts) (setq j (1+ q) done t)))))
            (push (apply #'concat (nreverse parts)) row)
            (setq i j))
        (let ((j i))
          (while (and (< j n) (not (memq (aref text j) '(?, ?\n ?\r))))
            (setq j (1+ j)))
          (push (substring text i j) row)
          (setq i j)))
      (cond
       ((>= i n))
       ((eq (aref text i) ?,)
        (setq i (1+ i))
        (when (>= i n) (push "" row)))
       (t
        (when (eq (aref text i) ?\r) (setq i (1+ i)))
        (when (and (< i n) (eq (aref text i) ?\n)) (setq i (1+ i)))
        (push (nreverse row) rows)
        (setq row nil))))
    (when row (push (nreverse row) rows))
    (nreverse rows)))

(defun org-roam-lbug--run-lbug (input db-file read-only timeout &optional script)
  "Feed INPUT to `lbug' on DB-FILE; return its stdout.
Open it READ-ONLY if requested; give up after TIMEOUT seconds.
Signal `org-roam-lbug-query-error' if lbug reports an error.  Unless
SCRIPT (many statements, no data output), an error is only recognized
at the start of stdout, so note text in results cannot fake one."
  (pcase-let ((`(,code ,out ,err)
               (org-roam-lbug--call org-roam-lbug-executable
                                    (org-roam-lbug--lbug-args db-file read-only)
                                    input timeout)))
    (unless (zerop code)
      (signal 'org-roam-lbug-error
              (list (format "lbug exited with %s: %s" code (string-trim (concat out err))))))
    (dolist (text (list err out))
      (when (string-match (if script "^Error: \\(.*\\)$" "\\`[ \t\n]*Error: \\(.*\\)$")
                          text)
        (signal 'org-roam-lbug-query-error (list (match-string 1 text)))))
    out))

(defun org-roam-lbug-execute (cypher &optional db-file read-only timeout)
  "Run the single statement CYPHER on DB-FILE without any guard.
Open the database READ-ONLY if requested; TIMEOUT is in seconds.
Return the result as a list of alists (column symbol -> string).
Values are strings as printed by lbug (NULL is \"\").  Results use the
CSV output mode, because lbug 0.23's JSON mode drops repeated values
of factorized columns.  Internal: for trusted statements only."
  (let* ((stmt (string-trim-right (string-trim-right cypher) ";"))
         (out (org-roam-lbug--run-lbug (concat stmt ";\n")
                                       (or db-file org-roam-lbug-db-file)
                                       read-only
                                       (or timeout org-roam-lbug-query-timeout)))
         (rows (org-roam-lbug--parse-csv out))
         (header (mapcar #'intern (car rows))))
    (cl-loop for row in (cdr rows)
             unless (equal row '(""))
             collect (cl-mapcar #'cons header row))))

;;;; Query guard

(defconst org-roam-lbug--forbidden-keywords
  '("COPY" "LOAD" "INSTALL" "ATTACH" "DETACH" "USE" "EXPORT" "IMPORT"
    "CHECKPOINT" "BEGIN" "COMMIT" "ROLLBACK")
  "Keywords never allowed in agent-supplied Cypher.
Read-only mode alone does not stop `COPY ... TO' (writes files),
`LOAD FROM' (reads files) or `INSTALL'/`LOAD EXTENSION' (network,
native code).")

(defconst org-roam-lbug--write-keywords
  '("CREATE" "MERGE" "SET" "DELETE" "DETACH" "DROP" "ALTER" "REMOVE")
  "Keywords of mutating statements.")

(defun org-roam-lbug--strip-literals (cypher)
  "Return CYPHER with string literals, quoted names and comments blanked."
  (with-temp-buffer
    (insert cypher)
    (goto-char (point-min))
    (let ((out (list)))
      (while (not (eobp))
        (let ((c (char-after)))
          (cond
           ((memq c '(?' ?\" ?`))
            (forward-char)
            (while (and (not (eobp)) (not (eq (char-after) c)))
              (when (eq (char-after) ?\\) (forward-char))
              (unless (eobp) (forward-char)))
            (unless (eobp) (forward-char))
            (push "''" out))
           ((looking-at "//[^\n]*")
            (goto-char (match-end 0)) (push " " out))
           ((looking-at "/\\*\\(?:.\\|\n\\)*?\\*/")
            (goto-char (match-end 0)) (push " " out))
           (t (push (string c) out) (forward-char)))))
      (apply #'concat (nreverse out)))))

(defun org-roam-lbug-check-cypher (cypher &optional allow-write)
  "Signal `org-roam-lbug-rejected' unless CYPHER is acceptable.
Only a single statement is allowed.  Without ALLOW-WRITE, mutating
statements are rejected too (the database is also opened read-only)."
  (let* ((code (org-roam-lbug--strip-literals cypher))
         (case-fold-search t)
         (body (string-trim-right (string-trim code) "[ \t\n;]+")))
    (when (string-empty-p body)
      (signal 'org-roam-lbug-rejected (list "empty query")))
    (when (string-match-p ";" body)
      (signal 'org-roam-lbug-rejected (list "only one statement per call is allowed")))
    (dolist (kw (append org-roam-lbug--forbidden-keywords
                        (unless allow-write org-roam-lbug--write-keywords)))
      (when (string-match-p (concat "\\_<" kw "\\_>") body)
        (signal 'org-roam-lbug-rejected
                (list (format "keyword %s is not allowed%s" kw
                              (if (member kw org-roam-lbug--write-keywords)
                                  " (the graph is read-only)" ""))))))))

(defun org-roam-lbug-query (cypher &optional db-file allow-write)
  "Run agent-supplied CYPHER on DB-FILE after validating it.
Opens the database read-only unless ALLOW-WRITE.  Return a list of
alists, see `org-roam-lbug-execute'."
  (org-roam-lbug-check-cypher cypher allow-write)
  (let ((db (or db-file org-roam-lbug-db-file)))
    (unless (file-exists-p db)
      (signal 'org-roam-lbug-error
              (list (format "No graph at %s; run `org-roam-lbug-sync-db'" db))))
    (org-roam-lbug-execute cypher db (not allow-write))))

;;;; Snapshot metadata and staleness

(defun org-roam-lbug-meta (&optional db-file)
  "Return the _Meta table of DB-FILE as an alist of strings, or nil."
  (let ((db (or db-file org-roam-lbug-db-file)))
    (when (file-exists-p db)
      (condition-case nil
          (mapcar (lambda (row) (cons (alist-get 'key row) (alist-get 'value row)))
                  (org-roam-lbug-execute
                   "MATCH (m:_Meta) RETURN m.key AS key, m.value AS value"
                   db t))
        (org-roam-lbug-error nil)))))

(defun org-roam-lbug--file-mtime (file)
  "Modification time of FILE as a float."
  (float-time (file-attribute-modification-time (file-attributes file))))

(defun org-roam-lbug-staleness (&optional db-file roam-dir)
  "Compare the snapshot DB-FILE with the org files under ROAM-DIR.
Return a plist (:missing BOOL :outdated BOOL :changed FILES :added FILES
:deleted FILES :built-at STRING).  FILES are relative paths.  Files
are compared by mtime first and by org-roam's content hash second."
  (let* ((db (or db-file org-roam-lbug-db-file))
         (org-roam-directory (or roam-dir org-roam-directory))
         (meta (org-roam-lbug-meta db)))
    (if (null meta)
        (list :missing t)
      (let ((known (make-hash-table :test #'equal))
            changed added deleted)
        (dolist (row (org-roam-lbug-execute
                      "MATCH (f:File) RETURN f.path AS path, f.hash AS hash, f.mtime AS mtime"
                      db t))
          (puthash (alist-get 'path row) row known))
        (dolist (abs (org-roam-list-files))
          (let* ((rel (file-relative-name abs org-roam-directory))
                 (row (gethash rel known)))
            (cond
             ((null row) (push rel added))
             ((< (abs (- (org-roam-lbug--file-mtime abs)
                         (string-to-number (alist-get 'mtime row))))
                 1e-3))
             ((not (equal (org-roam-db--file-hash abs) (alist-get 'hash row)))
              (push rel changed)))
            (remhash rel known)))
        (setq deleted (hash-table-keys known))
        (list :missing nil
              :outdated (not (equal (alist-get "indexer_version" meta nil nil #'equal)
                                    org-roam-lbug-indexer-version))
              :changed (sort changed #'string<)
              :added (sort added #'string<)
              :deleted (sort deleted #'string<)
              :built-at (alist-get "built_at" meta nil nil #'equal))))))

(defun org-roam-lbug-staleness-count (staleness)
  "Number of out-of-sync files in STALENESS."
  (+ (length (plist-get staleness :changed))
     (length (plist-get staleness :added))
     (length (plist-get staleness :deleted))))

(defun org-roam-lbug-staleness-warning (staleness)
  "A one-paragraph warning for STALENESS, or nil when in sync."
  (cond
   ((plist-get staleness :missing)
    "WARNING: the knowledge graph has not been built yet.")
   ((plist-get staleness :outdated)
    "WARNING: the knowledge graph was built by an older indexer and needs a rebuild.")
   ((> (org-roam-lbug-staleness-count staleness) 0)
    (let* ((files (append (plist-get staleness :changed)
                          (plist-get staleness :added)
                          (plist-get staleness :deleted)))
           (shown (seq-take files 5)))
      (format "WARNING: knowledge graph is out of sync on %d file(s) (%d changed, %d added, %d deleted; snapshot built %s): %s%s"
              (length files)
              (length (plist-get staleness :changed))
              (length (plist-get staleness :added))
              (length (plist-get staleness :deleted))
              (plist-get staleness :built-at)
              (string-join shown ", ")
              (if (> (length files) 5) ", ..." ""))))))

;;;; Sync (batch subprocess)

(defvar org-roam-lbug--sync-process nil
  "The running sync process, if any.")

(defvar org-roam-lbug--sync-pending nil
  "Non-nil when another sync was requested while one was running.")

(defvar org-roam-lbug--sync-callbacks nil
  "Functions called with (SUCCESS MESSAGE) when the running sync ends.")

(defvar org-roam-lbug-after-sync-hook nil
  "Hook run after a successful sync.")

(defun org-roam-lbug--readable-p (value)
  "Non-nil if VALUE survives a print/read round trip."
  (condition-case nil
      (let ((print-length nil) (print-level nil))
        (equal value (car (read-from-string (prin1-to-string value)))))
    (error nil)))

(defun org-roam-lbug--batch-config ()
  "Plist describing a build, passed to the batch extractor."
  (list :roam-dir (expand-file-name org-roam-directory)
        :db-file (expand-file-name org-roam-lbug-db-file)
        :cache-db (expand-file-name org-roam-lbug-cache-db-file)
        :lbug org-roam-lbug-executable
        :hub-tags org-roam-lbug-hub-tags
        :init-file (and org-roam-lbug-batch-init-file
                        (expand-file-name org-roam-lbug-batch-init-file))
        :variables (cl-loop for sym in org-roam-lbug-batch-variables
                            when (and (boundp sym)
                                      (org-roam-lbug--readable-p (symbol-value sym)))
                            collect (cons sym (symbol-value sym)))))

(defun org-roam-lbug--batch-command (config-file &optional full)
  "Command line running the extractor on CONFIG-FILE.
With FULL, the extractor drops its private org-roam cache first."
  (let ((lib (file-name-directory (locate-library "org-roam-lbug-build"))))
    (list org-roam-lbug-emacs-executable "-Q" "--batch"
          "--eval" (format "(setq load-path (append '%S load-path))"
                           (cons lib (seq-filter #'file-directory-p load-path)))
          "-l" "org-roam-lbug-build"
          "-f" "org-roam-lbug-build-batch-main"
          config-file
          (if full "full" "incremental"))))

(defun org-roam-lbug--finish-sync (success msg)
  "Report the end of a sync with SUCCESS and MSG; start a pending one."
  (setq org-roam-lbug--sync-process nil)
  (let ((callbacks org-roam-lbug--sync-callbacks))
    (setq org-roam-lbug--sync-callbacks nil)
    (if success
        (progn (message "org-roam-lbug: %s" msg)
               (run-hooks 'org-roam-lbug-after-sync-hook))
      (message "org-roam-lbug: sync failed: %s" msg))
    (dolist (cb callbacks) (funcall cb success msg)))
  (when org-roam-lbug--sync-pending
    (setq org-roam-lbug--sync-pending nil)
    (org-roam-lbug-sync-db)))

;;;###autoload
(defun org-roam-lbug-sync-db (&optional full callback)
  "Rebuild the LadybugDB snapshot from `org-roam-directory', asynchronously.
With prefix argument FULL, also drop the private org-roam cache, so
every file is re-parsed.  CALLBACK, if non-nil, is called with
\(SUCCESS MESSAGE) when done.  If a sync is already running, another
one is queued."
  (interactive "P")
  (when callback (push callback org-roam-lbug--sync-callbacks))
  (if (process-live-p org-roam-lbug--sync-process)
      (setq org-roam-lbug--sync-pending t)
    (let* ((config-file (make-temp-file "org-roam-lbug-config" nil ".eld"))
           (buf (get-buffer-create " *org-roam-lbug-sync*")))
      (with-temp-file config-file
        (let ((print-length nil) (print-level nil))
          (prin1 (org-roam-lbug--batch-config) (current-buffer))))
      (with-current-buffer buf (erase-buffer))
      (setq org-roam-lbug--sync-process
            (make-process
             :name "org-roam-lbug-sync"
             :buffer buf
             :command (org-roam-lbug--batch-command config-file full)
             :connection-type 'pipe
             :noquery t
             :sentinel (apply-partially #'org-roam-lbug--sync-sentinel config-file)))
      (run-with-timer org-roam-lbug-sync-timeout nil
                      (lambda (proc)
                        (when (process-live-p proc) (delete-process proc)))
                      org-roam-lbug--sync-process))))

(defun org-roam-lbug--sync-sentinel (config-file proc _event)
  "Finish the sync run by PROC once it exits; delete CONFIG-FILE."
  (unless (process-live-p proc)
    (ignore-errors (delete-file config-file))
    (let ((out (with-current-buffer (process-buffer proc) (buffer-string))))
      (if (and (eq (process-status proc) 'exit)
               (zerop (process-exit-status proc)))
          (org-roam-lbug--finish-sync
           t (if (string-match "^org-roam-lbug: \\(built .*\\)$" out)
                 (match-string 1 out)
               "built"))
        (org-roam-lbug--finish-sync
         nil (car (last (split-string (string-trim out) "\n"))))))))

(defun org-roam-lbug-sync-db-wait (&optional full)
  "Run `org-roam-lbug-sync-db' with FULL and block until it finishes.
Return (SUCCESS . MESSAGE)."
  (let (result)
    (org-roam-lbug-sync-db full (lambda (ok msg) (setq result (cons ok msg))))
    (while (null result)
      (accept-process-output nil 0.1))
    result))

;;;; Autosync

(defvar org-roam-lbug--autosync-timer nil
  "Pending debounced sync timer.")

(defun org-roam-lbug--schedule-sync (&rest _)
  "Schedule a debounced sync after the user is idle."
  (when (timerp org-roam-lbug--autosync-timer)
    (cancel-timer org-roam-lbug--autosync-timer))
  (setq org-roam-lbug--autosync-timer
        (run-with-idle-timer org-roam-lbug-autosync-idle-delay nil
                             (lambda ()
                               (setq org-roam-lbug--autosync-timer nil)
                               (org-roam-lbug-sync-db)))))

;;;###autoload
(define-minor-mode org-roam-lbug-autosync-mode
  "Rebuild the LadybugDB snapshot after org-roam updates its database.
Triggers on `org-roam-db-update-file' (file saves) and
`org-roam-db-sync', debounced by `org-roam-lbug-autosync-idle-delay'.
Changes made outside this Emacs are not seen until the next sync."
  :global t
  :group 'org-roam-lbug
  (if org-roam-lbug-autosync-mode
      (progn
        (advice-add 'org-roam-db-update-file :after #'org-roam-lbug--schedule-sync)
        (advice-add 'org-roam-db-sync :after #'org-roam-lbug--schedule-sync))
    (advice-remove 'org-roam-db-update-file #'org-roam-lbug--schedule-sync)
    (advice-remove 'org-roam-db-sync #'org-roam-lbug--schedule-sync)))

(provide 'org-roam-lbug)
;;; org-roam-lbug.el ends here
