;;; org-roam-lbug-mcp.el --- MCP stdio server over the org-roam graph -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Semyon Sinchenko
;; SPDX-License-Identifier: WTFPL

;;; Commentary:

;; A Model Context Protocol server (stdio transport, newline-delimited
;; JSON-RPC 2.0) running in `emacs --batch'.  It owns its snapshot and
;; its private org-roam cache, and builds them in-process.
;;
;;   Emacs --batch -l org-roam-lbug-mcp -f org-roam-lbug-mcp-main -- \
;;     --roam-dir DIR --db FILE [--cache-db FILE] [--mode read|curate]
;;     [--allow-sync] [--sync-on-call] [--allow-apply] [--lbug PATH]
;;     [--hub-tags a,b]
;;
;; Modes:
;;   read    roam_query, roam_search, roam_node (+ roam_sync with --allow-sync)
;;   curate  the same tools on a staging copy, plus roam_write (Cypher
;;           writes to the staging copy), roam_curation_diff,
;;           roam_curation_reset and, with --allow-apply,
;;           roam_curation_apply (writes the LINKS diff to the org files).
;;
;; stdout carries protocol messages only; logs go to stderr.

;;; Code:

(require 'org-roam-lbug-tools)
(require 'org-roam-lbug-build)
(require 'org-roam-lbug-curate)

(defconst org-roam-lbug-mcp-protocol-versions
  '("2025-11-25" "2025-06-18" "2025-03-26" "2024-11-05")
  "Supported MCP protocol versions, newest first.")

(defvar org-roam-lbug-mcp--config nil
  "Plist of the parsed command line.")

(defvar org-roam-lbug-mcp--specs nil
  "Tool specs served by this instance.")

;;;; I/O

(defun org-roam-lbug-mcp--log (fmt &rest args)
  "Log FMT with ARGS to stderr."
  (let ((inhibit-message nil))
    (princ (concat "[org-roam-lbug-mcp] " (apply #'format fmt args) "\n")
           #'external-debugging-output)))

(defun org-roam-lbug-mcp--send (message)
  "Write MESSAGE (an alist) as one line of JSON to stdout."
  (send-string-to-terminal
   (encode-coding-string (concat (org-roam-lbug-json message) "\n") 'utf-8)))

(defun org-roam-lbug-mcp--read-line ()
  "Read one line from stdin, or nil at EOF."
  (condition-case nil
      (let ((line (read-from-minibuffer "")))
        (if (multibyte-string-p line)
            line
          (decode-coding-string line 'utf-8)))
    (end-of-file nil)))

;;;; Tools

(defun org-roam-lbug-mcp--input-schema (args)
  "JSON schema of gptel-style ARGS."
  `((type . "object")
    (properties
     . ,(if args
            (mapcar (lambda (a)
                      (cons (intern (plist-get a :name))
                            `((type . ,(symbol-name (plist-get a :type)))
                              (description . ,(plist-get a :description)))))
                    args)
          (make-hash-table)))
    (required . ,(vconcat (cl-loop for a in args
                                   unless (plist-get a :optional)
                                   collect (plist-get a :name))))))

(defun org-roam-lbug-mcp--cfg (key)
  "Value of KEY in the server configuration."
  (plist-get org-roam-lbug-mcp--config key))

(defun org-roam-lbug-mcp--build-config ()
  "Build configuration (see `org-roam-lbug-build') of this server."
  (list :roam-dir (org-roam-lbug-mcp--cfg :roam-dir)
        :db-file (org-roam-lbug-mcp--cfg :db)
        :cache-db (org-roam-lbug-mcp--cfg :cache-db)
        :lbug org-roam-lbug-executable
        :hub-tags org-roam-lbug-hub-tags))

(defun org-roam-lbug-mcp--build ()
  "Rebuild the base snapshot in-process; return (OK . MESSAGE)."
  (condition-case err
      (cons t (org-roam-lbug-build (org-roam-lbug-mcp--build-config)))
    (error (cons nil (error-message-string err)))))

(defun org-roam-lbug-mcp--staging ()
  "Staging file of this server."
  (org-roam-lbug-curate-staging (org-roam-lbug-mcp--cfg :db)))

(defun org-roam-lbug-mcp-write (cypher)
  "Tool: run the Cypher write statement CYPHER on the staging graph."
  (org-roam-lbug-tools--wrap "roam_write" (list :cypher cypher)
    (org-roam-lbug-curate-check-write cypher)
    (let ((rows (org-roam-lbug-execute cypher (org-roam-lbug-mcp--staging))))
      (concat "OK. " (org-roam-lbug-tools--json rows)))))

(defun org-roam-lbug-mcp-diff ()
  "Tool: show pending link edits."
  (org-roam-lbug-tools--wrap "roam_curation_diff" nil
    (org-roam-lbug-curate-diff-summary
     (org-roam-lbug-curate-diff (org-roam-lbug-mcp--cfg :db) (org-roam-lbug-mcp--staging)))))

(defun org-roam-lbug-mcp-reset ()
  "Tool: discard pending edits."
  (org-roam-lbug-tools--wrap "roam_curation_reset" nil
    (org-roam-lbug-curate-begin (org-roam-lbug-mcp--cfg :db) (org-roam-lbug-mcp--staging))
    "Staging graph reset to the current notes; all pending edits discarded."))

(defun org-roam-lbug-mcp-apply ()
  "Tool: write pending link edits to the org files."
  (org-roam-lbug-tools--wrap "roam_curation_apply" nil
    (let* ((db (org-roam-lbug-mcp--cfg :db))
           (diff (org-roam-lbug-curate-diff db (org-roam-lbug-mcp--staging)))
           (applied (org-roam-lbug-curate-apply diff db (org-roam-lbug-mcp--cfg :roam-dir)))
           (rebuilt (org-roam-lbug-mcp--build)))
      (org-roam-lbug-curate-begin db (org-roam-lbug-mcp--staging))
      (format "%s\n\nFiles written: %d. Graph rebuilt: %s. Staging reset."
              (org-roam-lbug-curate-report applied)
              (length (plist-get applied :files))
              (cdr rebuilt)))))

(defconst org-roam-lbug-mcp--curation-guide
  "Curation workflow: you are editing a STAGING copy of the graph. Only \
(:Node)-[:LINKS]->(:Node) edges are written back to the notes; anything else \
you change is ignored. Add a link with \
MATCH (a:Node {id:'...'}), (b:Node {id:'...'}) CREATE (a)-[:LINKS {count:1, context:'<one-line reason>'}]->(b) \
and remove one with MATCH (a:Node {id:'...'})-[l:LINKS]->(b:Node {id:'...'}) DELETE l. \
Always put a short justification into context. Check your edits with \
roam_curation_diff before finishing."
  "Instructions for curation mode.")

(defun org-roam-lbug-mcp--curation-specs ()
  "Extra tools of curation mode."
  (append
   (list
    (list :name "roam_write"
          :function #'org-roam-lbug-mcp-write
          :description (concat "Run one Cypher write statement against the STAGING copy of the knowledge graph. "
                               org-roam-lbug-mcp--curation-guide)
          :args '((:name "cypher" :type string
                   :description "A single CREATE/DELETE/MATCH statement on LINKS edges")))
    (list :name "roam_curation_diff"
          :function #'org-roam-lbug-mcp-diff
          :description "List the link additions and removals pending in the staging graph, and any ignored changes."
          :args nil)
    (list :name "roam_curation_reset"
          :function #'org-roam-lbug-mcp-reset
          :description "Discard all pending edits and start again from the current notes."
          :args nil))
   (when (org-roam-lbug-mcp--cfg :allow-apply)
     (list
      (list :name "roam_curation_apply"
            :function #'org-roam-lbug-mcp-apply
            :description "Write the pending link edits into the org note files (deterministic code does the editing), rebuild the graph and reset staging. Call only when the diff is final."
            :args nil)))))

;;;; Dispatch

(defun org-roam-lbug-mcp--call-tool (name arguments)
  "Call tool NAME with ARGUMENTS (alist); return an MCP result alist."
  (let ((spec (seq-find (lambda (s) (equal (plist-get s :name) name))
                        org-roam-lbug-mcp--specs)))
    (if (null spec)
        `((content . [((type . "text") (text . ,(format "Unknown tool %s" name)))])
          (isError . t))
      (let* ((args (mapcar (lambda (a)
                             (alist-get (intern (plist-get a :name)) arguments))
                           (plist-get spec :args)))
             (text (apply (plist-get spec :function) args)))
        `((content . [((type . "text") (text . ,text))])
          (isError . ,(if (string-prefix-p "Error" text) t :false)))))))

(defun org-roam-lbug-mcp--handle (msg)
  "Handle the JSON-RPC message MSG; return a response alist or nil."
  (let ((id (alist-get 'id msg))
        (method (alist-get 'method msg))
        (params (alist-get 'params msg)))
    (cl-flet ((ok (result) `((jsonrpc . "2.0") (id . ,id) (result . ,result)))
              (fail (code text) `((jsonrpc . "2.0") (id . ,id)
                                  (error . ((code . ,code) (message . ,text))))))
      (cond
       ((null method) nil)                ; a response to us: ignore
       ((string-prefix-p "notifications/" method) nil)
       ((equal method "initialize")
        (let ((requested (alist-get 'protocolVersion params)))
          (ok `((protocolVersion . ,(if (member requested org-roam-lbug-mcp-protocol-versions)
                                        requested
                                      (car org-roam-lbug-mcp-protocol-versions)))
                (capabilities . ((tools . ((listChanged . :false)))))
                (serverInfo . ((name . "org-roam-lbug") (version . "0.1.0")))
                (instructions . ,(concat
                                  "Tools over the user's org-roam knowledge graph (LadybugDB). "
                                  (if (eq (org-roam-lbug-mcp--cfg :mode) 'curate)
                                      org-roam-lbug-mcp--curation-guide
                                    "Start with roam_search; use roam_query for structure.")))))))
       ((equal method "ping") (ok (make-hash-table)))
       ((equal method "tools/list")
        (ok `((tools . ,(vconcat
                         (mapcar (lambda (s)
                                   `((name . ,(plist-get s :name))
                                     (description . ,(plist-get s :description))
                                     (inputSchema . ,(org-roam-lbug-mcp--input-schema
                                                      (plist-get s :args)))))
                                 org-roam-lbug-mcp--specs))))))
       ((equal method "tools/call")
        (ok (org-roam-lbug-mcp--call-tool (alist-get 'name params)
                                          (alist-get 'arguments params))))
       (id (fail -32601 (format "Method not found: %s" method)))))))

;;;; Main

(defun org-roam-lbug-mcp--parse-args (args)
  "Parse command-line ARGS into a plist."
  (let (cfg)
    (while args
      (let ((a (pop args)))
        (pcase a
          ("--" nil)
          ("--roam-dir" (setq cfg (plist-put cfg :roam-dir (expand-file-name (pop args)))))
          ("--db" (setq cfg (plist-put cfg :db (expand-file-name (pop args)))))
          ("--cache-db" (setq cfg (plist-put cfg :cache-db (expand-file-name (pop args)))))
          ("--mode" (setq cfg (plist-put cfg :mode (intern (pop args)))))
          ("--lbug" (setq cfg (plist-put cfg :lbug (pop args))))
          ("--hub-tags" (setq cfg (plist-put cfg :hub-tags (split-string (pop args) "," t))))
          ("--allow-sync" (setq cfg (plist-put cfg :allow-sync t)))
          ("--sync-on-call" (setq cfg (plist-put cfg :sync-on-call t)))
          ("--allow-apply" (setq cfg (plist-put cfg :allow-apply t)))
          (_ (error "Unknown argument %s" a)))))
    (unless (plist-get cfg :roam-dir) (error "--roam-dir is required"))
    (unless (plist-get cfg :db) (error "--db is required"))
    (unless (plist-get cfg :cache-db)
      (setq cfg (plist-put cfg :cache-db (concat (file-name-sans-extension (plist-get cfg :db))
                                                 ".cache.db"))))
    (unless (plist-get cfg :mode) (setq cfg (plist-put cfg :mode 'read)))
    cfg))

(defun org-roam-lbug-mcp-main ()
  "Batch entry point of the MCP server."
  (setq org-roam-lbug-mcp--config (org-roam-lbug-mcp--parse-args command-line-args-left)
        command-line-args-left nil)
  (setq enable-local-variables nil
        org-roam-directory (file-name-as-directory (org-roam-lbug-mcp--cfg :roam-dir))
        org-roam-db-location (org-roam-lbug-mcp--cfg :cache-db)
        org-roam-lbug-db-file (org-roam-lbug-mcp--cfg :db)
        org-roam-lbug-tools-allow-sync (org-roam-lbug-mcp--cfg :allow-sync)
        org-roam-lbug-tools-sync-on-call (org-roam-lbug-mcp--cfg :sync-on-call)
        org-roam-lbug-tools-sync-function #'org-roam-lbug-mcp--build)
  (when (org-roam-lbug-mcp--cfg :lbug)
    (setq org-roam-lbug-executable (org-roam-lbug-mcp--cfg :lbug)))
  (when (org-roam-lbug-mcp--cfg :hub-tags)
    (setq org-roam-lbug-hub-tags (org-roam-lbug-mcp--cfg :hub-tags)))
  (unless (file-exists-p org-roam-lbug-db-file)
    (org-roam-lbug-mcp--log "no graph yet, building: %s" (cdr (org-roam-lbug-mcp--build))))
  (if (eq (org-roam-lbug-mcp--cfg :mode) 'curate)
      (progn
        (org-roam-lbug-curate-begin org-roam-lbug-db-file (org-roam-lbug-mcp--staging))
        (setq org-roam-lbug-tools-db-file (org-roam-lbug-mcp--staging)
              org-roam-lbug-tools-allow-sync nil
              org-roam-lbug-mcp--specs (append (org-roam-lbug-tools-specs)
                                               (org-roam-lbug-mcp--curation-specs))))
    (setq org-roam-lbug-mcp--specs (org-roam-lbug-tools-specs)))
  (org-roam-lbug-mcp--log "serving %s (%s mode, %d tools)"
                          org-roam-lbug-db-file (org-roam-lbug-mcp--cfg :mode)
                          (length org-roam-lbug-mcp--specs))
  (let (line)
    (while (setq line (org-roam-lbug-mcp--read-line))
      (unless (string-blank-p line)
        (let ((response
               (condition-case err
                   (org-roam-lbug-mcp--handle
                    (json-parse-string line :object-type 'alist :null-object nil
                                       :false-object nil))
                 (json-error `((jsonrpc . "2.0") (id . :null)
                               (error . ((code . -32700)
                                         (message . ,(format "Parse error: %S" err))))))
                 (error `((jsonrpc . "2.0") (id . :null)
                          (error . ((code . -32603)
                                    (message . ,(error-message-string err)))))))))
          (when response (org-roam-lbug-mcp--send response))))))
  (kill-emacs 0))

(provide 'org-roam-lbug-mcp)
;;; org-roam-lbug-mcp.el ends here
