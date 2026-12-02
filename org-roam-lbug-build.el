;;; org-roam-lbug-build.el --- Build the LadybugDB snapshot -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Semyon Sinchenko
;; SPDX-License-Identifier: WTFPL

;;; Commentary:

;; The extractor.  Normally runs in a separate `emacs --batch' process
;; started by `org-roam-lbug-sync-db', but `org-roam-lbug-build' can be
;; called directly from any Emacs that does not use org-roam itself
;; (e.g. the MCP server).
;;
;; Steps:
;;  1. `org-roam-db-sync' into a private SQLite cache, so nodes, links,
;;     tags, aliases and refs follow org-roam's own rules exactly;
;;  2. read the cache and, per file, cut each node's body text and the
;;     context of each link out of the Org buffer;
;;  3. write a Cypher script, load it into a fresh database file and
;;     atomically rename it over the snapshot.

;;; Code:

(require 'org-roam-lbug)
(require 'org-roam-lbug-export)
(require 'org)

(defconst org-roam-lbug-build--batch-size 200
  "Rows per UNWIND statement.")

(defconst org-roam-lbug-build--context-chars 300
  "Max characters of text kept around a link.")

;;;; Cypher literals

(defun org-roam-lbug-build--str (s)
  "Cypher literal for string S (or NULL)."
  (if (null s)
      "CAST(NULL AS STRING)"
    (concat "'"
            (replace-regexp-in-string
             "[\\'\n\r\t[:cntrl:]]"
             (lambda (m)
               (pcase m
                 ("\\" "\\\\") ("'" "\\'") ("\n" "\\n") ("\r" "\\r") ("\t" "\\t")
                 (_ " ")))
             (substring-no-properties (format "%s" s)) t t)
            "'")))

(defun org-roam-lbug-build--strs (list)
  "Cypher literal for a STRING[] holding LIST."
  (format "CAST([%s] AS STRING[])"
          (mapconcat #'org-roam-lbug-build--str list ",")))

(defun org-roam-lbug-build--ts (time-string)
  "Cypher literal for a TIMESTAMP from TIME-STRING (or NULL)."
  (if time-string
      (format "timestamp(%s)" (org-roam-lbug-build--str time-string))
    "CAST(NULL AS TIMESTAMP)"))

(defun org-roam-lbug-build--int (n)
  "Cypher literal for integer N."
  (if n (format "%d" n) "CAST(NULL AS INT64)"))

(defun org-roam-lbug-build--unwind (rows render statement)
  "Statements inserting ROWS in batches.
RENDER maps a row to a Cypher map literal; STATEMENT is the clause
following `UNWIND [...] AS r'."
  (let (out)
    (while rows
      (let ((chunk (seq-take rows org-roam-lbug-build--batch-size)))
        (setq rows (nthcdr org-roam-lbug-build--batch-size rows))
        (push (format "UNWIND [%s] AS r %s;"
                      (mapconcat render chunk ",") statement)
              out)))
    (nreverse out)))

;;;; Extraction helpers

(defun org-roam-lbug-build--group (rows)
  "Hash table from the car of each of ROWS to the list of their cadrs."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (row rows)
      (push (cadr row) (gethash (car row) table)))
    (maphash (lambda (k v) (puthash k (nreverse v) table)) table)
    table))

(defun org-roam-lbug-build--created (file properties)
  "Creation time of a node in FILE with PROPERTIES, as a string or nil.
Uses a CREATED property if present, else org-roam's default file
name prefix YYYYMMDDHHMMSS."
  (or (when-let* ((p (cdr (assoc "CREATED" properties))))
        (ignore-errors
          (format-time-string "%F %T" (org-time-string-to-time p))))
      (let ((base (file-name-nondirectory file)))
        (when (string-match "\\`\\([0-9]\\{4\\}\\)\\([0-9]\\{2\\}\\)\\([0-9]\\{2\\}\\)\\([0-9]\\{2\\}\\)\\([0-9]\\{2\\}\\)\\([0-9]\\{2\\}\\)" base)
          (format "%s-%s-%s %s:%s:%s"
                  (match-string 1 base) (match-string 2 base) (match-string 3 base)
                  (match-string 4 base) (match-string 5 base) (match-string 6 base))))))

