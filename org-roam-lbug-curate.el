;;; org-roam-lbug-curate.el --- Write graph link edits back to org files -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Semyon Sinchenko
;; SPDX-License-Identifier: WTFPL

;;; Commentary:

;; Link curation: an LLM edits a *staging* copy of the snapshot with
;; Cypher (adding or deleting LINKS edges), then deterministic code
;; turns the edge diff between the base snapshot and the staging copy
;; into edits of the org files.  The LLM never writes Org text, IDs or
;; file names.
;;
;;   base snapshot --copy--> staging --LLM Cypher--> staging'
;;   diff(base, staging') = {added edges, removed edges, ignored changes}
;;   apply: per source file, if unchanged since the base build (hash),
;;     - added edge:   link the first plain-text mention of the target's
;;                     title/alias, else add an item under a "Related"
;;                     heading of the source node
;;     - removed edge: unlink every [[id:TARGET]] of the source node
;;                     (keep the description text), drop "Related" items
;;     - verify: the node's id links are exactly the expected set,
;;       its ID and title unchanged; otherwise restore the file
;;   then save (org-roam's own hooks update its database) and rebuild.
;;
;; Everything else the LLM might change in staging (nodes, properties,
;; other tables) is reported as ignored.

;;; Code:

(require 'org-roam-lbug)
(require 'org-roam-lbug-export)
(require 'org-element)

(defcustom org-roam-lbug-curate-staging-file nil
  "Staging copy of the snapshot; nil means DB-FILE with .staging suffix."
  :type '(choice (const nil) file)
  :group 'org-roam-lbug)

(defcustom org-roam-lbug-curate-related-heading "Related"
  "Heading created for links that have no inline mention to link."
  :type 'string
  :group 'org-roam-lbug)

(defcustom org-roam-lbug-curate-related-regexp "\\`Related\\b"
  "Existing headings matching this regexp are reused for related links.
Matched case-insensitively against the heading text, e.g. \"Related\",
\"Related Topics\" or \"Related umbrella nodes\"."
  :type 'regexp
  :group 'org-roam-lbug)

(defcustom org-roam-lbug-curate-inline t
  "When non-nil, prefer linking an existing plain-text mention."
  :type 'boolean
  :group 'org-roam-lbug)

(defun org-roam-lbug-curate-staging (&optional db-file)
  "Staging file for DB-FILE."
  (or org-roam-lbug-curate-staging-file
      (let ((db (or db-file org-roam-lbug-db-file)))
        (concat (file-name-sans-extension db) ".staging.lbug"))))

(defun org-roam-lbug-curate-begin (&optional db-file staging)
  "Start a curation session: copy DB-FILE to STAGING.  Return STAGING."
  (let ((db (or db-file org-roam-lbug-db-file))
        (staging (or staging (org-roam-lbug-curate-staging db-file))))
    (unless (file-exists-p db)
      (signal 'org-roam-lbug-error (list (format "No graph at %s" db))))
    (dolist (f (list staging (concat staging ".wal")))
      (when (file-exists-p f) (delete-file f)))
    (copy-file db staging t)
    staging))

(defun org-roam-lbug-curate-check-write (cypher)
  "Reject CYPHER that could change more than graph data."
  (org-roam-lbug-check-cypher cypher t)
  (let ((case-fold-search t)
        (code (org-roam-lbug--strip-literals cypher)))
    (dolist (kw '("DROP" "ALTER"))
      (when (string-match-p (concat "\\_<" kw "\\_>") code)
        (signal 'org-roam-lbug-rejected
                (list (format "keyword %s is not allowed in curation" kw)))))
    (when (string-match-p "\\_<CREATE\\_>[ \t\n]+\\(?:NODE\\|REL\\)[ \t\n]+TABLE" code)
      (signal 'org-roam-lbug-rejected (list "schema changes are not allowed")))))

;;;; Diff

(defun org-roam-lbug-curate--edges (db)
  "Hash table (src . dst) -> context of the LINKS edges in DB."
  (let ((h (make-hash-table :test #'equal)))
    (dolist (r (org-roam-lbug-execute
                "MATCH (a:Node)-[l:LINKS]->(b:Node) RETURN a.id AS s, b.id AS d, l.context AS c"
                db t))
      (puthash (cons (alist-get 's r) (alist-get 'd r)) (alist-get 'c r) h))
    h))

(defun org-roam-lbug-curate--nodes (db)
  "Hash table id -> alist of the comparable node properties in DB."
  (let ((h (make-hash-table :test #'equal)))
    (dolist (r (org-roam-lbug-execute
                "MATCH (n:Node) RETURN n.id AS id, n.title AS title, n.file AS file, n.level AS level, n.pos AS pos, n.tags AS tags, n.is_hub AS is_hub"
                db t))
      (puthash (alist-get 'id r) r h))
    h))

(defun org-roam-lbug-curate-diff (&optional db-file staging)
  "Diff the LINKS edges of STAGING against DB-FILE.
Return a plist (:added EDGES :removed EDGES :ignored STRINGS), where an
edge is a plist (:src ID :dst ID :src-title S :dst-title S :file F
:level N :pos N :reason S)."
  (let* ((db (or db-file org-roam-lbug-db-file))
         (staging (or staging (org-roam-lbug-curate-staging db)))
         (base-nodes (org-roam-lbug-curate--nodes db))
         (new-nodes (org-roam-lbug-curate--nodes staging))
         (base-edges (org-roam-lbug-curate--edges db))
         (new-edges (org-roam-lbug-curate--edges staging))
         added removed ignored)
    (maphash (lambda (id row)
               (let ((old (gethash id base-nodes)))
                 (cond ((null old) (push (format "new node %s (%s)" id (alist-get 'title row)) ignored))
                       ((not (equal old row))
                        (push (format "changed node properties of %s" (alist-get 'title old)) ignored)))))
             new-nodes)
    (maphash (lambda (id row)
               (unless (gethash id new-nodes)
                 (push (format "deleted node %s" (alist-get 'title row)) ignored)))
             base-nodes)
    (cl-flet ((edge (key reason)
                (let ((s (gethash (car key) base-nodes))
                      (d (gethash (cdr key) base-nodes)))
                  (list :src (car key) :dst (cdr key)
                        :src-title (alist-get 'title s) :dst-title (alist-get 'title d)
                        :file (alist-get 'file s)
                        :level (string-to-number (alist-get 'level s))
                        :pos (string-to-number (alist-get 'pos s))
                        :reason reason))))
      (maphash (lambda (key ctx)
                 (cond ((gethash key base-edges))
                       ((or (null (gethash (car key) base-nodes))
                            (null (gethash (cdr key) base-nodes)))
                        (push (format "edge to/from a node that is not in the base graph: %s -> %s"
                                      (car key) (cdr key))
                              ignored))
                       (t (push (edge key ctx) added))))
               new-edges)
      (maphash (lambda (key _ctx)
                 (unless (gethash key new-edges)
                   (when (gethash (car key) new-nodes)
                     (push (edge key nil) removed))))
               base-edges))
    (list :added (nreverse added) :removed (nreverse removed)
          :ignored (nreverse ignored))))

(defun org-roam-lbug-curate-diff-summary (diff)
  "Human/LLM-readable text of DIFF."
  (let ((fmt (lambda (e) (format "  %s -> %s%s" (plist-get e :src-title) (plist-get e :dst-title)
                                 (if (org-string-nw-p (plist-get e :reason))
                                     (format "  (%s)" (plist-get e :reason)) "")))))
    (concat
     (format "Links to add (%d):\n" (length (plist-get diff :added)))
     (mapconcat fmt (plist-get diff :added) "\n")
     (format "\nLinks to remove (%d):\n" (length (plist-get diff :removed)))
     (mapconcat fmt (plist-get diff :removed) "\n")
     (when (plist-get diff :ignored)
       (format "\nIgnored changes (only LINKS edges are written back) (%d):\n  %s"
               (length (plist-get diff :ignored))
               (string-join (plist-get diff :ignored) "\n  "))))))

;;;; Editing one node

(defun org-roam-lbug-curate--node-region (level pos)
  "(BEG . END) of the node at LEVEL/POS in the current buffer.
Excludes nothing; see `org-roam-lbug-curate--child-holes'."
  (if (zerop level)
      (cons (point-min) (point-max))
    (save-excursion
      (goto-char pos)
      (org-back-to-heading t)
      (cons (point) (save-excursion (org-end-of-subtree t t) (point))))))

(defun org-roam-lbug-curate--child-holes (beg end level)
  "Ranges of headline subtrees with an :ID: strictly inside BEG..END.
They are other org-roam nodes, deeper than LEVEL."
  (let (holes)
    (save-excursion
      (goto-char beg)
      (when (> level 0) (forward-line 1))
      (while (re-search-forward org-heading-regexp end t)
        (let ((hbeg (match-beginning 0)))
          (if (and (> (org-current-level) level) (org-entry-get hbeg "ID"))
              (let ((hend (save-excursion (goto-char hbeg) (org-end-of-subtree t t) (point))))
                (push (cons hbeg hend) holes)
                (goto-char hend))
            (goto-char (line-end-position))))))
    (nreverse holes)))

(defun org-roam-lbug-curate--in-holes (pos holes)
  "Non-nil if POS is inside one of HOLES."
  (cl-some (lambda (h) (and (>= pos (car h)) (< pos (cdr h)))) holes))

(defun org-roam-lbug-curate--id-links (beg end holes)
  "Set (list) of id link targets between BEG and END outside HOLES."
  (let (ids)
    (save-excursion
      (goto-char beg)
      (while (re-search-forward "\\[\\[id:\\([^]]+\\)\\]" end t)
        (unless (org-roam-lbug-curate--in-holes (match-beginning 0) holes)
          (cl-pushnew (match-string-no-properties 1) ids :test #'equal))))
    ids))

(defun org-roam-lbug-curate--mention (beg end holes names)
  "Range (START . STOP) of the first linkable mention of one of NAMES.
Search between BEG and END, skipping HOLES."
  (let ((case-fold-search t)
        ;; Whole words, allowing a plural ("LLMs" for "LLM").
        (re (concat "\\b\\(?:" (mapconcat #'regexp-quote names "\\|") "\\)\\(?:e?s\\)?\\b"))
        found)
    (save-excursion
      (goto-char beg)
      (while (and (not found) (re-search-forward re end t))
        (let ((mb (match-beginning 0)) (me (match-end 0)))
          (unless (org-roam-lbug-curate--in-holes mb holes)
            (save-excursion
              (goto-char mb)
              (let* ((ctx (org-element-context))
                     (type (org-element-type ctx)))
                (when (and (memq type '(paragraph bold italic underline))
                           ;; Not on a headline or keyword line.
                           (not (org-at-heading-p))
                           (not (save-excursion (beginning-of-line)
                                                (looking-at-p "[ \t]*#\\+"))))
                  (setq found (cons mb me)))))))))
    found))

(defun org-roam-lbug-curate--related-heading-pos (beg end holes level)
  "Point at the end of the node's existing related-links section, or nil.
The node spans BEG..END.  A section is a heading deeper than LEVEL,
outside HOLES, whose text matches `org-roam-lbug-curate-related-regexp'."
  (save-excursion
    (goto-char beg)
    (when (> level 0) (forward-line 1))
    (let ((case-fold-search t) pos)
      (while (and (not pos) (re-search-forward org-heading-regexp end t))
        (let ((hbeg (match-beginning 0)))
          (when (and (not (org-roam-lbug-curate--in-holes hbeg holes))
                     (> (org-current-level) level)
                     (string-match-p org-roam-lbug-curate-related-regexp
                                     (org-get-heading t t t t)))
            (setq pos (save-excursion (goto-char hbeg)
                                      (org-end-of-subtree t t)
                                      (skip-chars-backward " \t\n")
                                      (point))))))
      pos)))

(defun org-roam-lbug-curate--add-link (level pos dst title aliases)
  "Add a link to DST (TITLE, ALIASES) in the node at LEVEL/POS.
Return a short description of what was done."
  (pcase-let* ((`(,beg . ,end) (org-roam-lbug-curate--node-region level pos))
               ;; Never link inside child nodes or text that export drops.
               (holes (append (org-roam-lbug-curate--child-holes beg end level)
                              (ignore-errors (org-roam-lbug-export-excluded-ranges))))
               (names (seq-filter #'org-string-nw-p (cons title aliases)))
               (mention (and org-roam-lbug-curate-inline names
                             (org-roam-lbug-curate--mention beg end holes names))))
    (if mention
        (let ((text (buffer-substring-no-properties (car mention) (cdr mention))))
          (goto-char (car mention))
          (delete-region (car mention) (cdr mention))
          (insert (org-link-make-string (concat "id:" dst) text))
          (format "linked mention \"%s\"" text))
      (let ((item (format "- %s\n" (org-link-make-string (concat "id:" dst) title)))
            (section (org-roam-lbug-curate--related-heading-pos beg end holes level)))
        (if section
            (progn (goto-char section) (insert "\n" (string-trim-right item))
                   (setq section (save-excursion
                                   (org-back-to-heading t)
                                   (org-get-heading t t t t))))
          ;; New Related section at the end of the node's own text.
          (goto-char end)
          (unless (bolp) (insert "\n"))
          (unless (save-excursion (forward-line -1) (looking-at-p "[ \t]*$"))
            (insert "\n"))
          (insert (make-string (1+ level) ?*) " " org-roam-lbug-curate-related-heading "\n" item))
        (format "added under \"%s\"" (or section org-roam-lbug-curate-related-heading))))))

(defun org-roam-lbug-curate--remove-link (level pos dst title)
  "Remove all links to DST from the node at LEVEL/POS.
Plain list items that only hold the link are deleted, other links are
replaced by their description (or TITLE)."
  (pcase-let* ((`(,beg . ,end) (org-roam-lbug-curate--node-region level pos))
               (holes (org-roam-lbug-curate--child-holes beg end level))
               (re (format "\\[\\[id:%s\\]\\(?:\\[\\([^]]*\\)\\]\\)?\\]" (regexp-quote dst)))
               (count 0)
               (end-marker (copy-marker end)))
    (save-excursion
      (goto-char beg)
      (while (re-search-forward re end-marker t)
        (let ((mb (match-beginning 0)) (desc (match-string-no-properties 1)))
          (unless (org-roam-lbug-curate--in-holes mb holes)
            (cl-incf count)
            (if (save-excursion
                  (beginning-of-line)
                  (looking-at (concat "[ \t]*- " re "[ \t]*$")))
                (delete-region (line-beginning-position)
                               (min (point-max) (1+ (line-end-position))))
              (replace-match (or desc title) t t))))))
    (set-marker end-marker nil)
    ;; Drop a Related section left empty.
    (save-excursion
      (goto-char (point-min))
      (let ((re (format "^\\*+ %s[ \t]*\n\\(?:[ \t]*\n\\)*\\(?:\\*\\|\\'\\)"
                        (regexp-quote org-roam-lbug-curate-related-heading))))
        (when (re-search-forward re nil t)
          (delete-region (match-beginning 0)
                         (if (eq (char-before (match-end 0)) ?*)
                             (1- (match-end 0))
                           (match-end 0))))))
    (format "unlinked %d occurrence(s)" count)))

(defun org-roam-lbug-curate--node-identity (level pos)
  "ID and title of the node at LEVEL/POS, for verification."
  (save-excursion
    (if (zerop level)
        (progn (goto-char (point-min))
               (list (org-entry-get (point-min) "ID")
                     (cadr (assoc "TITLE" (org-collect-keywords '("TITLE"))))))
      (goto-char pos)
      (org-back-to-heading t)
      (list (org-entry-get (point) "ID") (org-get-heading t t t t)))))

;;;; Apply

(defun org-roam-lbug-curate--file-hashes (db)
  "Hash table path -> content hash recorded in DB."
  (let ((h (make-hash-table :test #'equal)))
    (dolist (r (org-roam-lbug-execute "MATCH (f:File) RETURN f.path AS p, f.hash AS h" db t))
      (puthash (alist-get 'p r) (alist-get 'h r) h))
    h))

(defun org-roam-lbug-curate--aliases (db ids)
  "Hash table id -> aliases (list) for IDS in DB."
  (let ((h (make-hash-table :test #'equal)))
    (when ids
      (dolist (r (org-roam-lbug-execute
                  (format "MATCH (n:Node) WHERE n.id IN [%s] RETURN n.id AS id, n.aliases AS a"
                          (mapconcat (lambda (id) (format "'%s'" (replace-regexp-in-string "'" "" id)))
                                     ids ","))
                  db t))
        (let ((a (string-trim (alist-get 'a r) "\\[" "\\]")))
          (puthash (alist-get 'id r)
                   (unless (string-empty-p a) (split-string a "," t "[ \t]+"))
                   h))))
    h))

(defun org-roam-lbug-curate--edit-file (edits aliases)
  "Apply EDITS (list of (ACTION . EDGE)) to the current buffer.
ALIASES maps target ids to their aliases.
Return a list of (EDGE STATUS DETAIL).  Leaves the buffer modified on
success and restored on failure."
  (let* ((original (buffer-string))
         (by-node (seq-group-by (lambda (e) (plist-get (cdr e) :src)) edits))
         results ok)
    (setq ok
          (catch 'fail
            (dolist (group by-node)
              (let* ((first (cdr (car (cdr group))))
                     (level (plist-get first :level))
                     (pos (plist-get first :pos))
                     (identity (org-roam-lbug-curate--node-identity level pos))
                     (before (pcase-let ((`(,b . ,e) (org-roam-lbug-curate--node-region level pos)))
                               (org-roam-lbug-curate--id-links
                                b e (org-roam-lbug-curate--child-holes b e level))))
                     (expected before))
                (unless (equal (car identity) (car group))
                  (push (list first 'failed (format "node %s not found at its recorded position"
                                                    (car group)))
                        results)
                  (throw 'fail nil))
                ;; Removals first: positions of later mentions stay valid.
                (dolist (e (append (seq-filter (lambda (x) (eq (car x) 'remove)) (cdr group))
                                   (seq-remove (lambda (x) (eq (car x) 'remove)) (cdr group))))
                  (let* ((edge (cdr e))
                         (dst (plist-get edge :dst))
                         (detail
                          (if (eq (car e) 'remove)
                              (progn (setq expected (delete dst expected))
                                     (org-roam-lbug-curate--remove-link
                                      level pos dst (plist-get edge :dst-title)))
                            (setq expected (cons dst (delete dst expected)))
                            (org-roam-lbug-curate--add-link
                             level pos dst (plist-get edge :dst-title)
                             (gethash dst aliases)))))
                    (push (list edge 'applied detail) results)))
                ;; Verify.
                (pcase-let* ((`(,b . ,e) (org-roam-lbug-curate--node-region level pos))
                             (after (org-roam-lbug-curate--id-links
                                     b e (org-roam-lbug-curate--child-holes b e level))))
                  (unless (and (equal (sort (copy-sequence after) #'string<)
                                      (sort (copy-sequence expected) #'string<))
                               (equal identity (org-roam-lbug-curate--node-identity level pos)))
                    (push (list first 'failed
                                (format "verification failed: links %S, expected %S" after expected))
                          results)
                    (throw 'fail nil)))))
            t))
    (unless ok
      (erase-buffer)
      (insert original)
      (setq results (mapcar (lambda (r) (if (eq (nth 1 r) 'applied)
                                            (list (car r) 'reverted "another edit in this file failed")
                                          r))
                            results)))
    (nreverse results)))

(defun org-roam-lbug-curate--diff-text (file old new)
  "Unified diff of FILE between strings OLD and NEW."
  (let ((a (make-temp-file "curate-a")) (b (make-temp-file "curate-b")))
    (unwind-protect
        (let ((coding-system-for-write 'utf-8))
          (write-region old nil a nil 'silent)
          (write-region new nil b nil 'silent)
          (with-temp-buffer
            (call-process "diff" nil t nil "-u" "--label" (concat "a/" file)
                          "--label" (concat "b/" file) a b)
            (buffer-string)))
      (delete-file a) (delete-file b))))

(defun org-roam-lbug-curate-apply (diff &optional db-file roam-dir dry-run)
  "Write the link edits of DIFF to the org files under ROAM-DIR.
DB-FILE is the base snapshot DIFF was computed against.  With DRY-RUN,
change nothing and return the unified diff in the report.  Return a
plist (:results ((EDGE STATUS DETAIL) ...) :patch STRING :files FILES)."
  (let* ((db (or db-file org-roam-lbug-db-file))
         (roam (file-name-as-directory (or roam-dir org-roam-directory)))
         (hashes (org-roam-lbug-curate--file-hashes db))
         (edits (append (mapcar (lambda (e) (cons 'remove e)) (plist-get diff :removed))
                        (mapcar (lambda (e) (cons 'add e)) (plist-get diff :added))))
         (aliases (org-roam-lbug-curate--aliases
                   db (mapcar (lambda (e) (plist-get (cdr e) :dst)) edits)))
         (results nil) (patch nil) (files nil))
    (dolist (group (seq-group-by (lambda (e) (plist-get (cdr e) :file)) edits))
      (let* ((rel (car group))
             (file (expand-file-name rel roam))
             (visiting (find-buffer-visiting file)))
        (cond
         ((not (file-exists-p file))
          (dolist (e (cdr group)) (push (list (cdr e) 'skipped "file is gone") results)))
         ((not (equal (org-roam-db--file-hash file) (gethash rel hashes)))
          (dolist (e (cdr group))
            (push (list (cdr e) 'skipped "file changed since the graph was built; re-sync and retry")
                  results)))
         ((and visiting (buffer-modified-p visiting))
          (dolist (e (cdr group))
            (push (list (cdr e) 'skipped "file has unsaved changes in Emacs") results)))
         (t
          (let ((buf (or visiting
                         (let ((enable-local-variables nil)
                               (org-mode-hook nil)
                               (delay-mode-hooks t))
                           (find-file-noselect file)))))
            (unwind-protect
                (with-current-buffer buf
                  (let* ((old (buffer-string))
                         (res (org-roam-lbug-curate--edit-file (cdr group) aliases))
                         (new (buffer-string)))
                    (setq results (append (reverse res) results))
                    (unless (equal old new)
                      (push (org-roam-lbug-curate--diff-text rel old new) patch)
                      (if dry-run
                          (progn (erase-buffer) (insert old) (set-buffer-modified-p nil))
                        (save-buffer)
                        (push file files)
                        (when (and (boundp 'org-roam-db-location)
                                   (not noninteractive))
                          ;; Live Emacs: keep the user's org-roam.db current.
                          (org-roam-db-update-file file))))))
              (unless visiting (kill-buffer buf))))))))
    (list :results (nreverse results)
          :patch (string-join (nreverse patch) "")
          :files (nreverse files))))

(defun org-roam-lbug-curate-report (applied)
  "Human/LLM-readable report of APPLIED (see `org-roam-lbug-curate-apply')."
  (concat
   (mapconcat (lambda (r)
                (pcase-let ((`(,edge ,status ,detail) r))
                  (format "%-8s %s -> %s: %s" status (plist-get edge :src-title)
                          (plist-get edge :dst-title) detail)))
              (plist-get applied :results) "\n")
   (if (org-string-nw-p (plist-get applied :patch))
       (concat "\n\n" (plist-get applied :patch))
     "")))

;;;###autoload
(defun org-roam-lbug-curate-apply-staging (&optional dry-run)
  "Apply the link edits of the staging graph to your org files.
Shows the diff and asks for confirmation first.  With prefix argument
DRY-RUN, only show the diff."
  (interactive "P")
  (let* ((diff (org-roam-lbug-curate-diff))
         (preview (org-roam-lbug-curate-apply diff nil nil t)))
    (with-current-buffer (get-buffer-create "*org-roam-lbug curate*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (org-roam-lbug-curate-diff-summary diff) "\n\n"
                (org-roam-lbug-curate-report preview))
        (diff-mode)
        (goto-char (point-min)))
      (display-buffer (current-buffer)))
    (when (and (not dry-run)
               (plist-get preview :patch)
               (y-or-n-p "Apply these link edits to your notes? "))
      (let ((applied (org-roam-lbug-curate-apply diff)))
        (message "org-roam-lbug: edited %d file(s)" (length (plist-get applied :files)))
        (org-roam-lbug-sync-db)))))

(provide 'org-roam-lbug-curate)
;;; org-roam-lbug-curate.el ends here
