;;; org-roam-lbug-tools.el --- LLM tool definitions over the graph -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Semyon Sinchenko
;; SPDX-License-Identifier: WTFPL

;;; Commentary:

;; Frontend-neutral tool specs.  `org-roam-lbug-gptel' turns them into
;; gptel tools, `org-roam-lbug-mcp' serves them over MCP.  A spec is a
;; plist (:name :description :args :function), with :args in gptel's
;; format.  Tool functions never signal: errors are returned as text so
;; the model can correct itself.

;;; Code:

(require 'org-roam-lbug)

(defcustom org-roam-lbug-tools-max-rows 100
  "Max rows returned to the model by one query."
  :type 'integer
  :group 'org-roam-lbug)

(defcustom org-roam-lbug-tools-max-cell-chars 1500
  "Max characters of a single value returned to the model."
  :type 'integer
  :group 'org-roam-lbug)

(defcustom org-roam-lbug-tools-max-body-chars 6000
  "Max characters of a note body returned by `roam_node'."
  :type 'integer
  :group 'org-roam-lbug)

(defcustom org-roam-lbug-tools-sync-on-call nil
  "When non-nil, rebuild a stale graph before answering a tool call.
By default the tool only appends a staleness warning to its result."
  :type 'boolean
  :group 'org-roam-lbug)

(defcustom org-roam-lbug-tools-allow-sync nil
  "When non-nil, expose the `roam_sync' tool to the model."
  :type 'boolean
  :group 'org-roam-lbug)

(defvar org-roam-lbug-tools-sync-function
  (lambda () (org-roam-lbug-sync-db-wait))
  "Function rebuilding the graph synchronously; returns (OK . MESSAGE).
Frontends that run the extractor in-process override it.")

(defvar org-roam-lbug-tools-db-file nil
  "Database queried by the tools; nil means `org-roam-lbug-db-file'.")

(defvar org-roam-lbug-tools-call-hook nil
  "Functions called with (NAME ARGS RESULT) after each tool call.")

;;;; Helpers

(defun org-roam-lbug-tools--db ()
  "Database file used by the tools."
  (or org-roam-lbug-tools-db-file org-roam-lbug-db-file))

(defun org-roam-lbug-tools--truncate (s n)
  "S cut to N characters with a marker."
  (if (and (stringp s) (> (length s) n))
      (format "%s…[truncated, %d chars total]" (substring s 0 n) (length s))
    s))

(defun org-roam-lbug-tools--json (rows)
  "Serialize ROWS (list of alists of strings) for the model."
  (let ((shown (seq-take rows org-roam-lbug-tools-max-rows)))
    (concat
     (org-roam-lbug-json
      (vconcat
       (mapcar (lambda (row)
                 (mapcar (lambda (cell)
                           (cons (car cell)
                                 (org-roam-lbug-tools--truncate
                                  (cdr cell) org-roam-lbug-tools-max-cell-chars)))
                         row))
               shown)))
     (if (> (length rows) (length shown))
         (format "\n(%d of %d rows shown; add LIMIT/aggregation to narrow the query)"
                 (length shown) (length rows))
       (format "\n(%d rows)" (length rows))))))

(defun org-roam-lbug-tools--freshness ()
  "Sync if configured; return a warning string or nil."
  (condition-case err
      (let ((st (org-roam-lbug-staleness (org-roam-lbug-tools--db))))
        (when (and org-roam-lbug-tools-sync-on-call
                   (or (plist-get st :missing) (plist-get st :outdated)
                       (> (org-roam-lbug-staleness-count st) 0)))
          (funcall org-roam-lbug-tools-sync-function)
          (setq st (org-roam-lbug-staleness (org-roam-lbug-tools--db))))
        (org-roam-lbug-staleness-warning st))
    (error (format "WARNING: could not check graph freshness: %s"
                   (error-message-string err)))))

(defmacro org-roam-lbug-tools--wrap (name args &rest body)
  "Run BODY as tool NAME called with ARGS; never signal.
Append the staleness warning and run `org-roam-lbug-tools-call-hook'."
  (declare (indent 2))
  `(let* ((warning (org-roam-lbug-tools--freshness))
          (result (condition-case err
                      (progn ,@body)
                    (org-roam-lbug-rejected
                     (format "Error: query rejected: %s" (cadr err)))
                    (org-roam-lbug-query-error
                     (format "Error: %s" (cadr err)))
                    (error (format "Error: %s" (error-message-string err)))))
          (text (if warning (concat result "\n\n" warning) result)))
     (run-hook-with-args 'org-roam-lbug-tools-call-hook ,name ,args text)
     text))

(defun org-roam-lbug-tools--q (cypher)
  "Run trusted read-only CYPHER on the tools' database."
  (org-roam-lbug-execute cypher (org-roam-lbug-tools--db) t))

(defun org-roam-lbug-tools--lit (s)
  "Cypher string literal for S."
  (concat "'" (replace-regexp-in-string "[\\']" "\\\\\\&" s) "'"))

;;;; Tools

(defun org-roam-lbug-tools-query (cypher)
  "Tool: run read-only CYPHER."
  (org-roam-lbug-tools--wrap "roam_query" (list :cypher cypher)
    (org-roam-lbug-tools--json
     (org-roam-lbug-query cypher (org-roam-lbug-tools--db)))))

(defun org-roam-lbug-tools--snippet (body words)
  "A short excerpt of BODY around the first of WORDS found."
  (let* ((case-fold-search t)
         (pos (cl-loop for w in words
                       thereis (string-search w (downcase (or body ""))))))
    (when pos
      (let ((beg (max 0 (- pos 80)))
            (end (min (length body) (+ pos 160))))
        (replace-regexp-in-string
         "[ \t\n]+" " "
         (org-roam-lbug-plain-links
          (concat (if (> beg 0) "…" "") (substring body beg end)
                  (if (< end (length body)) "…" ""))))))))

(defun org-roam-lbug-tools-search (query &optional limit)
  "Tool: keyword search for QUERY in titles, aliases, tags and bodies.
Return at most LIMIT notes."
  (org-roam-lbug-tools--wrap "roam_search" (list :query query :limit limit)
    (let* ((words (seq-uniq (split-string (downcase query) "[^[:alnum:]_+#.-]+" t)))
           (limit (min (or limit 10) 50))
           (score
            (mapconcat
             (lambda (w)
               (let ((l (org-roam-lbug-tools--lit w)))
                 (format "(CASE WHEN lower(n.title) CONTAINS %s THEN 5 ELSE 0 END + CASE WHEN any(a IN n.aliases WHERE lower(a) CONTAINS %s) THEN 4 ELSE 0 END + CASE WHEN any(t IN n.tags WHERE lower(t) = %s) THEN 3 ELSE 0 END + CASE WHEN lower(n.body) CONTAINS %s THEN 1 ELSE 0 END)"
                         l l l l)))
             words " + ")))
      (if (null words)
          "Error: empty search query"
        (let ((rows (org-roam-lbug-tools--q
                     (format "MATCH (n:Node) WITH n, %s AS score WHERE score > 0 RETURN n.id AS id, n.title AS title, n.tags AS tags, n.is_hub AS is_hub, n.body AS body, score ORDER BY score DESC, title LIMIT %d"
                             score limit))))
          (org-roam-lbug-tools--json
           (mapcar (lambda (r)
                     (list (assq 'id r) (assq 'title r) (assq 'tags r) (assq 'is_hub r)
                           (cons 'snippet (or (org-roam-lbug-tools--snippet
                                               (alist-get 'body r) words)
                                              ""))))
                   rows)))))))

(defun org-roam-lbug-tools--unescape (s)
  "S with HTML entities that models sometimes emit decoded."
  (let ((case-fold-search nil))
    (dolist (pair '(("&amp;" . "&") ("&lt;" . "<") ("&gt;" . ">")
                    ("&quot;" . "\"") ("&#39;" . "'") ("&apos;" . "'")))
      (setq s (string-replace (car pair) (cdr pair) s)))
    (string-trim s)))

(defun org-roam-lbug-tools--find-node (id-or-title)
  "Row of the node with ID-OR-TITLE.
Match an exact id, title or alias, else a unique title containing it."
  (let* ((l (org-roam-lbug-tools--lit id-or-title))
         (cols "n.id AS id, n.title AS title, n.file AS file, n.tags AS tags, n.aliases AS aliases, n.refs AS refs, n.is_hub AS is_hub, n.created AS created, n.body AS body"))
    (or (car (org-roam-lbug-tools--q
              (format "MATCH (n:Node) WHERE n.id = %s OR lower(n.title) = lower(%s) OR any(a IN n.aliases WHERE lower(a) = lower(%s)) RETURN %s LIMIT 1"
                      l l l cols)))
        (let ((rows (org-roam-lbug-tools--q
                     (format "MATCH (n:Node) WHERE lower(n.title) CONTAINS lower(%s) RETURN %s LIMIT 2"
                             l cols))))
          (when (= (length rows) 1) (car rows))))))

(defun org-roam-lbug-tools-node (id-or-title)
  "Tool: the note ID-OR-TITLE with its body, links and backlinks."
  (org-roam-lbug-tools--wrap "roam_node" (list :id_or_title id-or-title)
    (let ((node (org-roam-lbug-tools--find-node
                 (org-roam-lbug-tools--unescape id-or-title))))
      (if (null node)
          (format "No note with id or title %S. Use roam_search to find it." id-or-title)
        (let* ((id (org-roam-lbug-tools--lit (alist-get 'id node)))
               (out (org-roam-lbug-tools--q
                     (format "MATCH (n:Node {id:%s})-[:LINKS]->(m:Node) RETURN m.id AS id, m.title AS title ORDER BY title" id)))
               (in (org-roam-lbug-tools--q
                    (format "MATCH (m:Node)-[l:LINKS]->(n:Node {id:%s}) RETURN m.id AS id, m.title AS title, l.context AS context ORDER BY title" id))))
          (org-roam-lbug-json
           `((id . ,(alist-get 'id node))
             (title . ,(alist-get 'title node))
             (file . ,(alist-get 'file node))
             (tags . ,(alist-get 'tags node))
             (aliases . ,(alist-get 'aliases node))
             (refs . ,(alist-get 'refs node))
             (is_hub . ,(alist-get 'is_hub node))
             (created . ,(alist-get 'created node))
             (links_to . ,(vconcat out))
             (linked_from . ,(vconcat (seq-take in 50)))
             (linked_from_count . ,(length in))
             (body . ,(org-roam-lbug-tools--truncate
                       (alist-get 'body node) org-roam-lbug-tools-max-body-chars)))))))))

(defun org-roam-lbug-tools-sync ()
  "Tool: rebuild the graph now."
  (org-roam-lbug-tools--wrap "roam_sync" nil
    (let ((res (funcall org-roam-lbug-tools-sync-function)))
      (if (car res)
          (format "Graph rebuilt: %s" (cdr res))
        (format "Error: sync failed: %s" (cdr res))))))

;;;; Specs

(defun org-roam-lbug-tools-specs ()
  "Tool specs (plists) enabled by the current configuration."
  (append
   (list
    (list :name "roam_query"
          :function #'org-roam-lbug-tools-query
          :description
          (concat
           "Run one read-only Cypher query against the user's personal knowledge graph "
           "(org-roam notes mirrored into LadybugDB). Use it for structural questions: "
           "counts, hubs, link neighbourhoods, paths, notes by tag or date. "
           "Results are JSON rows (values are strings; lists look like [a,b]). "
           "Return only the columns you need; avoid returning n.body for many rows.\n\n"
           org-roam-lbug-schema-description
           "\n\nExamples:\n"
           "MATCH (h:Node) WHERE h.is_hub RETURN h.title, COUNT { MATCH (n:Node)-[:LINKS]->(h) } AS notes ORDER BY notes DESC\n"
           "MATCH (n:Node)-[:LINKS]->(h:Node {title:'Rust'}) RETURN n.title, n.created ORDER BY n.created DESC LIMIT 10\n"
           "MATCH p = (a:Node {title:'Emacs'})-[:LINKS* SHORTEST 1..6]-(b:Node {title:'Rust'}) RETURN properties(nodes(p), 'title') AS path, length(p) AS hops")
          :args '((:name "cypher" :type string
                   :description "A single Cypher read query (MATCH ... RETURN ...). No writes, no COPY/LOAD/INSTALL.")))
    (list :name "roam_search"
          :function #'org-roam-lbug-tools-search
          :description
          "Keyword search over the user's notes (titles, aliases, tags and text). Returns note ids, titles, tags, is_hub and a snippet, best matches first. Use it to find notes about a topic before reading them with roam_node."
          :args '((:name "query" :type string
                   :description "Space-separated keywords, e.g. \"parquet java parser\"")
                  (:name "limit" :type integer :optional t
                   :description "Max results, default 10, max 50")))
    (list :name "roam_node"
          :function #'org-roam-lbug-tools-node
          :description
          "Read one note of the user's knowledge graph: metadata, full org-mode text (body), the notes it links to and the notes linking to it (with link context)."
          :args '((:name "id_or_title" :type string
                   :description "The note's org-roam id (UUID) or its exact title"))))
   (when org-roam-lbug-tools-allow-sync
     (list
      (list :name "roam_sync"
            :function #'org-roam-lbug-tools-sync
            :description
            "Rebuild the knowledge graph from the note files. Only call it when a tool result warned that the graph is out of sync AND fresh data matters for the answer."
            :args nil)))))

(provide 'org-roam-lbug-tools)
;;; org-roam-lbug-tools.el ends here