(defun org-roam-lbug-build--clean-body (text)
  "Strip property drawers and keyword lines from Org TEXT."
  (let ((case-fold-search t))
    (setq text (replace-regexp-in-string
                "^[ \t]*:PROPERTIES:[ \t]*\n\\(?:.*\n\\)*?[ \t]*:END:[ \t]*\\(?:\n\\|\\'\\)" "" text))
    (setq text (replace-regexp-in-string
                "^[ \t]*#\\+[[:alnum:]_-]+:.*\\(?:\n\\|\\'\\)" "" text))
    (setq text (replace-regexp-in-string "\n\\{3,\\}" "\n\n" text))
    (string-trim text)))

(defun org-roam-lbug-build--context (pos)
  "Plain text of the line around POS in the current buffer."
  (save-excursion
    (goto-char pos)
    (let* ((bol (line-beginning-position))
           (eol (line-end-position))
           (half (/ org-roam-lbug-build--context-chars 2))
           (beg (max bol (- pos half)))
           (end (min eol (+ pos half))))
      (string-trim
       (org-roam-lbug-plain-links
        (buffer-substring-no-properties beg end))))))

(defun org-roam-lbug-build--subtract (start end holes)
  "Text from START to END in the current buffer minus HOLES.
HOLES is a list of (BEG . END) ranges."
  (let ((pieces nil)
        (cursor start))
    (dolist (h (sort (copy-sequence holes) (lambda (a b) (< (car a) (car b)))))
      (when (> (car h) cursor)
        (push (buffer-substring-no-properties cursor (min (car h) end)) pieces))
      (setq cursor (max cursor (cdr h))))
    (when (< cursor end)
      (push (buffer-substring-no-properties cursor end) pieces))
    (apply #'concat (nreverse pieces))))

(defun org-roam-lbug-build--scan-file (file nodes links)
  "Compute bodies, parents and link contexts for FILE.
NODES are node rows of FILE: (id level pos).  LINKS are link rows whose
source is in FILE: (source dest pos).  Text that Org export would drop
is left out (see `org-roam-lbug-export-excluded-ranges').  Return a
plist with :bodies (hash id -> text), :parents (alist child -> parent),
:contexts (hash (source . dest) -> text) and :hidden (the LINKS rows
inside dropped text)."
  (let ((bodies (make-hash-table :test #'equal))
        (contexts (make-hash-table :test #'equal))
        (parents nil)
        (hidden nil))
    (with-temp-buffer
      (insert-file-contents file)
      (let ((org-mode-hook nil))
        (delay-mode-hooks (org-mode)))
      (let ((excluded (condition-case err
                          (org-roam-lbug-export-excluded-ranges)
                        (error (message "org-roam-lbug: export rules failed on %s: %s"
                                        file (error-message-string err))
                               nil))))
      ;; Region of every node: (id level beg end body-beg).
      (let ((regions
             (mapcar
              (lambda (n)
                (pcase-let ((`(,id ,level ,pos) n))
                  (if (zerop level)
                      (list id level (point-min) (point-max) (point-min))
                    (save-excursion
                      (goto-char pos)
                      (org-back-to-heading t)
                      (let ((beg (point)))
                        (list id level beg
                              (save-excursion (org-end-of-subtree t t) (point))
                              (line-beginning-position 2)))))))
              nodes)))
        (dolist (r regions)
          (pcase-let ((`(,id ,level ,beg ,end ,body-beg) r))
            (let ((inner (seq-filter (lambda (o)
                                       (and (not (eq o r))
                                            (> (nth 1 o) level)
                                            (>= (nth 2 o) beg)
                                            (<= (nth 3 o) end)))
                                     regions)))
              (puthash id
                       (org-roam-lbug-build--clean-body
                        (org-roam-lbug-build--subtract
                         body-beg end
                         (append excluded
                                 (mapcar (lambda (o) (cons (nth 2 o) (nth 3 o))) inner))))
                       bodies))
            (when (> level 0)
              ;; Parent: innermost other node whose region contains BEG.
              (let ((parent nil))
                (dolist (o regions)
                  (when (and (not (eq o r))
                             (< (nth 1 o) level)
                             (<= (nth 2 o) beg) (>= (nth 3 o) end)
                             (or (null parent) (> (nth 1 o) (nth 1 parent))))
                    (setq parent o)))
                (when parent (push (cons id (car parent)) parents)))))))
      (dolist (l links)
        (pcase-let ((`(,src ,dst ,pos) l))
          (cond
           ((org-roam-lbug-export-excluded-p pos excluded) (push l hidden))
           ((gethash (cons src dst) contexts))
           ((<= (point-min) pos (point-max))
            (puthash (cons src dst) (org-roam-lbug-build--context pos) contexts))))))
    (list :bodies bodies :parents parents :contexts contexts :hidden hidden))))

