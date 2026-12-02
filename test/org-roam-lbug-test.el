;;; org-roam-lbug-test.el --- Tests for org-roam-lbug -*- lexical-binding: t; -*-

;;; Commentary:

;; Unit tests run everywhere; integration tests need the `lbug' CLI and
;; are skipped without it.  Run with `eask run script test'.

;;; Code:

(require 'ert)
(require 'org-roam-lbug-build)
(require 'org-roam-lbug-tools)
(require 'org-roam-lbug-curate)

(defconst org-roam-lbug-test--fixture
  (expand-file-name "fixture" (file-name-directory (or load-file-name buffer-file-name)))
  "Fixture org-roam directory.")

;;;; Unit

(ert-deftest org-roam-lbug-test-csv ()
  (should (equal (org-roam-lbug--parse-csv "a,b\n\"x, \"\"y\"\"\",\n\"l1\nl2\",\"[p,q]\"\n")
                 '(("a" "b") ("x, \"y\"" "") ("l1\nl2" "[p,q]")))))

(ert-deftest org-roam-lbug-test-guard ()
  (should-not (org-roam-lbug-check-cypher "MATCH (n:Node) WHERE n.title = 'COPY; LOAD' RETURN n"))
  (should-not (org-roam-lbug-check-cypher "MATCH (n:Node) RETURN n.created;"))
  (dolist (q '("MATCH (n) RETURN n; MATCH (m) RETURN m"
               "COPY (MATCH (n) RETURN n) TO '/tmp/x.csv'"
               "LOAD FROM '/etc/passwd' RETURN *"
               "INSTALL fts"
               "CREATE (:Node {id:'x'})"
               "MATCH (n) DETACH DELETE n"
               "match (n) set n.title = 'x'"))
    (should-error (org-roam-lbug-check-cypher q) :type 'org-roam-lbug-rejected))
  (should-not (org-roam-lbug-check-cypher "CREATE (:Node {id:'x'})" t))
  (should-error (org-roam-lbug-curate-check-write "CREATE NODE TABLE X(id STRING PRIMARY KEY)")
                :type 'org-roam-lbug-rejected)
  (should-error (org-roam-lbug-curate-check-write "DROP TABLE Node")
                :type 'org-roam-lbug-rejected))

(ert-deftest org-roam-lbug-test-literals ()
  (should (equal (org-roam-lbug-build--str "it's \\ a\nb") "'it\\'s \\\\ a\\nb'"))
  (should (equal (org-roam-lbug-build--str nil) "CAST(NULL AS STRING)"))
  (should (equal (org-roam-lbug-build--strs nil) "CAST([] AS STRING[])"))
  (should (equal (org-roam-lbug-tools--lit "a'b") "'a\\'b'")))

(ert-deftest org-roam-lbug-test-plain-links ()
  (should (equal (org-roam-lbug-plain-links "see [[id:x][Rust]] and [[https://a.b]]")
                 "see Rust and https://a.b")))

(ert-deftest org-roam-lbug-test-json-multibyte ()
  (should (multibyte-string-p (org-roam-lbug-json ["Апач…"]))))

;;;; Integration


(defmacro org-roam-lbug-test--with-graph (&rest body)
  "Run BODY with a fresh copy of the fixture built into a snapshot."
  (declare (indent 0))
  `(progn
     (skip-unless (executable-find org-roam-lbug-executable))
     (let* ((tmp (make-temp-file "org-roam-lbug-test" t))
            (roam (expand-file-name "notes/" tmp))
            (org-roam-directory roam)
            (org-roam-lbug-db-file (expand-file-name "g.lbug" tmp))
            (org-roam-lbug-tools-db-file nil)
            (org-roam-lbug-curate-staging-file nil))
       (unwind-protect
           (progn
             (copy-directory org-roam-lbug-test--fixture roam nil t t)
             (org-roam-lbug-build (list :roam-dir roam :db-file org-roam-lbug-db-file
                                        :cache-db (expand-file-name "cache.db" tmp)
                                        :lbug org-roam-lbug-executable
                                        :hub-tags '("umbrella")))
             (setq org-roam-directory roam)
             ,@body)
         (delete-directory tmp t)))))

(ert-deftest org-roam-lbug-test-build ()
  (org-roam-lbug-test--with-graph
    (let ((nodes (org-roam-lbug-execute
                  "MATCH (n:Node) RETURN n.id AS id, n.level AS level, n.is_hub AS hub, n.aliases AS al, n.refs AS refs, n.created AS c ORDER BY id")))
      (should (equal (mapcar (lambda (r) (alist-get 'id r)) nodes)
                     '("hub-emacs" "hub-rust" "note-a" "note-b" "note-b-sub" "note-c")))
      (should (equal (alist-get 'hub (assoc-default "hub-rust" (mapcar (lambda (r) (cons (alist-get 'id r) r)) nodes)))
                     "True"))
      (should (equal (alist-get 'al (nth 1 nodes)) "[Rust lang]"))
      (should (equal (alist-get 'refs (nth 3 nodes)) "[https://example.com/b]"))
      (should (equal (alist-get 'c (nth 2 nodes)) "2026-04-01 10:00:00")))
    ;; Links are aggregated per pair; the sub node's text is not in note-b.
    (should (equal (org-roam-lbug-execute
                    "MATCH (a:Node {id:'note-b'})-[l:LINKS]->(b) RETURN b.id AS d, l.count AS c")
                   '(((d . "hub-emacs") (c . "2")))))
    (let ((body (alist-get 'b (car (org-roam-lbug-execute
                                    "MATCH (n:Node {id:'note-b'}) RETURN n.body AS b")))))
      (should (string-match-p "Intro that links" body))
      (should-not (string-match-p "sub node mentions" body))
      (should-not (string-match-p ":ID:" body)))
    (should (equal (org-roam-lbug-execute
                    "MATCH (c:Node)-[:CHILD_OF]->(p:Node) RETURN c.id AS c, p.id AS p")
                   '(((c . "note-b-sub") (p . "note-b")))))
    (should (equal (plist-get (org-roam-lbug-staleness) :changed) nil))))

(ert-deftest org-roam-lbug-test-export-rules ()
  "Text and links that Org export drops are not in the graph."
  (org-roam-lbug-test--with-graph
    (let ((body (alist-get 'b (car (org-roam-lbug-execute
                                    "MATCH (n:Node {id:'note-c'}) RETURN n.body AS b")))))
      (dolist (kept '("Visible intro" "ORG-BLOCK-KEPT" "ORG-SNIPPET" "SHOWN_RESULT"
                      "DEFAULT_CODE" "PUBLIC-TEXT"))
        (should (string-match-p kept body)))
      (dolist (dropped '("LaTeX only" "html only" "LaTeX{}" "LINE-COMMENT" "BLOCK-COMMENT"
                         "HIDDEN_CODE" "HIDDEN_RESULT" "RESULTS_ONLY_CODE"
                         "NOEXPORT-TEXT" "COMMENTED-TEXT"))
        (should-not (string-match-p (regexp-quote dropped) body))))
    ;; The Emacs link in the :noexport: subtree is not an edge.
    (should (equal (org-roam-lbug-execute
                    "MATCH (:Node {id:'note-c'})-[:LINKS]->(b) RETURN b.id AS d")
                   '(((d . "hub-rust")))))
    (should (equal (cdr (assoc "links_not_exported" (org-roam-lbug-meta))) "1"))
    ;; Curation never links a mention inside dropped text.
    (let ((staging (org-roam-lbug-curate-begin))
          (f (expand-file-name "20260403100000-article-c.org" roam)))
      (org-roam-lbug-execute
       "MATCH (a:Node {id:'note-c'}), (b:Node {id:'hub-emacs'}) CREATE (a)-[:LINKS]->(b)" staging)
      (let ((res (org-roam-lbug-curate-apply (org-roam-lbug-curate-diff))))
        (should (string-match-p "added under" (nth 2 (car (plist-get res :results))))))
      (let ((text (with-temp-buffer (insert-file-contents f) (buffer-string))))
        (should (string-match-p "LaTeX only} Emacs \\[\\[id:hub-emacs" text))
        (should (string-match-p "\\* Related\n- \\[\\[id:hub-emacs\\]\\[Emacs\\]\\]" text))))))

(ert-deftest org-roam-lbug-test-staleness ()
  (org-roam-lbug-test--with-graph
    (let ((f (expand-file-name "20260401100000-article-a.org" roam)))
      (with-temp-buffer
        (insert-file-contents f) (goto-char (point-max)) (insert "\nmore\n")
        (write-region nil nil f nil 'silent))
      (set-file-times f (time-add nil 10))
      (let ((st (org-roam-lbug-staleness)))
        (should (equal (plist-get st :changed) '("20260401100000-article-a.org")))
        (should (string-match-p "out of sync on 1 file"
                                (org-roam-lbug-staleness-warning st)))))))

(ert-deftest org-roam-lbug-test-tools ()
  (org-roam-lbug-test--with-graph
    (should (string-match-p "\"note-a\"" (org-roam-lbug-tools-search "tooling")))
    (should (string-match-p "\"linked_from_count\":2"
                            (org-roam-lbug-tools-node "rust lang")))
    (should (string-prefix-p "Error: query rejected"
                             (org-roam-lbug-tools-query "CREATE (:Node {id:'x'})")))
    (should (string-prefix-p "Error: Binder exception"
                             (org-roam-lbug-tools-query "MATCH (n:Nope) RETURN n")))))

(ert-deftest org-roam-lbug-test-curate ()
  (org-roam-lbug-test--with-graph
    (let ((staging (org-roam-lbug-curate-begin)))
      (dolist (q '("MATCH (a:Node {id:'note-a'}), (b:Node {id:'hub-emacs'}) CREATE (a)-[:LINKS {count:1, context:'discusses Emacs'}]->(b)"
                   "MATCH (a:Node {id:'note-b'}), (b:Node {id:'hub-rust'}) CREATE (a)-[:LINKS {count:1, context:'related'}]->(b)"
                   "MATCH (a:Node {id:'note-b'})-[l:LINKS]->(b:Node {id:'hub-emacs'}) DELETE l"
                   "CREATE (:Node {id:'junk', title:'Junk'})"))
        (org-roam-lbug-execute q staging))
      (let* ((diff (org-roam-lbug-curate-diff))
             (res (org-roam-lbug-curate-apply diff)))
        (should (= (length (plist-get diff :added)) 2))
        (should (= (length (plist-get diff :removed)) 1))
        (should (equal (plist-get diff :ignored) '("new node junk (Junk)")))
        (should (cl-every (lambda (r) (eq (nth 1 r) 'applied)) (plist-get res :results)))
        (let ((a (with-temp-buffer
                   (insert-file-contents (expand-file-name "20260401100000-article-a.org" roam))
                   (buffer-string)))
              (b (with-temp-buffer
                   (insert-file-contents (expand-file-name "20260402100000-article-b.org" roam))
                   (buffer-string))))
          ;; First plain mention linked; code and link descriptions untouched.
          (should (string-match-p "discusses \\[\\[id:hub-emacs\\]\\[Emacs\\]\\] as an editor" a))
          (should (string-match-p "=Emacs= in code" a))
          (should (string-match-p "\\[\\[https://emacs.org\\]\\[Emacs site\\]\\]" a))
          ;; Removal keeps the descriptions.
          (should (string-match-p "Intro that links Emacs twice: the editor\\." b))
          ;; "Rust" is only mentioned in the child node: Related section of
          ;; note-b, before the child heading's subtree is untouched.
          (should (string-match-p "\\* Related\n- \\[\\[id:hub-rust\\]\\[Rust\\]\\]" b))
          (should (string-match-p "The sub node mentions Rust but" b)))
        ;; Rebuild: the graph now reflects the edits.
        (org-roam-lbug-build (list :roam-dir roam :db-file org-roam-lbug-db-file
                                   :cache-db (expand-file-name "cache.db" (file-name-directory org-roam-lbug-db-file))
                                   :lbug org-roam-lbug-executable :hub-tags '("umbrella")))
        (setq org-roam-directory roam)
        (should (equal (org-roam-lbug-execute
                        "MATCH (a:Node)-[:LINKS]->(b:Node) RETURN a.id AS s, b.id AS d ORDER BY s, d")
                       '(((s . "note-a") (d . "hub-emacs"))
                         ((s . "note-a") (d . "hub-rust"))
                         ((s . "note-b") (d . "hub-rust"))
                         ((s . "note-c") (d . "hub-rust")))))))))

(ert-deftest org-roam-lbug-test-curate-stale ()
  (org-roam-lbug-test--with-graph
    (let ((staging (org-roam-lbug-curate-begin))
          (f (expand-file-name "20260401100000-article-a.org" roam)))
      (org-roam-lbug-execute
       "MATCH (a:Node {id:'note-a'}), (b:Node {id:'hub-emacs'}) CREATE (a)-[:LINKS]->(b)" staging)
      (with-temp-buffer
        (insert-file-contents f) (goto-char (point-max)) (insert "\nhand edit\n")
        (write-region nil nil f nil 'silent))
      (let ((res (org-roam-lbug-curate-apply (org-roam-lbug-curate-diff))))
        (should (eq (nth 1 (car (plist-get res :results))) 'skipped))
        (should (null (plist-get res :files)))))))

(provide 'org-roam-lbug-test)
;;; org-roam-lbug-test.el ends here