;;;; Collect

(defun org-roam-lbug-build--collect (roam-dir hub-tags)
  "Read the org-roam cache for ROAM-DIR into a plist of rows.
Nodes tagged with one of HUB-TAGS are marked as hubs."
  (let* ((files (org-roam-db-query [:select [file title hash mtime] :from files]))
         (nodes (org-roam-db-query
                 [:select [id file level pos todo priority scheduled deadline
                           title properties olp]
                  :from nodes]))
         (tags (org-roam-lbug-build--group
                (org-roam-db-query [:select [node-id tag] :from tags])))
         (aliases (org-roam-lbug-build--group
                   (org-roam-db-query [:select [node-id alias] :from aliases])))
         (refs (org-roam-lbug-build--group
                (mapcar (lambda (r) (list (nth 0 r) (concat (nth 2 r) ":" (nth 1 r))))
                        (org-roam-db-query [:select [node-id ref type] :from refs]))))
         (id-links (org-roam-db-query
                    [:select [source dest pos] :from links :where (= type "id")
                     :order-by [(asc source) (asc pos)]]))
         (node-ids (let ((h (make-hash-table :test #'equal)))
                     (dolist (n nodes) (puthash (car n) n h))
                     h))
         (bodies (make-hash-table :test #'equal))
         (contexts (make-hash-table :test #'equal))
         (parents nil)
         (link-counts (make-hash-table :test #'equal))
         (link-order nil)
         (hidden (make-hash-table :test #'equal))
         (dangling 0))
    ;; Per-file text extraction.
    (dolist (f files)
      (let* ((file (car f))
             (fnodes (seq-filter (lambda (n) (equal (nth 1 n) file)) nodes))
             (fids (mapcar #'car fnodes))
             (flinks (seq-filter (lambda (l) (member (car l) fids)) id-links)))
        (condition-case err
            (let ((scan (org-roam-lbug-build--scan-file
                         file
                         (mapcar (lambda (n) (list (nth 0 n) (nth 2 n) (nth 3 n))) fnodes)
                         flinks)))
              (maphash (lambda (k v) (puthash k v bodies)) (plist-get scan :bodies))
              (maphash (lambda (k v) (puthash k v contexts)) (plist-get scan :contexts))
              (setq parents (append (plist-get scan :parents) parents))
              (dolist (l (plist-get scan :hidden)) (puthash l t hidden)))
          (error (message "org-roam-lbug: skipping text of %s: %s"
                          file (error-message-string err))))))
    ;; Aggregate links per (source . dest).
    (dolist (l id-links)
      (pcase-let ((`(,src ,dst ,_pos) l))
        (cond
         ((gethash l hidden))           ; in text that export drops
         ((not (gethash dst node-ids)) (cl-incf dangling))
         ((equal src dst))
         (t (unless (gethash (cons src dst) link-counts)
              (push (cons src dst) link-order))
            (cl-incf (gethash (cons src dst) link-counts 0))))))
    (list
     :files
     (mapcar (lambda (f)
               (pcase-let ((`(,file ,title ,hash ,mtime) f))
                 (list :path (file-relative-name file roam-dir)
                       :title title :hash hash :mtime (float-time mtime))))
             files)
     :nodes
     (mapcar
      (lambda (n)
        (pcase-let ((`(,id ,file ,level ,pos ,todo ,priority ,scheduled ,deadline
                           ,title ,properties ,olp)
                     n))
          (let ((ntags (gethash id tags))
                (mtime (cl-loop for f in files
                                when (equal (car f) file) return (nth 3 f))))
            (list :id id :title title
                  :file (file-relative-name file roam-dir)
                  :level level :pos pos :olp olp
                  :todo todo
                  :priority (if (numberp priority) (char-to-string priority) priority)
                  :scheduled (and scheduled (format "%s" scheduled))
                  :deadline (and deadline (format "%s" deadline))
                  :tags ntags
                  :aliases (gethash id aliases)
                  :refs (gethash id refs)
                  :is-hub (and (seq-intersection ntags hub-tags) t)
                  :created (org-roam-lbug-build--created file properties)
                  :modified (and mtime (format-time-string "%F %T" mtime))
                  :body (gethash id bodies)))))
      nodes)
     :links
     (mapcar (lambda (k)
               (list :src (car k) :dst (cdr k)
                     :count (gethash k link-counts)
                     :context (gethash k contexts)))
             (nreverse link-order))
     :parents parents
     :dangling dangling
     :hidden (hash-table-count hidden))))

;;;; Write

(defun org-roam-lbug-build--script (data meta)
  "Cypher script creating the graph from DATA with META entries."
  (let ((s #'org-roam-lbug-build--str))
    (string-join
     (append
      (mapcar (lambda (ddl) (concat ddl ";")) org-roam-lbug-schema-ddl)
      (org-roam-lbug-build--unwind
       (plist-get data :nodes)
       (lambda (n)
         (format "{id:%s,title:%s,file:%s,level:%s,pos:%s,olp:%s,todo:%s,priority:%s,scheduled:%s,deadline:%s,tags:%s,aliases:%s,refs:%s,is_hub:%s,created:%s,modified:%s,body:%s}"
                 (funcall s (plist-get n :id)) (funcall s (plist-get n :title))
                 (funcall s (plist-get n :file))
                 (org-roam-lbug-build--int (plist-get n :level))
                 (org-roam-lbug-build--int (plist-get n :pos))
                 (org-roam-lbug-build--strs (plist-get n :olp))
                 (funcall s (plist-get n :todo)) (funcall s (plist-get n :priority))
                 (funcall s (plist-get n :scheduled)) (funcall s (plist-get n :deadline))
                 (org-roam-lbug-build--strs (plist-get n :tags))
                 (org-roam-lbug-build--strs (plist-get n :aliases))
                 (org-roam-lbug-build--strs (plist-get n :refs))
                 (if (plist-get n :is-hub) "true" "false")
                 (org-roam-lbug-build--ts (plist-get n :created))
                 (org-roam-lbug-build--ts (plist-get n :modified))
                 (funcall s (plist-get n :body))))
       "CREATE (:Node {id:r.id,title:r.title,file:r.file,level:r.level,pos:r.pos,olp:r.olp,todo:r.todo,priority:r.priority,scheduled:r.scheduled,deadline:r.deadline,tags:r.tags,aliases:r.aliases,refs:r.refs,is_hub:r.is_hub,created:r.created,modified:r.modified,body:r.body})")
      (org-roam-lbug-build--unwind
       (plist-get data :files)
       (lambda (f)
         (format "{path:%s,title:%s,hash:%s,mtime:%s}"
                 (funcall s (plist-get f :path)) (funcall s (plist-get f :title))
                 (funcall s (plist-get f :hash))
                 (format "CAST(%f AS DOUBLE)" (plist-get f :mtime))))
       "CREATE (:File {path:r.path,title:r.title,hash:r.hash,mtime:r.mtime})")
      (org-roam-lbug-build--unwind
       (plist-get data :links)
       (lambda (l)
         (format "{s:%s,d:%s,c:%s,x:%s}"
                 (funcall s (plist-get l :src)) (funcall s (plist-get l :dst))
                 (org-roam-lbug-build--int (plist-get l :count))
                 (funcall s (plist-get l :context))))
       "MATCH (a:Node {id:r.s}), (b:Node {id:r.d}) CREATE (a)-[:LINKS {count:r.c,context:r.x}]->(b)")
      (org-roam-lbug-build--unwind
       (mapcar (lambda (p) (list :child (car p) :parent (cdr p))) (plist-get data :parents))
       (lambda (p) (format "{c:%s,p:%s}" (funcall s (plist-get p :child))
                           (funcall s (plist-get p :parent))))
       "MATCH (a:Node {id:r.c}), (b:Node {id:r.p}) CREATE (a)-[:CHILD_OF]->(b)")
      (org-roam-lbug-build--unwind
       meta
       (lambda (kv) (format "{k:%s,v:%s}" (funcall s (car kv)) (funcall s (cdr kv))))
       "CREATE (:_Meta {key:r.k,value:r.v})"))
     "\n")))

(defun org-roam-lbug-build--lbug-version (lbug)
  "Version string reported by the LBUG executable."
  (string-trim (with-output-to-string
                 (with-current-buffer standard-output
                   (call-process lbug nil t nil "--version")))))

(defun org-roam-lbug-build--write (data db-file lbug roam-dir hub-tags)
  "Load DATA into a fresh database and atomically replace DB-FILE.
LBUG is the CLI to use; ROAM-DIR and HUB-TAGS are recorded in _Meta."
  (let* ((org-roam-lbug-executable lbug)
         (tmp (format "%s.tmp-%d" db-file (emacs-pid)))
         (fingerprint (secure-hash
                       'sha1 (mapconcat (lambda (f) (concat (plist-get f :path) ":"
                                                            (plist-get f :hash)))
                                        (sort (copy-sequence (plist-get data :files))
                                              (lambda (a b) (string< (plist-get a :path)
                                                                     (plist-get b :path))))
                                        "\n")))
         (meta `(("indexer_version" . ,org-roam-lbug-indexer-version)
                 ("built_at" . ,(format-time-string "%FT%T%z"))
                 ("lbug_version" . ,(org-roam-lbug-build--lbug-version lbug))
                 ("roam_dir" . ,roam-dir)
                 ("hub_tags" . ,(string-join hub-tags ","))
                 ("fingerprint" . ,fingerprint)
                 ("nodes" . ,(number-to-string (length (plist-get data :nodes))))
                 ("links" . ,(number-to-string (length (plist-get data :links))))
                 ("dangling_links" . ,(number-to-string (plist-get data :dangling)))
                 ("links_not_exported" . ,(number-to-string (plist-get data :hidden))))))
    (make-directory (file-name-directory db-file) t)
    (dolist (f (list tmp (concat tmp ".wal")))
      (when (file-exists-p f) (delete-file f)))
    (unwind-protect
        (progn
          (org-roam-lbug--run-lbug (org-roam-lbug-build--script data meta)
                                   tmp nil org-roam-lbug-sync-timeout t)
          (when (file-exists-p (concat tmp ".wal"))
            (error "Unexpected WAL file left next to %s" tmp))
          (rename-file tmp db-file t)
          (let ((wal (concat db-file ".wal")))
            (when (file-exists-p wal) (delete-file wal))))
      (when (file-exists-p tmp) (delete-file tmp)))))

;;;; Entry points

(defun org-roam-lbug-build (config &optional full)
  "Build the snapshot described by CONFIG (see `org-roam-lbug--batch-config').
With FULL, drop the private org-roam cache first.  Return a summary
string.  Must not run in an Emacs whose org-roam session is in use:
it rebinds `org-roam-directory' and `org-roam-db-location'."
  (let* ((t0 (float-time))
         (roam-dir (file-name-as-directory (plist-get config :roam-dir)))
         (cache-db (plist-get config :cache-db))
         (hub-tags (plist-get config :hub-tags))
         (org-roam-directory roam-dir)
         (org-roam-db-location cache-db)
         (enable-local-variables nil)
         (enable-dir-local-variables nil)
         (org-mode-hook nil)
         (inhibit-message t))
    (when (and full (file-exists-p cache-db))
      (delete-file cache-db))
    (make-directory (file-name-directory cache-db) t)
    (unwind-protect
        (progn
          (org-roam-db-sync)
          (let ((data (org-roam-lbug-build--collect roam-dir hub-tags)))
            (org-roam-lbug-build--write data (plist-get config :db-file)
                                        (plist-get config :lbug) roam-dir hub-tags)
            (format "built %d nodes, %d links in %.1fs"
                    (length (plist-get data :nodes))
                    (length (plist-get data :links))
                    (- (float-time) t0))))
      (org-roam-db--close))))

(defun org-roam-lbug-build-batch-main ()
  "Batch entry point: ARGS are CONFIG-FILE and MODE (full|incremental)."
  (let* ((config-file (pop command-line-args-left))
         (mode (pop command-line-args-left)))
    (condition-case err
        (let ((config (with-temp-buffer
                        (insert-file-contents config-file)
                        (read (current-buffer)))))
          (setq enable-local-variables nil)
          (when-let* ((init (plist-get config :init-file)))
            (load init nil t))
          (dolist (pair (plist-get config :variables))
            (set (car pair) (cdr pair)))
          (message "org-roam-lbug: %s" (org-roam-lbug-build config (equal mode "full")))
          (kill-emacs 0))
      (error
       (message "org-roam-lbug: error: %s" (error-message-string err))
       (kill-emacs 1)))))

(provide 'org-roam-lbug-build)
;;; org-roam-lbug-build.el ends here
